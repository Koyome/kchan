import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'k_notice_dialog.dart';
import '../store/notice_history.dart';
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
      final body = await utf8.decoder
          .bind(res)
          .join()
          .timeout(const Duration(seconds: 4));
      final j = jsonDecode(body);
      if (j is Map<String, dynamic>) {
        await NoticeHistory.remember(j);
        return j;
      }
      return null;
    } finally {
      client.close(force: true);
    }
  } catch (e) {
    kLog('[远程公告] 拉取失败（静默）: $e');
    return null;
  }
}

Future<void> markRemoteSeen(Map<String, dynamic> data) async {
  final id = data['id']?.toString() ?? '';
  if (id.isNotEmpty) await _writeSeen(id);
}

/// 普通公告在确认后记为已读，版本说明展示后就不再重复提醒。
Future<bool> maybeShowRemoteAnnouncement(
  BuildContext context,
  Map<String, dynamic> data, {
  VoidCallback? onReleaseShown,
}) async {
  final id = (data['id'] ?? '').toString();
  final rawImage = (data['image'] ?? '').toString().trim();
  final imageUrl =
      (rawImage.startsWith('http://') || rawImage.startsWith('https://'))
      ? rawImage
      : '';
  final title = (data['title'] ?? '').toString().trim();
  final body = (data['body'] ?? '').toString().trim();
  if (id.isEmpty || title.isEmpty) return true;

  final seen = await _readSeen();
  if (seen == id) {
    kLog('[远程公告] 已读过（$id），跳过');
    return true;
  }
  // The root page can be covered during the asynchronous read.
  if (!context.mounted || ModalRoute.isCurrentOf(context) == false) return false;
  final state = WidgetsBinding.instance.lifecycleState;
  if (state != null && state != AppLifecycleState.resumed) return false;
  var shown = false;

  kLog(
    '[远程公告] 展示 $id · $title'
    '${imageUrl.isEmpty ? '' : ' · 图片 $imageUrl'}',
  );
  final time = (data['time'] ?? '').toString().trim();
  final stamp = RegExp(r'^\d{4}[-/]\d{1,2}[-/]\d{1,2}').firstMatch(time)?[0];
  final accepted = await showKNotice(
    context,
    onShown: () {
      shown = true;
      if (onReleaseShown != null) {
        onReleaseShown();
        markRemoteSeen(data);
      }
    },
    category: '公告',
    title: title,
    body: AnnouncementContent(imageUrl: imageUrl, body: body),
    footnote: stamp?.replaceAll(RegExp(r'[-/]'), '.'),
    accept: '我知道了',
  );
  if (accepted && onReleaseShown == null) await _writeSeen(id);
  return shown || accepted;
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
            borderRadius: BorderRadius.circular(14),
            child: Image.network(
              imageUrl,
              fit: BoxFit.fitWidth,
              semanticLabel: '公告配图',
              // 图片失败：什么都不显示，正文照常（不弹错、不占位）
              errorBuilder: (_, __, ___) => body.isEmpty
                  ? const Text('公告图片暂时无法加载，请稍后再试。')
                  : const SizedBox.shrink(),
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
          Text(
            body,
            style: Theme.of(context).textTheme.bodyLarge?.copyWith(
              color: cs.onSurface.withValues(alpha: .86),
              height: 1.78,
            ),
          ),
      ],
    );
  }
}
