/// 账号服务 HTTP 客户端（Cloudflare Worker + D1）
///
/// 与 `bgm.kchan.top` 完全独立的一个域：`me.kchan.top`。
/// 这里只负责「发请求 / 解析错误」，不持有任何状态。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;

import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;
import 'package:http/http.dart' as http;

/// 账号接口候选地址：优先自定义域，多入口并发竞速 + 失败自动切换。
const List<String> kAccountBases = [
  'https://account.kchan.top',
  'https://me.kchan.top',
  'https://kchan-account.2056415316.workers.dev',
];

final RegExp _kDigitsAccountRe = RegExp(r'^\d{5,15}$');
final RegExp _kEmailAccountRe = RegExp(r'^[^\s@]+@[^\s@.]+(\.[^\s@.]+)+$');

/// 归一化账号标识（纯数字或邮箱），格式不合法返回 null。
String? normalizeAccountId(String raw) {
  final s = raw.trim().toLowerCase();
  if (s.isEmpty || s.length > 190) return null;
  if (_kDigitsAccountRe.hasMatch(s)) return s;
  if (_kEmailAccountRe.hasMatch(s)) return s;
  return null;
}

bool isValidAccountId(String raw) => normalizeAccountId(raw) != null;

bool isPureDigitsAccountId(String raw) => _kDigitsAccountRe.hasMatch(raw.trim());

/// 账号服务错误（带业务码，便于 UI 给准确文案）
class AccountException implements Exception {
  final String code;
  final String message;
  final int status;

  const AccountException(this.code, this.message, [this.status = 0]);

  /// 登录态失效（要静默登出，不能弹「网络错误」；改密/注销输错旧密码不算会话失效）
  bool get isUnauthorized =>
      code == 'UNAUTHORIZED' || (status == 401 && code != 'INVALID_CREDENTIALS');

  bool get isNetwork => code == 'NETWORK';

  @override
  String toString() => message;
}

/// A server-confirmed snapshot. Older app/server data may omit it.
class AccountActivity {
  final int level, score, registeredDays, activeDays, episodes, floor;
  final int? next;
  const AccountActivity({
    required this.level, required this.score, required this.registeredDays,
    required this.activeDays, required this.episodes, required this.floor, this.next,
  });

  static AccountActivity? parse(Object? data) {
    if (data is! Map) return null;
    for (final key in ['level', 'score', 'registeredDays', 'activeDays', 'episodes', 'floor']) {
      final value = data[key];
      if (value is! int || value < 0) return null;
    }
    final int level = data['level'], score = data['score'], floor = data['floor'];
    final next = data['next'];
    if (level < 1 || level > 10 || score > 1000 || floor > 1000 ||
        (level < 10 && (next is! int || next <= score || next > 1000 || floor > score)) ||
        (level == 10 && next != null)) {
      return null;
    }
    return AccountActivity(level: level, score: score, registeredDays: data['registeredDays'],
        activeDays: data['activeDays'], episodes: data['episodes'], floor: floor, next: next);
  }

  Map<String, dynamic> toJson() => {
    'level': level, 'score': score, 'registeredDays': registeredDays,
    'activeDays': activeDays, 'episodes': episodes, 'floor': floor, 'next': next,
  };

  // The profile request and a history push can finish out of order.
  bool advances(AccountActivity? old) => old == null ||
      (registeredDays >= old.registeredDays && activeDays >= old.activeDays &&
       episodes >= old.episodes && (activeDays != old.activeDays ||
       registeredDays != old.registeredDays || episodes != old.episodes || level != old.level));
}

class AccountUser {
  final AccountActivity? activity;
  final String id;
  final String email;
  final String name;
  final int avatarVer;
  final int createdAt;

  /// 服务端下发的身份标识：'owner' = 站长认证；其余由站长远程授予；'' = 普通用户。
  /// **只能由服务端决定**，客户端不参与判断（否则改个名字就能冒充）。
  final String badge;

