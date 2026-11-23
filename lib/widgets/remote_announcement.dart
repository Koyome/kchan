import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'loading.dart';
import 'package:path_provider/path_provider.dart';

import '../api/bangumi_api.dart' show BangumiApi;
import '../api/diag_log.dart' show kLog;

/// 【v2.1.12】远程公告：从 R2 拉取，推送即生效
///
/// 数据源：`https://dl.kchan.top/announcement.json`
///   { "id": "...", "title": "...", "body": "...", "time": "...", "version": 2,
///     "image": "https://dl.kchan.top/ann-1729.jpg" }   // image 可选
///
/// 【v2.1.18】支持图文公告：
///   · 有 `image` 就显示图片，**纯文字公告完全不受影响**；
///   · 图片加载失败/地址非法 → 静默隐藏图片，正文照常显示；
///   · 图片高度受限并可滚动，避免小屏被撑爆。
///
/// 规则：
///   · 3 秒超时，失败**静默**（不弹错、不影响任何功能）
///   · 用 `id` 去重：同一条公告只弹一次
///   · 弹窗用根导航器 + 只弹自己的路由，避免被别处 pop 带走
const String kRemoteAnnouncementUrl = String.fromEnvironment(
  'KCHAN_ANN_URL',
  defaultValue: 'https://dl.kchan.top/announcement.json',
);

/// 已读 id 的本地记录（放应用支持目录，重启仍在）
Future<String> _seenFile() async {
  final dir = await getApplicationSupportDirectory();
  return '${dir.path}/ann_seen.txt';
}

Future<String> _readSeen() async {
  try {
    final f = File(await _seenFile());
    if (!await f.exists()) return '';
    return (await f.readAsString()).trim();
  } catch (_) {
    return '';
  }
}

Future<void> _writeSeen(String id) async {
  try {
    final f = File(await _seenFile());
    await f.writeAsString(id);
  } catch (_) {}
}

/// 【v2.2.0】拉取 announcement.json。
///
/// 远程公告与开屏公告（`splash` 字段）共用这一份 JSON —— 桌面端「一键推送」
/// 只推一个文件，客户端也只需要拉一次。
///
/// 3 秒连接超时 + 4 秒读超时；任何失败都返回 null（静默，不打扰用户）。
Future<Map<String, dynamic>?> fetchAnnouncementJson() async {
  try {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    try {
      final req = await client.getUrl(Uri.parse(kRemoteAnnouncementUrl));
      req.headers.set(HttpHeaders.userAgentHeader, BangumiApi.userAgent);
      req.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      final res = await req.close().timeout(const Duration(seconds: 4));
      if (res.statusCode != 200) {
        kLog('[远程公告] HTTP ${res.statusCode}，跳过');
        return null;
      }
      final body = await utf8.decoder.bind(res).join();
      final j = jsonDecode(body);
      if (j is Map<String, dynamic>) return j;
      return null;
    } finally {
      client.close(force: true);
    }
  } catch (e) {
    kLog('[远程公告] 拉取失败（静默）: $e');
    return null;
  }
}

/// 拉取并展示远程公告（没有新公告就什么都不做）
Future<void> maybeShowRemoteAnnouncement(BuildContext context) async {
  final data = await fetchAnnouncementJson();
  if (data == null) return;

  final id = (data['id'] ?? '').toString();
  final rawImage = (data['image'] ?? '').toString().trim();
  final imageUrl = (rawImage.startsWith('http://') || rawImage.startsWith('https://'))
      ? rawImage
      : '';
  final title = (data['title'] ?? '').toString().trim();
  final body = (data['body'] ?? '').toString().trim();
  if (id.isEmpty || title.isEmpty) return;

  final seen = await _readSeen();
  if (seen == id) {
    kLog('[远程公告] 已读过（$id），跳过');
    return;
  }
  if (!context.mounted) return;

  kLog('[远程公告] 展示 $id · $title'
      '${imageUrl.isEmpty ? '' : ' · 图片 $imageUrl'}');
  await showDialog<void>(
    context: context,
    useRootNavigator: true,
    barrierDismissible: true,
    builder: (ctx) {
      final cs = Theme.of(ctx).colorScheme;
      return AlertDialog(
        title: Text(title,
            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
        content: SizedBox(
          width: double.maxFinite,
          child: ConstrainedBox(
            constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(ctx).height * 0.62),
            child: SingleChildScrollView(
              child: AnnouncementContent(imageUrl: imageUrl, body: body),
            ),
          ),
        ),
        actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        actions: [
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: () async {
                await _writeSeen(id);
                if (!ctx.mounted) return;
                final route = ModalRoute.of(ctx);
                if (route != null && route.isCurrent) {
                  Navigator.of(ctx).pop();
                }
              },
              child: Text('我知道了',
                  style: TextStyle(fontSize: 13, color: cs.onPrimary)),
            ),
          ),
        ],
      );
    },
  );
}


/// 公告正文（图片可选 + 文字可选）。
///
/// 抽成独立组件是为了能在单测里覆盖：
///   · 纯文字公告（老版本推送的 JSON 没有 image 字段）
///   · 图片加载失败（errorBuilder 静默降级，正文照常显示）
class AnnouncementContent extends StatelessWidget {
  final String imageUrl;
  final String body;

  const AnnouncementContent({
    super.key,
    required this.imageUrl,
    required this.body,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (imageUrl.isNotEmpty) ...[
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Image.network(
              imageUrl,
              fit: BoxFit.cover,
              // 图片失败：什么都不显示，正文照常（不弹错、不占位）
              errorBuilder: (_, __, ___) => const SizedBox.shrink(),
              loadingBuilder: (c, child, progress) {
                if (progress == null) return child;
                return Container(
                  height: 130,
                  alignment: Alignment.center,
                  color: cs.surfaceContainerHighest,
                  child: const SizedBox(
                    width: 20,
                    height: 20,
                    child: KLoadingMark(strokeWidth: 2),
                  ),
                );
              },
            ),
          ),
          if (body.isNotEmpty) const SizedBox(height: 12),
        ],
        if (body.isNotEmpty)
          Text(body,
              style: Theme.of(context)
                  .textTheme
                  .bodyMedium
                  ?.copyWith(fontSize: 13, height: 1.7)),
      ],
    );
  }
}
