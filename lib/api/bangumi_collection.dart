import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:http/http.dart' as http;

import '../models.dart';
import 'bangumi_routes.dart';
import '../store/local_store.dart';
import '../theme.dart' show kAppVersionNumber;

class BangumiFailure implements Exception {
  const BangumiFailure(this.message, {this.unconfirmed = false});
  final String message;
  final bool unconfirmed;
}

typedef BangumiProfile = ({
  int id,
  String username,
  String name,
  String avatar,
});

/// Each subject has one review on the user's Bangumi collection.
class BangumiReview {
  const BangumiReview({
    required this.subjectId,
    required this.session,
    this.collected = false,
    this.collectionType,
    this.isPrivate = false,
    this.updatedAt = 0,
    this.text = '',
    this.rate = 0,
    this.tags = const [],
  });
  static const maxLength = 380;
  static const maxTags = 10;
  final int subjectId, session, updatedAt;
  final int? collectionType;
  final bool collected, isPrivate;
  final String text;
  final int rate;
  final List<String> tags;

  static bool validTag(String tag) =>
      tag.isNotEmpty && !RegExp(r'\s').hasMatch(tag);

  Map<String, dynamic> changes(String comment, int score, List<String> chosen) {
    if (comment.trim().isEmpty) throw const BangumiFailure('请填写吐槽内容。');
    if (comment.runes.length > maxLength) {
      throw const BangumiFailure('吐槽最多 380 个字符。');
    }
    if (score < 0 || score > 10) throw const BangumiFailure('请选择 1–10 分。');
    if (chosen.length > maxTags ||
        chosen.toSet().length != chosen.length ||
        !chosen.every(validTag)) {
      throw const BangumiFailure('最多选择 10 个不重复且不含空格的标签。');
    }
    return {
      if (comment.trim() != text) 'comment': comment.trim(),
      if (rate != score) 'rate': score,
      if (!listEquals(tags, chosen)) 'tags': List<String>.of(chosen),
    };
  }

  BangumiReview updated(String comment, int score, List<String> chosen) =>
      BangumiReview(
        subjectId: subjectId,
        session: session,
        collected: true,
        collectionType: collectionType,
        isPrivate: isPrivate,
        updatedAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
        text: comment.trim(),
        rate: score,
        tags: List.unmodifiable(chosen),
      );
}

/// Authenticated requests must never enter the public metadata mirror race.
class BangumiCollectionApi {
  BangumiCollectionApi(this._client, {this.createBackup});
  final http.Client Function()? createBackup;
  http.Client? _backup;
  final http.Client _client;
  bool useRelay = false;
  bool _closed = false;
  // Remember only the healthy host between the read and a subsequent edit.
  static String _lastHealthyHost = 'bgm.kchan.top';
  late String _relayHost = createBackup == null
      ? 'bgm.kchan.top'
      : _lastHealthyHost;
  void close() {
    _closed = true;
    _client.close();
    _backup?.close();
  }

  Future<Map<String, dynamic>> _request(
    String token,
    List<String> path, {
    Map<String, String>? query,
    String method = 'GET',
    Map<String, dynamic>? body,
    bool missingAllowed = false,
  }) async {
    final url = Uri(
      scheme: 'https',
      host: 'api.bgm.tv',
      pathSegments: ['v0', ...path],
      queryParameters: query,
    );
    final relay = useRelay;
    Future<http.Response> send(String host) async {
      if (_closed) throw const BangumiFailure('连接已关闭，请重试。');
      final request =
          http.Request(
              relay ? 'POST' : method,
              relay ? Uri.https(host, '/_kchan/bangumi') : url,
            )
            ..followRedirects = false
            ..headers.addAll({
              'User-Agent':
                  'Koyome/Kchan/$kAppVersionNumber (https://github.com/Koyome/kchan)',
              'Authorization': 'Bearer $token',
              'Accept': 'application/json',
              'Cache-Control': 'no-store',
            });
      final data = relay
          ? {
              'method': method,
              'path': url.path,
              if (query != null) 'query': query,
              if (body != null) 'payload': body,
            }
          : body;
      if (data != null) {
        // Bangumi checks this header literally. Encode UTF-8 in the body.
        request.headers['Content-Type'] = 'application/json';
        request.bodyBytes = utf8.encode(jsonEncode(data));
      }
      final client = relay && host == 'api.kchan.top' && createBackup != null
          ? (_backup ??= createBackup!())
          : _client;
      final response = await client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(Duration(seconds: !relay && path.first == 'me' ? 7 : 18));
      if (relay &&
          (!response.headers.entries.any(
                (h) =>
                    h.key.toLowerCase() == 'x-kchan-bangumi' && h.value == '1',
              ) ||
              response.statusCode >= 500 ||
              (response.statusCode >= 300 && response.statusCode < 400))) {
        final stage = body != null
            ? '写入收藏'
            : path.first == 'me'
            ? '验证账号'
            : '读取收藏';
        throw BangumiFailure(
          'K酱中转$stage失败（HTTP ${response.statusCode}），请稍后重试。',
          unconfirmed: body != null,
        );
      }
      return response;
    }

    late final http.Response response;
    if (relay && method == 'GET') {
      // Only these two first-party hosts have the dedicated non-caching route.
      final first = _relayHost;
      final read = await firstBangumiRead([
        first,
        first == 'bgm.kchan.top' ? 'api.kchan.top' : 'bgm.kchan.top',
      ], (host) async => (host, await send(host)));
      _relayHost = read.$1;
      if (!_closed && createBackup != null) _lastHealthyHost = _relayHost;
      response = read.$2;
    } else {
      response = await send(relay ? _relayHost : url.host);
    }
    switch (response.statusCode) {
      case 404:
        if (missingAllowed) return const {'missing': true};
        throw const BangumiFailure('Bangumi 收藏不存在或已变更，请重新打开后确认。');
      case 400:
      case 422:
        throw const BangumiFailure('Bangumi 未接受这次修改，请检查内容、评分和标签。');
      case 401:
        throw const BangumiFailure('Access Token 无效或已过期，请重新连接。');
      case 403:
        throw const BangumiFailure('Bangumi 拒绝访问，请检查令牌的收藏读写权限。');
      case 415:
        throw const BangumiFailure('Bangumi 拒绝了提交格式（HTTP 415），请更新 K酱后重试。');
      case 429:
        throw const BangumiFailure('操作过于频繁，请稍后同步。');
    }
    // POST upserts return 202 without a body. PATCH and the relay return 204.
    if (body != null) {
      final code = response.statusCode;
      if (code == 204 || (method == 'POST' && code == 202)) return {};
      final type = response.headers['content-type']?.toLowerCase() ?? '';
      if (code == 200 &&
          (response.bodyBytes.isEmpty || type.contains('application/json'))) {
        return {};
      }
    }
    if (body != null || response.statusCode != 200) {
      final code = response.statusCode;
      throw BangumiFailure(
        'Bangumi 请求失败（HTTP $code）',
        unconfirmed: body != null && (code >= 500 || code < 400),
      );
    }
    return jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
  }