  /// 服务端下发的认证显示文案（如「站长」「内测元老」「贡献者」或站长自定义称号）。
  final String badgeLabel;

  /// 主页头像框 ID（'' | 'aperture' | 'vermilion_seal' | 'frost_crystal'），跨设备同步。
  final String avatarFrame;

  const AccountUser({
    required this.id,
    required this.email,
    required this.name,
    this.avatarVer = 0,
    this.createdAt = 0,
    this.badge = '',
    this.badgeLabel = '',
    this.activity,
    this.avatarFrame = '',
  });

  /// 站长认证（只有站长本人的邮箱会拿到）
  bool get isOwner => badge == 'owner';

  /// 是否拥有任何由服务端下发的身份认证（站长或站长远程授予）
  bool get hasBadge => badge.trim().isNotEmpty;

  /// 实际展示的认证称号
  String get effectiveBadgeLabel {
    if (isOwner) return '站长';
    final l = badgeLabel.trim();
    if (l.isNotEmpty) return l;
    switch (badge.trim().toLowerCase()) {
      case 'pioneer':
        return '内测元老';
      case 'contributor':
        return '贡献者';
      case 'partner':
        return '赞助伙伴';
      case 'verified':
        return '认证用户';
      default:
        return '';
    }
  }

  AccountUser copyWith({
    String? name,
    int? avatarVer,
    String? badge,
    String? badgeLabel,
    AccountActivity? activity,
    String? avatarFrame,
  }) =>
      AccountUser(
        id: id,
        email: email,
        name: name ?? this.name,
        avatarVer: avatarVer ?? this.avatarVer,
        createdAt: createdAt,
        badge: badge ?? this.badge,
        badgeLabel: badgeLabel ?? this.badgeLabel,
        activity: activity ?? this.activity,
        avatarFrame: avatarFrame ?? this.avatarFrame,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'email': email,
        'name': name,
        'avatarVer': avatarVer,
        'createdAt': createdAt,
        'badge': badge,
        'badgeLabel': badgeLabel,
        if (activity != null) 'activity': activity!.toJson(),
        'avatarFrame': avatarFrame,
      };

  factory AccountUser.fromJson(Map<String, dynamic> j) => AccountUser(
        id: j['id']?.toString() ?? '',
        email: j['email']?.toString() ?? '',
        name: j['name']?.toString() ?? '',
        avatarVer: (j['avatarVer'] as num?)?.toInt() ?? 0,
        createdAt: (j['createdAt'] as num?)?.toInt() ?? 0,
        badge: j['badge']?.toString() ?? '',
        badgeLabel: j['badgeLabel']?.toString() ?? '',
        activity: AccountActivity.parse(j['activity']),
        avatarFrame: j['avatarFrame']?.toString() ?? '',
      );
}

class SessionInfo {
  final String id;
  final String device;
  final int createdAt;
  final int lastUsedAt;
  final bool current;

  const SessionInfo({
    required this.id,
    required this.device,
    required this.createdAt,
    required this.lastUsedAt,
    required this.current,
  });

  factory SessionInfo.fromJson(Map<String, dynamic> j) {
    // D1 里是 SQLite 的整数 0/1，但不同序列化可能给 bool —— 两种都认
    final cur = j['current'];
    return SessionInfo(
      id: j['id']?.toString() ?? '',
      device: j['device']?.toString() ?? '',
      createdAt: (j['created_at'] as num?)?.toInt() ?? 0,
      lastUsedAt: (j['last_used_at'] as num?)?.toInt() ?? 0,
      current: cur == true || cur == 1 || cur == '1',
    );
  }
}

/// 一条待同步的记录
class SyncRecord {
  final String kind; // fav | progress | history
  final String key;
  final String payload;
  final int updatedAt;
  final bool deleted;
  final int srvRev;

