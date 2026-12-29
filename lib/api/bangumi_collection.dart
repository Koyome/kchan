import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../models.dart';
import '../store/local_store.dart';
import '../theme.dart' show kAppVersionNumber;

class BangumiFailure implements Exception {
  const BangumiFailure(this.message);
  final String message;
}

typedef BangumiProfile = ({int id, String username, String name});

/// Authenticated requests must never enter the public metadata mirror race.
class BangumiCollectionApi {
  BangumiCollectionApi(this._client);
  final http.Client _client;
  void close() => _client.close();

  Future<Map<String, dynamic>> _request(
    String token,
    List<String> path, {
    Map<String, String>? query,
    FavStatus? status,
  }) async {
    final url = Uri(
      scheme: 'https',
      host: 'api.bgm.tv',
      pathSegments: ['v0', ...path],
      queryParameters: query,
    );
    final request = http.Request(status == null ? 'GET' : 'POST', url)
      ..followRedirects = false
      ..headers.addAll({
        'User-Agent':
            'Koyome/Kchan/$kAppVersionNumber (https://github.com/Koyome/kchan)',
        'Authorization': 'Bearer $token',
        'Accept': 'application/json',
      });
    if (status != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode({'type': status.code});
    }
    final response = await _client
        .send(request)
        .then(http.Response.fromStream)
        .timeout(const Duration(seconds: 15));
    switch (response.statusCode) {
      case 401:
        throw const BangumiFailure('Access Token 无效或已过期，请重新连接。');
      case 403:
        throw const BangumiFailure('Bangumi 拒绝访问，请检查令牌的收藏读写权限。');
      case 429:
        throw const BangumiFailure('操作过于频繁，请稍后同步。');
    }
    if (status != null && [200, 204].contains(response.statusCode)) return {};
    if (response.statusCode != 200) {
      final code = response.statusCode;
      throw BangumiFailure('Bangumi 请求失败（HTTP $code）');
    }
    return jsonDecode(utf8.decode(response.bodyBytes)) as Map<String, dynamic>;
  }

  Future<BangumiProfile> verify(String token) async {
    if (!RegExp(r'^[\x21-\x7e]{1,2048}$').hasMatch(token)) {
      throw const BangumiFailure('请粘贴完整的 Access Token。');
    }
    final me = await _request(token, ['me']);
    final id = me['id'];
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
    await _request(token, ['users', '-', 'collections', '$id'], status: status);
  }
}
