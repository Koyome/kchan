/// 同步的**纯逻辑**（不碰网络、不碰存储，方便单测）
///
/// 三种记录：
///   fav      收藏（含状态、番剧快照）
///   progress 该番的观看进度（已看集集合 + 最近一集 + 位置）
///   history  单集历史（一部番一集一条）
///
/// 冲突策略：
///   · 收藏 / 历史：`updated_at` 新的赢（Last-Write-Wins）；
///   · 进度：**已看集合并集**（宁可多记不可丢），其余字段 LWW；
///   · 删除：墓碑同样参与 LWW，`updated_at` 相同时删除优先。
library;

import 'dart:convert';

import '../../store/local_store.dart';
import 'account_api.dart';

enum SyncKind { fav, progress, history }

String kindName(SyncKind k) => switch (k) {
      SyncKind.fav => 'fav',
      SyncKind.progress => 'progress',
      SyncKind.history => 'history',
    };

SyncKind? kindOf(String s) => switch (s) {
      'fav' => SyncKind.fav,
      'progress' => SyncKind.progress,
      'history' => SyncKind.history,
      _ => null,
    };

String favKey(int subjectId) => '$subjectId';
String progressKey(int subjectId) => '$subjectId';

/// 集号固定两位小数，保证两台设备生成同一个 key
String historyKey(int subjectId, double epSort) =>
    '$subjectId:${epSort.toStringAsFixed(2)}';

class HistoryKeyParts {
  final int subjectId;
  final double epSort;
  const HistoryKeyParts(this.subjectId, this.epSort);
}

HistoryKeyParts? parseHistoryKey(String key) {
  final i = key.indexOf(':');
  if (i <= 0) return null;
  final sid = int.tryParse(key.substring(0, i));
  final sort = double.tryParse(key.substring(i + 1));
  if (sid == null || sort == null) return null;
  return HistoryKeyParts(sid, sort);
}

class SyncMerge {
  /// 远端是否胜出（同时间戳时删除优先）
  static bool remoteWins({
    required int remoteAt,
    required int localAt,
    required bool remoteDeleted,
  }) {
    if (remoteAt != localAt) return remoteAt > localAt;
    return remoteDeleted;
  }

  /// 进度合并：已看集合并集 + 其余字段 LWW
  ///
  /// 返回的对象可能和 local 是同一个引用（没有变化时），调用方按 payload 判断即可。
  static ProgressEntry mergeProgress(ProgressEntry local, ProgressEntry remote) {
    final union = <double>{...local.watchedSorts, ...remote.watchedSorts};
    final grew = union.length != local.watchedSorts.length;
    final remoteNewer = remote.updatedAt > local.updatedAt;

    final base = remoteNewer ? remote : local;
    final merged = ProgressEntry(
      subject: base.subject,
      watched: union,
      lastEpSort: base.lastEpSort,
      lastEpId: base.lastEpId,
      lastPositionMs: base.lastPositionMs,
      // 并集带来新内容时 +1，否则对方那条合法的「更新」会被服务端 LWW 挡住
      updatedAt: grew ? (base.updatedAt + 1) : base.updatedAt,
    );
    return merged;
  }

  /// 历史条目合并（LWW：谁的 watchedAt 新用谁）
  static HistoryEntry pickHistory(HistoryEntry local, HistoryEntry remote) =>
      remote.watchedAt >= local.watchedAt ? remote : local;

  /// 从收藏条目解析 payload（失败返回 null，调用方跳过该条）
  static FavEntry? favFromPayload(String payload) {
    try {
      final s = payload.trim();
      if (s.isEmpty) return null;
      final e = FavEntry.fromJson(_asMap(s));
      if (e.subject.id <= 0) return null;
      return e;
    } catch (_) {
      return null;
    }
  }

  static ProgressEntry? progressFromPayload(String payload) {
    try {
      final e = ProgressEntry.fromJson(_asMap(payload));
      if (e.subject.id <= 0) return null;
      return e;
    } catch (_) {
      return null;
    }
  }

  static HistoryEntry? historyFromPayload(String payload) {
    try {
      final e = HistoryEntry.fromJson(_asMap(payload));
      if (e.subject.id <= 0) return null;
      return e;
    } catch (_) {
      return null;
    }
  }

  static Map<String, dynamic> _asMap(String payload) {
    final d = jsonDecode(payload);
    if (d is Map) return d.cast<String, dynamic>();
    throw const FormatException('payload 不是对象');
  }

  /// 计算「需要推给服务端」的记录
  ///
  /// 入参：
  ///   local     本地全量记录
  ///   server    服务端已知状态（id → payload，null 表示已删除）
  ///   serverAt  服务端已知的 updatedAt
  ///   tomb      本地墓碑（id → deletedAt），**会被写入**
  ///
  /// 规则：
  ///   · 本地内容与服务端一致 → 不推；
  ///   · 本地比服务端旧 → 不推（等下一次拉取覆盖本地）；
  ///   · 本地有、服务端没有 → 推；
  ///   · 服务端有、本地没有 → 生成墓碑（时间戳取 max(now, 服务端+1)，保证能落库）。
  static List<SyncRecord> computeDiff({
    required List<SyncRecord> local,
    required Map<String, String?> server,
    required Map<String, int> serverAt,
    required Map<String, int> tomb,
    required int now,
  }) {
    final out = <SyncRecord>[];
    final localIds = <String>{};

    for (final r in local) {
      localIds.add(r.id);
      final known = server.containsKey(r.id);
      final srvPayload = server[r.id];
      final srvAt = serverAt[r.id] ?? 0;
      if (known && srvPayload == r.payload) continue;
      if (known && r.updatedAt < srvAt) continue;

      // 本地墓碑比本地数据新 → 说明「先删后又被拉回来」，尊重墓碑
      final tombAt = tomb[r.id];
      if (tombAt != null && tombAt > r.updatedAt) continue;

      out.add(r);
    }

    final candidates = <String>{...server.keys, ...tomb.keys};
    for (final id in candidates) {
      if (localIds.contains(id)) continue;
      // 服务端已经是删除态 → 无需再推（墓碑只在「服务端还认为它活着」时才有意义）
      if (server.containsKey(id) && server[id] == null) continue;
      final at = tomb[id] ?? (now > (serverAt[id] ?? 0) ? now : (serverAt[id]! + 1));
      tomb[id] = at;
      final i = id.indexOf(':');
      if (i <= 0) continue;
      out.add(SyncRecord(
        kind: id.substring(0, i),
        key: id.substring(i + 1),
        payload: '{}',
        updatedAt: at,
        deleted: true,
      ));
    }

    return out;
  }
}
