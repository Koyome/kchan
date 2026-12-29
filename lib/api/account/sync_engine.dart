/// 跨设备同步引擎
///
/// 同步的是三样东西：**追番（收藏）/ 观看进度 / 观看历史**。
/// 设置、播放偏好、线路顺序仍然只在本机（避免把设备相关的配置带过去）。
///
/// 工作方式：
///   · 每次进入 App（登录态）做一次**全量拉取**，把服务端状态装进 `_server`，
///     这样「本地删掉的条目」才能被识别成删除（否则会复活）；
///   · 之后本地任何改动 → 1.2 秒防抖 → 与 `_server` 做 diff → 只推变化的记录；
///   · 删除写墓碑（本地持久化，离线删除也不会复活），墓碑同样按时间戳参与 LWW；
///   · 应用远端数据后**不重建播放器/不刷新页面**，只让 Store 通知 UI。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../store/local_store.dart';
import 'account_api.dart';
import 'account_service.dart';
import 'sync_merge.dart';

class SyncEngine extends ChangeNotifier {
  SyncEngine._();
  static final SyncEngine instance = SyncEngine._();

  static const _pushBatch = 200;
  static const _maxPages = 40;

  /// 服务端已知状态：id → payload（null = 已删除）
  final Map<String, String?> _server = {};
  final Map<String, int> _serverAt = {};

  /// 本地墓碑：id → deletedAt
  final Map<String, int> _tomb = {};

  int _cursor = 0;
  String? _uid;
  bool _busy = false;
  bool _attached = false;
  bool _hasPulled = false;
  bool _suppressLocalChange = false;
  bool _pushPendingAfterSync = false;
  Future<void>? _attachFuture;
  Future<void>? _syncFuture;
  Timer? _debounce;
  SharedPreferences? _sp;

  DateTime? lastSyncAt;
  String? lastError;
  int lastPushed = 0;
  int lastPulled = 0;
  bool lastOk = false;

  bool get busy => _busy;
  bool get ready => Account.instance.loggedIn && _uid != null;
  bool get hasPulled => _hasPulled;

  String get statusText {
    if (!Account.instance.loggedIn) return '未登录 · 数据只在本机';
    if (_busy) return '正在同步…';
    if (lastError != null && lastError!.isNotEmpty) return '同步失败：$lastError';
    final t = lastSyncAt;
    if (t == null) return '等待首次同步';
    final d = DateTime.now().difference(t);
    final when = d.inSeconds < 60
        ? '刚刚'
        : d.inMinutes < 60
            ? '${d.inMinutes} 分钟前'
            : d.inHours < 24
                ? '${d.inHours} 小时前'
                : '${d.inDays} 天前';
    return '已同步 · $when';
  }

  /* ───────── 生命周期 ───────── */

  /// 登录成功 / 启动时已登录 → 挂上监听并做首次同步
  ///
  /// `waitForSync` 为 true 时会等待首次拉取+推送完成，便于登录页准确展示合并条数。
  Future<void> attach({bool immediate = true, bool waitForSync = false}) async {
    final existing = _attachFuture;
    if (existing != null) {
      await existing;
      if (waitForSync && _attached) await syncNow();
      return;
    }
    final future = _attachInner(immediate: immediate, waitForSync: waitForSync);
    _attachFuture = future;
    try {
      await future;
    } finally {
      if (identical(_attachFuture, future)) _attachFuture = null;
    }
  }

