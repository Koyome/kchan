import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'bangumi_vault.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import '../system_proxy.dart' show createProxyAwareDnsClient;

import '../../store/local_store.dart';
import '../bangumi_collection.dart';

/// A link belongs to one K account on this device. Only direct user edits go
/// into the outbox. Neither a K cloud merge nor a Bangumi pull is a user edit.
class BangumiSync extends ChangeNotifier {
  BangumiSync({
    required this.favorites,
    required this.createApi,
    BangumiVault storage = const BangumiVault(),
  }) : _storage = storage;
  static final instance = BangumiSync(
    favorites: Store.favorites,
    createApi: () => BangumiCollectionApi(
      http.Client(),
      createBackup: () => IOClient(createProxyAwareDnsClient()),
    ),
  );
  final FavoritesStore favorites;
  final BangumiCollectionApi Function() createApi;
  final BangumiVault _storage;
  String? _scope;
  int _generation = 0;
  BangumiCollectionApi? _api;
  String _token = '';
  BangumiProfile? _profile;
  BangumiProfile? get profile => _profile;
  bool busy = false;
  bool _autoSync = false;
  bool get autoSync => _autoSync;
  bool _useRelay = false;
  bool get useRelay => _useRelay;
  BangumiCollectionApi _newApi() => createApi()..useRelay = _useRelay;
  int _session = 0;
  int get session => _session;
  final _reviewClients = <BangumiCollectionApi>{};
  final _saving = <(int, int)>{};
  final _writesBySubject = <(int, int), Completer<void>>{};

  // Both review creation and a queued status edit can write the same collection.
  // Serialize just that subject, leaving other subjects and reads independent.
  Future<void> _writeSubject(
    (int, int) key,
    Future<void> Function() write,
  ) async {
    while (true) {
      final active = _writesBySubject[key];
      if (active == null) break;
      await active.future;
    }
    final done = _writesBySubject[key] = Completer<void>();
    try {
      await write();
    } finally {
      _writesBySubject.remove(key);
      done.complete();
    }
  }

  void _invalidateReviews() {
    _session++;
    for (final client in _reviewClients) {
      client.close();
    }
    _reviewClients.clear();
  }

  void _checkReview(int id, int expected) {
    if (_session != expected || _profile == null || _token.isEmpty) {
      throw const BangumiFailure('请先连接并授权 Bangumi 账号。');
    }
    if (id <= 0 || favorites.statusOf(id) == FavStatus.none) {
      throw const BangumiFailure('请先追番后再发表吐槽。');
    }
  }

  Future<BangumiReview> loadReview(int id) async {
    final expected = _session;
    _checkReview(id, expected);
    final api = _newApi();
    _reviewClients.add(api);
    try {
      final user = await api.verify(_token);
      _checkReview(id, expected);
      if (user.id != _profile!.id) throw const BangumiFailure('账号已变更，请重新连接。');
      _profile = user;
      final result = await api.review(_token, user.username, id, expected);
      _checkReview(id, expected);
      return result;
    } finally {
      _reviewClients.remove(api);
      api.close();
    }
  }

  static bool _uncertainWrite(Object error) =>
      error is TimeoutException ||
      error is http.ClientException ||
      error is IOException ||
      (error is BangumiFailure && error.unconfirmed);