  Future<BangumiProfile> verify(String token) async {
    if (!RegExp(r'^[\x21-\x7e]{1,2048}$').hasMatch(token)) {
      throw const BangumiFailure('请粘贴完整的 Access Token。');
    }
    final me = await _request(token, ['me']);
    final id = me['id'];
    final avatar = me['avatar'];
    final username = (me['username'] as String? ?? '').trim();
    final nickname = (me['nickname'] as String? ?? '').trim();
    if (id is! int ||
        id <= 0 ||
        username.isEmpty ||
        username == '.' ||
        username == '..') {
      throw const FormatException();
    }
    return (
      id: id,
      username: username,
      name: nickname.isEmpty ? username : nickname,
      avatar: avatar is Map
          ? (avatar['large'] ?? avatar['medium'] ?? avatar['small'] ?? '')
                .toString()
          : '',
    );
  }

  Future<Map<int, FavEntry>> fetch(String token, String username) async {
    final entries = <int, FavEntry>{};
    int offset = 0;
    while (true) {
      final page = await _request(
        token,
        ['users', username, 'collections'],
        query: {'subject_type': '2', 'limit': '50', 'offset': '$offset'},
      );
      final rows = page['data'] as List;
      final total = page['total'] as int;
      if (total < 0 ||
          (rows.isEmpty && offset < total) ||
          (page['offset'] != null && page['offset'] != offset)) {
        throw const FormatException();
      }
      for (final row in rows.cast<Map<String, dynamic>>()) {
        if (row['subject_type'] != null && row['subject_type'] != 2) continue;
        final status = FavStatus.fromCode(row['type'] as int);
        if (status == FavStatus.none) continue;
        final subject = Subject.fromJson(
          row['subject'] as Map<String, dynamic>,
        );
        if (subject.id < 1 ||
            (row['subject_id'] != null && row['subject_id'] != subject.id)) {
          throw const FormatException();
        }
        entries[subject.id] = FavEntry(
          subject: subject,
          status: status,
          updatedAt:
              DateTime.tryParse(
                row['updated_at']?.toString() ?? '',
              )?.millisecondsSinceEpoch ??
              0,
        );
      }
      offset += rows.length;
      if (offset >= total) return entries;
    }
  }

  Future<void> setStatus(String token, int id, FavStatus status) async {
    if (id <= 0 || status == FavStatus.none) return;
    await _request(
      token,
      ['users', '-', 'collections', '$id'],
      method: 'POST',
      body: {'type': status.code},
    );
  }

  Future<BangumiReview> review(
    String token,
    String username,
    int id,
    int session,
  ) async {
    final json = await _request(token, [
      'users',
      username,
      'collections',
      '$id',
    ], missingAllowed: true);
    if (json['missing'] == true) {
      return BangumiReview(subjectId: id, session: session);
    }
    if (json['subject_id'] != id ||
        (json['subject_type'] != null && json['subject_type'] != 2)) {
      throw const FormatException();
    }
    return BangumiReview(
      subjectId: id,
      session: session,
      collected: true,
      collectionType: json['type'] as int?,
      isPrivate: json['private'] == true,
      updatedAt:
          (DateTime.tryParse(
                json['updated_at']?.toString() ?? '',
              )?.millisecondsSinceEpoch ??
              0) ~/
          1000,
      text: (json['comment'] as String? ?? '').trim(),
      rate: json['rate'] as int? ?? 0,
      tags: List.unmodifiable(
        (json['tags'] as List? ?? const []).cast<String>(),
      ),
    );
  }

  Future<void> saveReview(
    String token,
    BangumiReview before,
    FavStatus status,
    String text,
    int rate,
    List<String> tags,
  ) async {
    if (before.subjectId <= 0 || status == FavStatus.none) {
      throw const BangumiFailure('请先追番后再发表吐槽。');
    }
    final fields = before.changes(text, rate, tags);
    if (fields.isEmpty) return;
    await _request(
      token,
      ['users', '-', 'collections', before.subjectId.toString()],
      method: before.collected ? 'PATCH' : 'POST',
      body: {if (!before.collected) 'type': status.code, ...fields},
    );
  }
}