  Future<void> _attachInner({required bool immediate, required bool waitForSync}) async {
    final a = Account.instance;
    if (!a.loggedIn) return;
    final uid = a.user?.id ?? '';
    if (uid.isEmpty) {
      // 还没拿到 user（冷启动只有 token），先 refresh 一次
      final ok = await a.refresh(silent: true);
      if (!ok || (a.user?.id ?? '').isEmpty) return;
    }
    final newUid = a.user!.id;
    if (_attached && _uid == newUid) {
      if (waitForSync) {
        await syncNow();
      } else if (immediate) {
        unawaited(syncNow());
      }
      return;
    }
    detach();
    _uid = newUid;
    _sp = await SharedPreferences.getInstance();
    if (!a.loggedIn || a.user?.id != newUid) {
      _uid = null;
      return;
    }
    _loadTombstones();
    _cursor = 0; // 每个会话都从全量开始：保证能识别「本地删掉的条目」
    Store.favorites.addListener(_onLocalChange);
    Store.progress.addListener(_onLocalChange);
    Store.history.addListener(_onLocalChange);
    Store.localClearGuard = runLocalClear;
    _attached = true;
    if (waitForSync) {
      await syncNow();
    } else if (immediate) {
      unawaited(syncNow());
    }
  }

  /// 仅清除本机用户数据时调用：阻止删除墓碑回推到云端，并重置本地同步基线。
  Future<void> runLocalClear(Future<void> Function() action) async {
    _debounce?.cancel();
    _debounce = null;
    _pushPendingAfterSync = false;
    _suppressLocalChange = true;
    try {
      await action();
    } finally {
      _suppressLocalChange = false;
    }
    _server.clear();
    _serverAt.clear();
    _tomb.clear();
    _cursor = 0;
    _hasPulled = false;
    await _saveTombstones();
  }

  void detach() {
    if (_attached) {
      Store.favorites.removeListener(_onLocalChange);
      Store.progress.removeListener(_onLocalChange);
      Store.history.removeListener(_onLocalChange);
    }
    if (Store.localClearGuard == runLocalClear) {
      Store.localClearGuard = null;
    }
    _debounce?.cancel();
    _debounce = null;
    _attached = false;
    _hasPulled = false;
    _pushPendingAfterSync = false;
    _server.clear();
    _serverAt.clear();
    _tomb.clear();
    _cursor = 0;
    _uid = null;
    lastSyncAt = null;
    lastError = null;
    lastPushed = 0;
    lastPulled = 0;
    lastOk = false;
  }