  Future<BangumiReview> saveReview(
    BangumiReview original,
    String text,
    int rate,
    List<String> tags,
  ) async {
    final id = original.subjectId;
    final expected = original.session;
    _checkReview(id, expected);
    final key = (expected, id);
    BangumiReview? confirmed;
    if (!_saving.add(key)) throw const BangumiFailure('正在提交，请稍候。');
    try {
      await _writeSubject(key, () async {
        _checkReview(id, expected);
        final api = _newApi();
        _reviewClients.add(api);
        try {
          // The editor may have been open for a while. Establish a working
          // connection with a safe read before sending exactly one mutation.
          if (api.useRelay) {
            final me = await api.verify(_token);
            _checkReview(id, expected);
            if (me.id != _profile!.id) {
              throw const BangumiFailure('账号已变更，请重新连接。');
            }
          }
          final status = favorites.statusOf(id);
          final edit = _pending[id];
          try {
            await api.saveReview(_token, original, status, text, rate, tags);
          } catch (error) {
            // The upstream may have committed before the reply was lost.
            // Check once using a read only. Never replay a comment automatically.
            if (!_uncertainWrite(error)) rethrow;
            _checkReview(id, expected);
            BangumiReview? remote;
            try {
              remote = await api.review(
                _token,
                _profile!.username,
                id,
                expected,
              );
            } catch (_) {
              // Keep the draft when no authoritative answer is available.
            }
            _checkReview(id, expected);
            if (remote == null ||
                !remote.collected ||
                (!original.collected && remote.collectionType != status.code) ||
                remote.text != text.trim() ||
                remote.rate != rate ||
                !setEquals(remote.tags.toSet(), tags.toSet())) {
              throw const BangumiFailure(
                '未能确认 Bangumi 是否已保存，输入内容已保留。请先核对收藏，避免重复提交。',
              );
            }
            confirmed = remote;
          }
          _checkReview(id, expected);
          if (!original.collected &&
              edit != null &&
              identical(_pending[id], edit)) {
            _pending.remove(id);
            unawaited(_save());
            notifyListeners();
          }
        } finally {
          _reviewClients.remove(api);
          api.close();
        }
      });
      _checkReview(id, expected);
      return confirmed ?? original.updated(text, rate, tags);
    } finally {
      _saving.remove(key);
    }
  }

  String? error;
  DateTime? lastSync;
  final _entries = <int, FavEntry>{};
  final _pending = <int, FavEntry>{};
  final _hidden = <int, int>{};
  int get count => _entries.length;
  int get pending => _pending.length;
  Timer? _debounce;
  Future<void> _writes = Future.value();

  File? _cache(String scope, int id) {
    final dir = Store.dir;
    return dir == null ? null : File('${dir.path}/bgm-$scope-$id.json');
  }

  Future<void> _save() {
    final file = _cache(_scope!, _profile!.id);
    if (file == null) return Future.value();
    final data = jsonEncode({
      'entries': [for (final e in _entries.values) e.toJson()],
      'pending': _pending.keys.toList(),
      'hidden': _hidden.map((k, v) => MapEntry('$k', v)),
      'at': lastSync?.millisecondsSinceEpoch,
    });
    _writes = _writes
        .then((_) async {
          final tmp = File('${file.path}.tmp');
          await tmp.writeAsString(data, flush: true);
          await tmp.rename(file.path);
        })
        .catchError((Object _) {
          if (_scope != null &&
              _profile != null &&
              _cache(_scope!, _profile!.id)?.path == file.path) {
            error = '无法保存本机同步缓存，请检查可用空间。';
            notifyListeners();
          }
        });
    return _writes;
  }

  Future<void> _run(
    Future<void> Function(int, BangumiCollectionApi) job,
  ) async {
    if (busy || _scope == null) return;
    final generation = _generation;
    final api = _api = _newApi();
    busy = true;
    error = null;
    notifyListeners();
    try {
      await job(generation, api);
    } catch (e) {
      if (generation != _generation) return;
      error = switch (e) {
        BangumiFailure() => e.message,
        FormatException() || TypeError() => 'Bangumi 返回的数据不完整，请稍后重试。',
        TimeoutException() ||
        http.ClientException() ||
        SocketException() ||
        HandshakeException() =>
          api.useRelay ? 'K酱中转连接超时，请检查网络后重试。' : '无法直连 Bangumi，可开启「使用 K酱中转」后重试。',
        _ => '无法完成同步，请检查设备的安全存储和网络。',
      };
    } finally {
      api.close();
      if (generation == _generation) {
        busy = false;
        _api = null;
        if (error == null && _pending.isNotEmpty) _schedulePush();
        notifyListeners();
      }
    }
  }

