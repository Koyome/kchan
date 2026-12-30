/// Bangumi「吐槽」评论区（对齐 Kazumi 的 `info_comments_view`）
///
/// ## 数据从哪来
///
/// Kazumi 用的是 Next API：
/// ```
/// GET {mirror}/p1/subjects/{id}/comments?limit=20&offset=0
/// → { "data": [ { "user": {...}, "rate": 8, "comment": "...", "updatedAt": 169... } ],
///     "total": 123 }
/// ```
/// 官方 `next.bgm.tv` 在国内直连不通，所以走我们自己的反代
/// `https://bgm.kchan.top/p1/...`（Worker 已把它转发到 next.bgm.tv）。
///
/// ## 为什么要有兜底链
///
/// 反代路径是**服务端白名单**决定的：一旦 Worker 还没更新到支持
/// `/p1/subjects/{id}/comments`，这里必须优雅降级（显示「评论加载失败」+
/// 重试），而不是把详情页拖垮。所以：
///   - 主反代优先，慢请求由备用域名和官方 Next 补位；
///   - 分阶段超时；
///   - 结果带 60 秒内存缓存（切 tab / 滚动回来不重复请求）；
///   - 任何异常都转成 [CommentsException]，绝不向外抛未捕获异常。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show kIsWeb;

import 'bangumi_api.dart' show BangumiApi;
import 'bangumi_routes.dart';
import 'system_proxy.dart' show createProxyAwareDnsClient;
import 'diag_log.dart' show kLog;

/// 一条吐槽
class BangumiComment {
  const BangumiComment({
    required this.userId,
    required this.nickname,
    required this.avatar,
    required this.rate,
    required this.text,
    required this.updatedAt,
  });

  final int userId;
  final String nickname;
  final String avatar;
  final int rate;
  final String text;

  /// 秒级时间戳
  final int updatedAt;

  DateTime? get time {
    if (updatedAt <= 0) return null;
    return DateTime.fromMillisecondsSinceEpoch(updatedAt * 1000);
  }

  String get dateLabel {
    final t = time;
    if (t == null) return '';
    final now = DateTime.now();
    final diff = now.difference(t);
    if (diff.inMinutes < 1) return '刚刚';
    if (diff.inHours < 1) return '${diff.inMinutes} 分钟前';
    if (diff.inDays < 1) return '${diff.inHours} 小时前';
    if (diff.inDays < 30) return '${diff.inDays} 天前';
    return '${t.year}-${t.month.toString().padLeft(2, '0')}-'
        '${t.day.toString().padLeft(2, '0')}';
  }

  static BangumiComment? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final m = raw.cast<dynamic, dynamic>();
    final user = (m['user'] is Map)
        ? (m['user'] as Map).cast<dynamic, dynamic>()
        : const <dynamic, dynamic>{};
    final av = (user['avatar'] is Map)
        ? (user['avatar'] as Map).cast<dynamic, dynamic>()
        : const <dynamic, dynamic>{};
    final text = (m['comment'] ?? '').toString().trim();
    if (text.isEmpty) return null; // 只有评分没写内容的，不占版面
    final nick = (user['nickname'] ?? user['username'] ?? '').toString();
    return BangumiComment(
      userId: (user['id'] is num) ? (user['id'] as num).toInt() : 0,
      nickname: nick.isEmpty ? '匿名' : nick,
      avatar: (av['large'] ?? av['medium'] ?? av['small'] ?? '').toString(),
      rate: (m['rate'] is num) ? (m['rate'] as num).toInt() : 0,
      text: text,
      updatedAt: (m['updatedAt'] is num) ? (m['updatedAt'] as num).toInt() : 0,
    );
  }
}

/// 一页吐槽
class CommentsPage {
  const CommentsPage({
    required this.items,
    required this.total,
    this.consumed = 0,
  });
  final int consumed;
  final List<BangumiComment> items;
  final int total;
}

class CommentsException implements Exception {
  const CommentsException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 吐槽拉取器（带缓存 + 多候选地址）
class BangumiComments {
  BangumiComments._();