  const SyncRecord({
    required this.kind,
    required this.key,
    required this.payload,
    required this.updatedAt,
    this.deleted = false,
    this.srvRev = 0,
  });

  String get id => '$kind:$key';

  Map<String, dynamic> toPushJson() => {
        'kind': kind,
        'key': key,
        'payload': payload,
        'updatedAt': updatedAt,
        'deleted': deleted,
      };

  factory SyncRecord.fromJson(Map<String, dynamic> j) {
    // 服务端这个字段是 **布尔**（`!!r.deleted`），老版本客户端按 num 解析会崩，
    // 所以两种都认——不要再写成 `as num?`。
    final rawDeleted = j['deleted'];
    final deleted = rawDeleted == true ||
        rawDeleted == 1 ||
        rawDeleted == '1' ||
        rawDeleted == 'true';
    return SyncRecord(
      kind: j['kind']?.toString() ?? '',
      key: j['key']?.toString() ?? '',
      payload: j['payload'] is String
          ? j['payload'] as String
          : jsonEncode(j['payload'] ?? const {}),
      updatedAt: (j['updatedAt'] as num?)?.toInt() ?? 0,
      deleted: deleted,
      srvRev: (j['srvRev'] as num?)?.toInt() ?? 0,
    );
  }
}

class PullResult {
  final List<SyncRecord> records;
  final int cursor;
  final bool hasMore;

  final AccountActivity? activity;

  const PullResult({
    this.activity,
    required this.records,
    required this.cursor,
    this.hasMore = false,
  });
}

class AccountApi {
  AccountApi._();
  static final AccountApi instance = AccountApi._();

  String? _base;
  DateTime? _baseCheckedAt;
  Future<String>? _probing;

  /// 连接就绪状态（供登录页显示轻提示，便于用户确认通道正常）
  final ValueNotifier<String?> activeHost = ValueNotifier<String?>(null);

  /// 是否正在并发探测最快通道（用于区分「探测中」与「全部节点暂不可达」）
  final ValueNotifier<bool> probing = ValueNotifier<bool>(false);

  /// 全局复用：每次请求 new Client 会反复建连（§22.3 明确禁止）
  http.Client? _client;
  http.Client get _http => _client ??= http.Client();

  String get base => _base ?? kAccountBases.first;

  @visibleForTesting
  void setTestClient(http.Client? client, {String? base}) {
    _client?.close();
    _client = client;
    _base = base;
    _baseCheckedAt = base == null ? null : DateTime.now();
    activeHost.value = base == null ? null : Uri.tryParse(base)?.host;
    probing.value = false;
  }

  /// 并发竞速预热：同时向全部候选入口发 /health，谁最快返回 200 就钉谁。
  /// 登录页挂载时提前触发，等用户输完账号密码时 TLS 连接已经复用就绪。
  Future<String> prewarm({bool force = false}) {
    if (!force &&
        _base != null &&
        _baseCheckedAt != null &&
        DateTime.now().difference(_baseCheckedAt!) < const Duration(minutes: 30)) {
      return Future.value(_base!);
    }
    final existing = _probing;
    if (existing != null && !force) return existing;
    if (force) activeHost.value = null;
    probing.value = true;
    final future = _raceHealth();
    _probing = future;
    future.whenComplete(() {
      if (identical(_probing, future)) {
        _probing = null;
        probing.value = false;
      }
    });
    return future;
  }

  Future<String> _raceHealth() async {
    final winner = Completer<String?>();
    var remaining = kAccountBases.length;

    void finish(String? picked) {
      if (winner.isCompleted) return;
      if (picked != null) {
        winner.complete(picked);
        return;
      }
      remaining--;
      if (remaining <= 0) winner.complete(null);
    }

    for (final candidate in kAccountBases) {
      unawaited(() async {
        try {
          final r = await _http
              .get(
                Uri.parse('$candidate/health'),
                headers: const {'accept': 'application/json'},
              )
              .timeout(const Duration(seconds: 5));
          if (r.statusCode == 200 && r.body.contains('kchan-account')) {
            finish(candidate);
            return;
          }
        } catch (_) {}
        finish(null);
      }());
    }

    final chosen = await winner.future.timeout(
      const Duration(seconds: 6),
      onTimeout: () => null,
    );
    if (chosen != null) {
      _base = chosen;
      _baseCheckedAt = DateTime.now();
      activeHost.value = Uri.tryParse(chosen)?.host;
      return chosen;
    }
    _base ??= kAccountBases.first;
    return _base!;
  }