  Future<void> bind(String owner) async {
    final digest = sha256.convert(utf8.encode(owner));
    final scope = 'bgm_$digest';
    if (_scope == scope) return;
    _generation++;
    _api?.close();
    _debounce?.cancel();
    busy = false;
    _scope = scope;
    _reset();
    await _run((gen, api) async {
      final saved = await _storage.read(key: scope);
      if (saved == null || gen != _generation) return;
      final data = jsonDecode(saved) as Map;
      final BangumiProfile me = (
        id: data['id'] as int,
        username: data['username'] as String,
        name: data['name'] as String,
        avatar: data['avatar'] as String? ?? '',
      );
      final file = _cache(scope, me.id);
      await _writes;
      if (gen != _generation) return;
      if (file != null && await file.exists()) {
        try {
          final snapshot = jsonDecode(await file.readAsString()) as Map;
          if (gen != _generation) return;
          final items = [
            for (final e in snapshot['entries'] as List)
              FavEntry.fromJson(e as Map<String, dynamic>),
          ];
          _entries.addEntries(items.map((e) => MapEntry(e.subject.id, e)));
          for (final id in snapshot['pending'] as List) {
            final item = _entries[id];
            if (item != null) _pending[id as int] = item;
          }
          for (final pair in (snapshot['hidden'] as Map).entries) {
            _hidden[int.parse(pair.key as String)] = pair.value as int;
          }
          if (snapshot['at'] is int) {
            lastSync = DateTime.fromMillisecondsSinceEpoch(
              snapshot['at'] as int,
            );
          }
        } catch (_) {
          // A failed read can also finish after a switch to a different account.
          if (gen != _generation) return;
          _entries.clear();
          _pending.clear();
          _hidden.clear();
        }
      }
      if (gen != _generation) return;
      _token = data['token'] as String;
      _profile = me;
      _autoSync = data['autoSync'] == true;
      _useRelay = data['useRelay'] == true;
      api.useRelay = _useRelay;
      _publish();
      if (_autoSync) await _synchronize(gen, api);
    });
  }

  void _reset() {
    _invalidateReviews();
    _autoSync = false;
    _useRelay = false;
    _profile = null;
    _token = '';
    lastSync = null;
    _pending.clear();
    _hidden.clear();
    _entries.clear();
    favorites.bindCollection(null, null);
  }

  void _publish() {
    favorites.bindCollection(_entries, _edited);
    notifyListeners();
  }

  Future<void> _storeLink(
    String scope,
    BangumiProfile me,
    String token,
    bool enabled,
    bool relay,
  ) => _storage.write(
    key: scope,
    value: jsonEncode({
      'id': me.id,
      'name': me.name,
      'avatar': me.avatar,
      'username': me.username,
      'token': token,
      'autoSync': enabled,
      'useRelay': relay,
    }),
  );

  Future<void> setAutoSync(bool enabled) async {
    if (_profile == null || _autoSync == enabled || busy) return;
    _debounce?.cancel();
    await _run((gen, api) async {
      await _storeLink(_scope!, _profile!, _token, enabled, _useRelay);
      if (gen != _generation) return;
      _autoSync = enabled;
      notifyListeners();
      if (enabled) await _synchronize(gen, api);
    });
  }

  Future<void> setUseRelay(bool enabled) async {
    if (_profile == null || _useRelay == enabled || busy) return;
    await _run((gen, api) async {
      await _storeLink(_scope!, _profile!, _token, _autoSync, enabled);
      if (gen != _generation) return;
      _invalidateReviews();
      _useRelay = enabled;
      api.useRelay = enabled;
      notifyListeners();
      // Enabling the relay after a failed direct pull must also retry reads
      // when there are no local status edits to trigger the outbox.
      if (enabled && _autoSync) await _synchronize(gen, api);
    });
  }

  Future<void> connect(String value, {bool useRelay = false}) =>
      _run((gen, api) async {
        api.useRelay = useRelay;
        final token = value.trim();
        final scope = _scope!;
        final me = await api.verify(token);
        if (gen != _generation) return;
        final old = _profile;
        final enabled = old?.id == me.id && _autoSync;
        await _storeLink(scope, me, token, enabled, useRelay);
        if (gen != _generation) return;
        if (old != null && old.id != me.id) {
          _reset();
          await _deleteCache(scope, old.id);
          if (gen != _generation) return;
        }
        _invalidateReviews();
        _token = token;
        _profile = me;
        _autoSync = enabled;
        _useRelay = useRelay;
        _publish();
        if (enabled) await _synchronize(gen, api);
      });

  Future<void> _deleteCache(String scope, int id) async {
    final file = _cache(scope, id);
    await _writes;
    if (file != null && await file.exists()) await file.delete();
  }