  void _onLocalChange() {
    if (!_attached || _suppressLocalChange) return;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 1200), () {
      unawaited(_flushPushSafe());
    });
  }

  Future<void> _flushPushSafe() async {
    if (!_attached) return;
    if (_busy) {
      _pushPendingAfterSync = true;
      return;
    }
    try {
      await _flushPush();
    } on AccountException catch (e) {
      lastError = e.message;
      lastOk = false;
      if (e.isUnauthorized) {
        await Account.instance.refresh(silent: true);
        detach();
      }
      notifyListeners();
    } catch (e) {
      lastError = '$e';
      lastOk = false;
      notifyListeners();
    }
  }

  /* ───────── 对外入口 ───────── */

  /// 手动/自动同步：拉 + 推
  Future<void> syncNow() {
    if (!_attached) return Future.value();
    final existing = _syncFuture;
    if (existing != null) return existing;
    final future = _syncNowImpl();
    _syncFuture = future;
    future.whenComplete(() {
      if (identical(_syncFuture, future)) _syncFuture = null;
    });
    return future;
  }

  Future<void> _syncNowImpl() async {
    if (_busy || !_attached) return;
    _busy = true;
    lastError = null;
    notifyListeners();
    try {
      await _syncOnce();
      lastSyncAt = DateTime.now();
      lastOk = true;
    } on AccountException catch (e) {
      if (e.isNetwork) {
        // 手机网络抖动很常见（切基站、电梯、地铁）：歇一下再试一次，
        // 不要因为一次超时就让用户看到「同步失败」。
        try {
          await Future<void>.delayed(const Duration(milliseconds: 1500));
          if (!_attached) return;
          await _syncOnce();
          lastSyncAt = DateTime.now();
          lastOk = true;
          lastError = null;
          return;
        } on AccountException catch (e2) {
          lastError = e2.message;
          lastOk = false;
          return;
        }
      }
      lastError = e.message;
      lastOk = false;
      if (e.isUnauthorized) {
        // token 彻底失效：清登录态，但不动本地数据
        await Account.instance.refresh(silent: true);
        detach();
      }
    } catch (e) {
      lastError = '$e';
      lastOk = false;
    } finally {
      _busy = false;
      notifyListeners();
      if (_pushPendingAfterSync && _attached) {
        _pushPendingAfterSync = false;
        _onLocalChange();
      }
    }
  }

  Future<void> _syncOnce() async {
    final uid = _uid;
    if (!_attached || uid == null) return;
    await _pullAll(uid);
    if (!_attached || _uid != uid) return;
    await _applyTombstonesToLocal();
    if (!_attached || _uid != uid) return;
    await _flushPush();
  }

  /* ───────── 拉 ───────── */

  Future<void> _pullAll(String uid) async {
    final a = Account.instance;
    if (!a.loggedIn || !_attached || _uid != uid) return;
    final token = a.token!;
    var since = _hasPulled ? _cursor : 0;
    final got = <SyncRecord>[];
    for (var page = 0; page < _maxPages; page++) {
      final r = await AccountApi.instance.pull(token, since: since);
      if (!_attached || _uid != uid) return;
      if (a.token != token) return;
      a.acceptActivity(uid, token, r.activity);
      got.addAll(r.records);
      since = r.cursor;
      if (!r.hasMore || r.records.isEmpty) break;
    }
    if (!_attached || _uid != uid) return;
    _cursor = since;
    _hasPulled = true;
    lastPulled = got.length;
    if (got.isNotEmpty) _applyRemote(got);
  }

  void _applyRemote(List<SyncRecord> records) {
    final favChanges = <int, FavEntry>{};
    final favDeletes = <int>[];
    final progChanges = <int, ProgressEntry>{};
    final progDeletes = <int>[];
    final hisChanges = <HistoryEntry>[];
    final hisDeletes = <List<Object>>[];

    for (final r in records) {
      _serverAt[r.id] = r.updatedAt;
      _server[r.id] = r.deleted ? null : r.payload;

      final kind = kindOf(r.kind);
      if (kind == null) continue;

      switch (kind) {
        case SyncKind.fav:
          final sid = int.tryParse(r.key);
          if (sid == null) break;
          final local = Store.favorites.localMap[sid];
          if (r.deleted) {
            // 远端删除：本地更旧才删；若本地更新（刚加的），保留并稍后推上去
            if (local == null) break;
            if (local.updatedAt <= r.updatedAt) favDeletes.add(sid);
            break;
          }
          final remote = SyncMerge.favFromPayload(r.payload);
          if (remote == null) break;
          if (local == null || SyncMerge.remoteWins(
            remoteAt: r.updatedAt,
            localAt: local.updatedAt,
            remoteDeleted: false,
          )) {
            favChanges[sid] = remote;
          }
          break;

        case SyncKind.progress:
          final sid = int.tryParse(r.key);
          if (sid == null) break;
          final local = Store.progress.map[sid];
          if (r.deleted) {
            if (local == null) break;
            if (local.updatedAt <= r.updatedAt) progDeletes.add(sid);
            break;
          }
          final remote = SyncMerge.progressFromPayload(r.payload);
          if (remote == null) break;
          final merged = local == null
              ? remote
              : SyncMerge.mergeProgress(local, remote);
          if (local == null ||
              merged.updatedAt != local.updatedAt ||
              merged.watchedSorts.length != local.watchedSorts.length) {
            progChanges[sid] = merged;
          }
          break;

        case SyncKind.history:
          final parts = parseHistoryKey(r.key);
          if (parts == null) break;
          if (r.deleted) {
            final local = Store.history.items.where(
              (e) => e.subject.id == parts.subjectId && e.epSort == parts.epSort,
            );
            if (local.isNotEmpty && local.first.watchedAt <= r.updatedAt) {
              hisDeletes.add([parts.subjectId, parts.epSort]);
            }
            break;
          }
          final remote = SyncMerge.historyFromPayload(r.payload);
          if (remote == null) break;
          final list = Store.history.items.where(
            (e) => e.subject.id == remote.subject.id && e.epSort == remote.epSort,
          );
          final local = list.isEmpty ? null : list.first;
          if (local == null || remote.watchedAt > local.watchedAt) {
            hisChanges.add(remote);
          }
          break;
      }
    }

    if (favChanges.isNotEmpty || favDeletes.isNotEmpty || progChanges.isNotEmpty ||
        progDeletes.isNotEmpty || hisChanges.isNotEmpty || hisDeletes.isNotEmpty) {
      // 批量应用：三个 Store 各只通知一次，且屏蔽本地变更回调避免冗余回推
      _suppressLocalChange = true;
      try {
        if (favChanges.isNotEmpty || favDeletes.isNotEmpty) {
          Store.favorites.batch(() {
            favChanges.forEach(Store.favorites.applyRemote);
            for (final sid in favDeletes) {
              Store.favorites.removeRemote(sid);
            }
          });
        }
        if (progChanges.isNotEmpty || progDeletes.isNotEmpty) {
          Store.progress.batch(() {
            progChanges.forEach(Store.progress.applyRemote);
            for (final sid in progDeletes) {
              Store.progress.removeRemote(sid);
            }
          });
        }
        if (hisChanges.isNotEmpty || hisDeletes.isNotEmpty) {
          Store.history.batch(() {
            for (final e in hisChanges) {
              Store.history.applyRemote(e);
            }
            for (final d in hisDeletes) {
              Store.history.removeRemote(d[0] as int, (d[1] as num).toDouble());
            }
          });
        }
      } finally {
        _suppressLocalChange = false;
      }
    }
  }

  /* ───────── 推 ───────── */

  Future<void> _flushPush() async {
    final uid = _uid;
    if (!_attached || uid == null) return;
    final a = Account.instance;
    if (!a.loggedIn) return;
    if (!await a.ensureValid()) return;
    final token = a.token;
    if (!_attached || _uid != uid || token == null || token.isEmpty) return;

    final pending = _diff();
    if (pending.isEmpty) return;

    var accepted = 0;
    for (var i = 0; i < pending.length; i += _pushBatch) {
      final chunk = pending.sublist(
        i,
        (i + _pushBatch) > pending.length ? pending.length : i + _pushBatch,
      );
      await AccountApi.instance.push(token, chunk, onActivity: (activity) {
        if (_attached && _uid == uid) a.acceptActivity(uid, token, activity);
      });
      if (!_attached || _uid != uid || a.token != token) return;
      accepted += chunk.length;
      // 推送成功即认为服务端已是这份内容
      for (final r in chunk) {
        _server[r.id] = r.deleted ? null : r.payload;
        _serverAt[r.id] = r.updatedAt;
        if (!r.deleted) _tomb.remove(r.id);
      }
    }
    lastPushed = accepted;
    await _saveTombstones();
    if (accepted > 0) {
      lastSyncAt = DateTime.now();
      lastOk = true;
      notifyListeners();
    }
  }

  List<SyncRecord> _diff() {
    final local = <SyncRecord>[];
    for (final e in Store.favorites.localMap.values) {
      local.add(SyncRecord(
        kind: 'fav',
        key: favKey(e.subject.id),
        payload: jsonEncode(e.toJson()),
        updatedAt: e.updatedAt,
      ));
    }
    for (final e in Store.progress.map.values) {
      local.add(SyncRecord(
        kind: 'progress',
        key: progressKey(e.subject.id),
        payload: jsonEncode(e.toJson()),
        updatedAt: e.updatedAt,
      ));
    }
    for (final e in Store.history.items) {
      local.add(SyncRecord(
        kind: 'history',
        key: historyKey(e.subject.id, e.epSort),
        payload: jsonEncode(e.toJson()),
        updatedAt: e.watchedAt,
      ));
    }

    return SyncMerge.computeDiff(
      local: local,
      server: _server,
      serverAt: _serverAt,
      tomb: _tomb,
      now: DateTime.now().millisecondsSinceEpoch,
    );
  }

  /// 墓碑落到本地：远端和本机都没比墓碑更新 → 把本地这条再删一遍（防止拉取复活）
  Future<void> _applyTombstonesToLocal() async {
    if (_tomb.isEmpty) return;
    final favDeletes = <int>[];
    final progDeletes = <int>[];
    final hisDeletes = <List<Object>>[];
    final expired = <String>[];

    for (final entry in _tomb.entries.toList()) {
      final id = entry.key;
      final at = entry.value;
      final srvAt = _serverAt[id] ?? 0;
      if (srvAt > at) {
        expired.add(id); // 别人后来居上，墓碑作废
        continue;
      }
      final i = id.indexOf(':');
      if (i <= 0) continue;
      final kind = id.substring(0, i);
      final key = id.substring(i + 1);
      switch (kind) {
        case 'fav':
          final sid = int.tryParse(key);
          if (sid == null) break;
          final local = Store.favorites.localMap[sid];
          if (local != null && local.updatedAt > at) {
            expired.add(id); // 离线删后又重新加入，尊重更新的本地条目
          } else if (local != null) {
            favDeletes.add(sid);
          }
          break;
        case 'progress':
          final sid = int.tryParse(key);
          if (sid == null) break;
          final local = Store.progress.map[sid];
          if (local != null && local.updatedAt > at) {
            expired.add(id);
          } else if (local != null) {
            progDeletes.add(sid);
          }
          break;
        case 'history':
          final p = parseHistoryKey(key);
          if (p == null) break;
          final matched = Store.history.items.where(
            (e) => e.subject.id == p.subjectId && e.epSort == p.epSort,
          );
          if (matched.isNotEmpty) {
            if (matched.first.watchedAt > at) {
              expired.add(id);
            } else {
              hisDeletes.add([p.subjectId, p.epSort]);
            }
          }
          break;
      }
    }

    if (expired.isNotEmpty) {
      for (final id in expired) {
        _tomb.remove(id);
      }
      await _saveTombstones();
    }
    if (favDeletes.isEmpty && progDeletes.isEmpty && hisDeletes.isEmpty) return;
    _suppressLocalChange = true;
    try {
      if (favDeletes.isNotEmpty) {
        Store.favorites.batch(() {
          for (final id in favDeletes) {
            Store.favorites.removeRemote(id);
          }
        });
      }
      if (progDeletes.isNotEmpty) {
        Store.progress.batch(() {
          for (final id in progDeletes) {
            Store.progress.removeRemote(id);
          }
        });
      }
      if (hisDeletes.isNotEmpty) {
        Store.history.batch(() {
          for (final d in hisDeletes) {
            Store.history.removeRemote(d[0] as int, (d[1] as num).toDouble());
          }
        });
      }
    } finally {
      _suppressLocalChange = false;
    }
  }

  /* ───────── 墓碑持久化 ───────── */

  String get _tombKey => 'sync_tomb_$_uid';

  void _loadTombstones() {
    _tomb.clear();
    try {
      final raw = _sp?.getString(_tombKey);
      if (raw == null || raw.isEmpty) return;
      final m = jsonDecode(raw);
      if (m is Map) {
        final cutoff = DateTime.now().millisecondsSinceEpoch - 90 * 86400000;
        m.forEach((k, v) {
          final at = (v as num?)?.toInt() ?? 0;
          if (at > cutoff) _tomb[k.toString()] = at;
        });
      }
    } catch (_) {}
  }

  Future<void> _saveTombstones() async {
    try {
      final sp = _sp ??= await SharedPreferences.getInstance();
      if (_tomb.isEmpty) {
        await sp.remove(_tombKey);
      } else {
        await sp.setString(_tombKey, jsonEncode(_tomb));
      }
    } catch (_) {}
  }

  /// 退出登录时清同步态（不删本地数据、不删墓碑）
  void resetSession() {
    detach();
    notifyListeners();
  }
}