  List<String> _orderedBases() {
    final cur = _base;
    if (cur == null || !kAccountBases.contains(cur)) {
      return List<String>.of(kAccountBases);
    }
    return <String>[cur, for (final b in kAccountBases) if (b != cur) b];
  }

  static bool _isRetryableGatewayStatus(int status) =>
      status == 502 || status == 503 || status == 504 ||
      status == 520 || status == 521 || status == 522 ||
      status == 524 || status == 525 || status == 530;

  Future<Map<String, dynamic>> _json(
    String method,
    String path, {
    Map<String, dynamic>? body,
    String? token,
    Duration timeout = const Duration(seconds: 12),
  }) async {
    // 预热最多等 800ms：避免冷启动刚打开就点「登录」时干等 6 秒 /health 超时才发真正请求
    if (_base == null) {
      await prewarm().timeout(
        const Duration(milliseconds: 800),
        onTimeout: () => base,
      );
    }
    final headers = <String, String>{
      'accept': 'application/json',
      if (body != null) 'content-type': 'application/json',
      if (token != null && token.isNotEmpty) 'authorization': 'Bearer $token',
    };
    final encodedBody = body == null ? null : jsonEncode(body);
    final candidates = _orderedBases();
    AccountException? lastNetworkErr;

    for (var i = 0; i < candidates.length; i++) {
      final candidate = candidates[i];
      final uri = Uri.parse('$candidate$path');
      http.Response r;
      try {
        switch (method) {
          case 'POST':
            r = await _http
                .post(uri, headers: headers, body: encodedBody)
                .timeout(timeout);
            break;
          case 'PATCH':
            r = await _http
                .patch(uri, headers: headers, body: encodedBody ?? '{}')
                .timeout(timeout);
            break;
          case 'DELETE':
            r = await _http
                .delete(uri, headers: headers, body: encodedBody)
                .timeout(timeout);
            break;
          default:
            r = await _http.get(uri, headers: headers).timeout(timeout);
        }
      } on SocketException {
        lastNetworkErr = const AccountException('NETWORK', '连不上账号服务，正在尝试切换通道，请稍后再试');
        continue;
      } on HttpException {
        lastNetworkErr = const AccountException('NETWORK', '网络波动，请稍后再试');
        continue;
      } on TimeoutException {
        lastNetworkErr = const AccountException('NETWORK', '连接超时，请检查网络后重试');
        continue;
      } catch (e) {
        if (e is AccountException) rethrow;
        lastNetworkErr = const AccountException('NETWORK', '网络超时，请检查网络后重试');
        continue;
      }

      Map<String, dynamic>? data;
      try {
        final t = utf8.decode(r.bodyBytes);
        if (t.trim().isNotEmpty) data = jsonDecode(t) as Map<String, dynamic>;
      } catch (_) {/* 非 JSON（比如网关错误页） */}

      if (r.statusCode >= 200 && r.statusCode < 300 && (data?['ok'] == true)) {
        _base = candidate;
        _baseCheckedAt = DateTime.now();
        activeHost.value = Uri.tryParse(candidate)?.host;
        return data ?? const {};
      }

      // 5xx 网关错误自动切下一个备用节点；最后一个节点同样标记为 NETWORK 以便前端重试与重测通道
      if (_isRetryableGatewayStatus(r.statusCode)) {
        lastNetworkErr = AccountException(
          'NETWORK',
          '账号服务节点繁忙（网关错误 ${r.statusCode}），请稍后重试',
          r.statusCode,
        );
        if (i + 1 < candidates.length) continue;
        activeHost.value = null;
        throw lastNetworkErr;
      }

      final err = data?['error'];
      final code = (err is Map ? err['code']?.toString() : null) ?? 'HTTP_${r.statusCode}';
      final msg = (err is Map ? err['message']?.toString() : null) ??
          '请求失败（${r.statusCode}）';
      throw AccountException(code, msg, r.statusCode);
    }

    activeHost.value = null;
    throw lastNetworkErr ??
        const AccountException('NETWORK', '连不上账号服务，请检查网络后重试');
  }