  Future<void> disconnect() => _run((gen, _) async {
    final scope = _scope!;
    final id = _profile?.id;
    _debounce?.cancel();
    await _storage.delete(key: scope);
    if (gen != _generation) return;
    _reset();
    if (id != null) await _deleteCache(scope, id);
  });

  void _edited(int id, FavEntry? entry) {
    if (entry == null) {
      // The v0 API has no "none" type. Never send a made-up collection state.
      final old = _entries.remove(id);
      final pending = _pending.remove(id);
      if (old != null) {
        // A queued edit may never reach Bangumi. Use the next confirmed
        // server status as the baseline instead of the optimistic edit.
        _hidden[id] = pending == null ? old.status.code : 0;
      }
    } else {
      _hidden.remove(id);
      _pending[id] = entry;
      _entries[id] = entry;
    }
    unawaited(_save());
    notifyListeners();
    if (_pending.isNotEmpty) _schedulePush();
  }

  void _schedulePush() {
    _debounce?.cancel();
    if (!_autoSync) return;
    _debounce = Timer(const Duration(milliseconds: 550), () {
      if (_autoSync && _pending.isNotEmpty) unawaited(_run(_push));
    });
  }

  Future<void> _push(
    int gen,
    BangumiCollectionApi api, {
    bool verified = false,
  }) async {
    if (api.useRelay && !verified && _pending.isNotEmpty) {
      final me = await api.verify(_token);
      if (gen != _generation) return;
      if (me.id != _profile!.id) throw const BangumiFailure('账号已变更，请重新连接。');
    }
    while (gen == _generation && _pending.isNotEmpty) {
      final edit = _pending.entries.first;
      await _writeSubject((_session, edit.key), () async {
        if (gen != _generation || !identical(_pending[edit.key], edit.value)) {
          return;
        }
        try {
          await api.setStatus(_token, edit.key, edit.value.status);
        } catch (error) {
          if (gen != _generation) return;
          if (!_uncertainWrite(error)) rethrow;
          // A lost response does not imply a failed write. Never replay it
          // here. Only retire this exact edit when Bangumi confirms it.
          BangumiReview? remote;
          try {
            remote = await api.review(
              _token,
              _profile!.username,
              edit.key,
              _session,
            );
          } catch (_) {
            // Preserve the original failure and the pending edit.
          }
          if (gen != _generation) return;
          if (remote?.collectionType != edit.value.status.code) rethrow;
        }
        if (gen != _generation) return;
        if (identical(_pending[edit.key], edit.value)) {
          _pending.remove(edit.key);
        }
        await _save();
      });
      if (gen != _generation) return;
      if (_pending.isNotEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 350));
      }
    }
  }

  void _merge(Map<int, FavEntry> remote) {
    _hidden.removeWhere(
      (id, status) =>
          !remote.containsKey(id) ||
          (status != 0 && remote[id]!.status.code != status),
    );
    _hidden.updateAll((id, _) => remote[id]!.status.code);
    remote.removeWhere((id, _) => _hidden.containsKey(id));
    // Older clients retained successful POSTs after treating 202 as an error.
    _pending.removeWhere((id, edit) => remote[id]?.status == edit.status);
    _entries
      ..clear()
      ..addAll(remote)
      ..addAll(_pending);
    _publish();
  }

  Future<void> _synchronize(int gen, BangumiCollectionApi api) async {
    final me = await api.verify(_token);
    if (gen != _generation) return;
    if (me.id != _profile!.id) throw const BangumiFailure('账号已变更，请重新连接。');
    _profile = me;
    final remote = await api.fetch(_token, me.username);
    if (gen != _generation) return;
    _merge(remote);
    if (_pending.isNotEmpty) {
      await _save();
      await _push(gen, api, verified: true);
    }
    if (gen != _generation) return;
    lastSync = DateTime.now();
    await _save();
  }

  Future<void> refresh({bool force = false}) async {
    if (_profile == null || busy || (!force && !_autoSync)) return;
    if (!force &&
        error == null &&
        lastSync != null &&
        _pending.isEmpty &&
        DateTime.now().difference(lastSync!) < const Duration(minutes: 15)) {
      return;
    }
    await _run(_synchronize);
  }

  @override
  void dispose() {
    _generation++;
    _scope = null;
    _invalidateReviews();
    _debounce?.cancel();
    _api?.close();
    super.dispose();
  }
}