  /// 内存缓存：subjectId → (时间, 第一页)
  static final Map<int, ({DateTime at, CommentsPage page})> _firstPage = {};
  static const Duration _ttl = Duration(seconds: 60);

  static const _bases = [
    'https://bgm.kchan.top',
    'https://api.kchan.top',
    'https://next.bgm.tv',
  ];

  /// 拉第一页（带缓存）。[force] 为 true 时跳过缓存（下拉刷新/自动刷新用）。
  static Future<CommentsPage> firstPage(
    int subjectId, {
    int limit = 20,
    bool force = false,
  }) async {
    if (subjectId <= 0) {
      return const CommentsPage(items: [], total: 0);
    }
    final hit = _firstPage[subjectId];
    if (!force && hit != null && DateTime.now().difference(hit.at) < _ttl) {
      return hit.page;
    }
    final page = await _fetch(subjectId, limit: limit, offset: 0);
    _firstPage[subjectId] = (at: DateTime.now(), page: page);
    return page;
  }

  /// 拉下一页（分页加载更多）
  static Future<CommentsPage> more(
    int subjectId, {
    required int offset,
    int limit = 20,
  }) {
    return _fetch(subjectId, limit: limit, offset: offset);
  }

  static Future<CommentsPage> _fetch(
    int subjectId, {
    required int limit,
    required int offset,
  }) async {
    if (kIsWeb) return const CommentsPage(items: [], total: 0);
    final active = <HttpClient>{};
    try {
      return await firstBangumiRead(_bases, (base) async {
        final url =
            '$base/p1/subjects/$subjectId/comments?limit=$limit&offset=$offset';
        final client = base == 'https://api.kchan.top'
            ? createProxyAwareDnsClient()
            : HttpClient();
        client.connectionTimeout = const Duration(seconds: 10);
        active.add(client);
        try {
          return await _get(client, url).timeout(const Duration(seconds: 23));
        } finally {
          if (active.remove(client)) client.close(force: true);
        }
      });
    } catch (e) {
      kLog('[吐槽] 全部候选失败 subject=$subjectId: $e');
      throw CommentsException('评论加载失败（${_short(e)}）');
    } finally {
      for (final client in active) {
        client.close(force: true);
      }
      active.clear();
    }
  }

  static String _short(Object? e) {
    final s = (e ?? '').toString();
    if (s.contains('403')) return '反代未放行该接口';
    if (s.contains('401')) return '反代需要鉴权';
    if (s.contains('404')) return '接口不存在';
    if (s.contains('Timeout') || s.contains('timeout')) return '超时';
    return s.length > 40 ? '${s.substring(0, 40)}…' : s;
  }

  static Future<CommentsPage> _get(HttpClient client, String url) async {
    final req = await client.getUrl(Uri.parse(url));
    req.followRedirects = false;
    req.headers.set(HttpHeaders.userAgentHeader, BangumiApi.userAgent);
    req.headers.set(HttpHeaders.acceptHeader, 'application/json');
    final res = await req.close().timeout(const Duration(seconds: 12));
    final body = await utf8.decoder
        .bind(res)
        .join()
        .timeout(const Duration(seconds: 12));
    if (res.statusCode != 200) {
      throw CommentsException('HTTP ${res.statusCode}');
    }
    final data = jsonDecode(body);
    dynamic listRaw;
    var total = 0;
    if (data is Map) {
      listRaw = data['data'] ?? data['list'];
      final t = data['total'];
      if (t is num) total = t.toInt();
    } else if (data is List) {
      listRaw = data;
    }
    final items = <BangumiComment>[];
    if (listRaw is List) {
      for (final e in listRaw) {
        final c = BangumiComment.fromJson(e);
        if (c != null) items.add(c);
      }
    }
    if (listRaw is! List) throw const CommentsException('评论格式异常');
    if (total <= 0) total = listRaw.length;
    return CommentsPage(items: items, total: total, consumed: listRaw.length);
  }
}