  Future<Map<String, dynamic>> danmakuPage(
    int subjectId, int episodeKey, {String? token, int? before}
  ) => _json('GET', '/danmaku?subjectId=$subjectId&episodeKey=$episodeKey'
      '${before == null ? "" : "&before=$before"}',
      token: token, timeout: const Duration(seconds: 8));

  Future<Map<String, dynamic>> sendDanmaku(
    int subjectId, int episodeKey, int timeMs, String text, String token,
  ) async {
    final random = Random.secure();
    // 两个账号域名之间重试必须使用同一个请求标识。
    final nonce = List.generate(16, (_) =>
        random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    final data = await _json('POST', '/danmaku', token: token,
        timeout: const Duration(seconds: 4), body: {
      'subjectId': subjectId, 'episodeKey': episodeKey,
      'timeMs': timeMs, 'text': text, 'nonce': nonce,
    });
    return data['item'] as Map<String, dynamic>;
  }

  /* ───────── 认证 ───────── */

  Future<({String token, int expiresAt, AccountUser user})> register({
    required String email,
    required String password,
    required String name,
    String device = '',
  }) async {
    final j = await _json('POST', '/auth/register', body: {
      'email': email,
      'password': password,
      'name': name,
      'device': device,
    });
    return (
      token: j['token']?.toString() ?? '',
      expiresAt: (j['expiresAt'] as num?)?.toInt() ?? 0,
      user: AccountUser.fromJson((j['user'] as Map?)?.cast<String, dynamic>() ?? const {}),
    );
  }

  Future<({String token, int expiresAt, AccountUser user})> login({
    required String email,
    required String password,
    String device = '',
  }) async {
    final j = await _json('POST', '/auth/login', body: {
      'email': email,
      'password': password,
      'device': device,
    });
    return (
      token: j['token']?.toString() ?? '',
      expiresAt: (j['expiresAt'] as num?)?.toInt() ?? 0,
      user: AccountUser.fromJson((j['user'] as Map?)?.cast<String, dynamic>() ?? const {}),
    );
  }

  Future<void> logout(String token) => _json('POST', '/auth/logout', token: token);

  Future<({AccountUser user, int expiresAt})> me(String token) async {
    final j = await _json('GET', '/me', token: token);
    return (
      user: AccountUser.fromJson((j['user'] as Map?)?.cast<String, dynamic>() ?? const {}),
      expiresAt: (j['expiresAt'] as num?)?.toInt() ?? 0,
    );
  }

  Future<AccountUser> updateName(String token, String name) async {
    final j = await _json('PATCH', '/me', token: token, body: {'name': name});
    return AccountUser.fromJson((j['user'] as Map?)?.cast<String, dynamic>() ?? const {});
  }

  Future<AccountUser> updateAvatarFrame(String token, String avatarFrame) async {
    final j = await _json('PATCH', '/me', token: token, body: {'avatarFrame': avatarFrame});
    return AccountUser.fromJson((j['user'] as Map?)?.cast<String, dynamic>() ?? const {});
  }

  Future<void> changePassword(String token, String oldPassword, String newPassword) =>
      _json('POST', '/me/password', token: token, body: {
        'oldPassword': oldPassword,
        'newPassword': newPassword,
      });

  Future<int> uploadAvatar(String token, List<int> bytes, {String mime = 'image/jpeg'}) async {
    if (_base == null) await prewarm();
    final candidates = _orderedBases();
    AccountException? lastNetErr;
    for (var i = 0; i < candidates.length; i++) {
      final candidate = candidates[i];
      try {
        final r = await _http
            .put(
              Uri.parse('$candidate/me/avatar'),
              headers: {
                'authorization': 'Bearer $token',
                'content-type': mime,
              },
              body: bytes,
            )
            .timeout(const Duration(seconds: 25));
        Map<String, dynamic>? data;
        try {
          data = jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
        } catch (_) {}
        if (r.statusCode == 200 && data?['ok'] == true) {
          _base = candidate;
          _baseCheckedAt = DateTime.now();
          return (data?['avatarVer'] as num?)?.toInt() ?? 1;
        }
        if (_isRetryableGatewayStatus(r.statusCode)) {
          lastNetErr = AccountException('NETWORK', '头像上传节点繁忙（${r.statusCode}），请重试', r.statusCode);
          if (i + 1 < candidates.length) continue;
          activeHost.value = null;
          throw lastNetErr;
        }
        final err = data?['error'];
        throw AccountException(
          (err is Map ? err['code']?.toString() : null) ?? 'UPLOAD_FAILED',
          (err is Map ? err['message']?.toString() : null) ?? '头像上传失败（${r.statusCode}）',
          r.statusCode,
        );
      } on AccountException {
        rethrow;
      } catch (_) {
        lastNetErr = const AccountException('NETWORK', '头像上传失败，请检查网络');
      }
    }
    throw lastNetErr ?? const AccountException('NETWORK', '头像上传失败，请检查网络');
  }

  Future<int> deleteAvatar(String token) async {
    final j = await _json('DELETE', '/me/avatar', token: token);
    return (j['avatarVer'] as num?)?.toInt() ?? 0;
  }

  Future<List<SessionInfo>> sessions(String token) async {
    final j = await _json('GET', '/me/sessions', token: token);
    final list = (j['sessions'] as List?) ?? const [];
    return [
      for (final e in list.whereType<Map>())
        SessionInfo.fromJson(e.cast<String, dynamic>()),
    ];
  }

  Future<void> revokeSession(String token, String id) =>
      _json('DELETE', '/me/sessions/$id', token: token);

  Future<void> deleteAccount(String token, String password) =>
      _json('DELETE', '/me', token: token, body: {'password': password});

  /* ───────── 同步 ───────── */

  Future<PullResult> pull(String token, {int since = 0, int limit = 500}) async {
    final j = await _json(
      'GET',
      '/sync/pull?since=$since&limit=$limit',
      token: token,
      timeout: const Duration(seconds: 25),
    );
    final list = (j['records'] as List?) ?? const [];
    return PullResult(
      activity: AccountActivity.parse(j['activity']),
      records: [
        for (final e in list.whereType<Map>())
          SyncRecord.fromJson(e.cast<String, dynamic>()),
      ],
      cursor: (j['cursor'] as num?)?.toInt() ?? since,
      hasMore: j['hasMore'] == true,
    );
  }

  Future<int> push(String token, List<SyncRecord> records, {void Function(AccountActivity)? onActivity}) async {
    if (records.isEmpty) return 0;
    final j = await _json('POST', '/sync/push', token: token, body: {
      'records': [for (final r in records) r.toPushJson()],
    }, timeout: const Duration(seconds: 20));
    final activity = AccountActivity.parse(j['activity']);
    if (activity != null) onActivity?.call(activity);
    return (j['accepted'] as num?)?.toInt() ?? 0;
  }

  /// 头像公开地址（带版本号，可长缓存）
  String avatarUrl(String userId, int ver) =>
      '$base/avatar/$userId?v=$ver';
}
