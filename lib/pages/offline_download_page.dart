import 'package:flutter/material.dart';

import '../api/offline_downloads.dart';
import '../api/offline_media.dart';
import '../widgets/solar_icon.dart';
import '../widgets/ios_glass_icon_button.dart';
import 'player_page.dart';

class OfflineDownloadPage extends StatelessWidget {
  const OfflineDownloadPage({super.key});

  Future<void> _play(BuildContext context, OfflineItem item) async {
    try {
      final playback = await OfflineDownloads.instance.open(item);
      try {
        final danmaku = await OfflineDownloads.instance.danmakuFor(item);
        if (!context.mounted) return;
        final request = item.request;
        await Navigator.of(context).push<void>(
          MaterialPageRoute(
            builder: (_) => PlayerPage(
              subject: request.subject,
              episodeTitle: request.title,
              episodeSort: request.sort,
              playUrl: playback.url,
              offline: true,
              offlineDanmaku: danmaku,
            ),
          ),
        );
      } finally {
        await playback.close();
      }
    } catch (error) {
      if (context.mounted) {
        _message(
          context,
          error is OfflineMediaException ? error.message : '无法打开本地视频',
        );
      }
    }
  }

  Future<void> _delete(BuildContext context, OfflineItem item) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除这集下载？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await OfflineDownloads.instance.delete(item);
    } catch (_) {
      if (context.mounted) _message(context, '删除失败，请重试');
    }
  }

  @override
  Widget build(BuildContext context) {
    final downloads = OfflineDownloads.instance;
    return Scaffold(
      appBar: AppBar(title: const Text('离线下载')),
      body: SafeArea(
        top: false,
        child: FutureBuilder<void>(
          future: downloads.load(),
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              return const Center(child: Text('无法读取本地下载记录'));
            }
            if (snapshot.connectionState != ConnectionState.done) {
              return const Center(child: CircularProgressIndicator());
            }
            return AnimatedBuilder(
              animation: downloads,
              builder: (context, _) {
                final items = downloads.items;
                if (items.isEmpty) {
                  return const Center(child: Text('暂无下载，从播放选集页添加剧集'));
                }
                return ListView.builder(
                  padding: const EdgeInsets.all(12),
                  itemCount: items.length,
                  itemBuilder: (context, index) => _OfflineRow(
                    item: items[index],
                    play: () => _play(context, items[index]),
                    delete: () => _delete(context, items[index]),
                  ),
                );
              },
            );
          },
        ),
      ),
    );
  }
}

void _message(BuildContext context, String message) {
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
}

class _OfflineRow extends StatelessWidget {
  const _OfflineRow({
    required this.item,
    required this.play,
    required this.delete,
  });

  final OfflineItem item;
  final VoidCallback play;
  final VoidCallback delete;

  @override
  Widget build(BuildContext context) {
    final request = item.request;
    final progress = item.progress;
    final fraction = item.fraction;
    final status = switch (item.state) {
      OfflineState.queued => '等待下载',
      OfflineState.resolving => '正在解析所选线路',
      OfflineState.downloading => '正在下载',
      OfflineState.paused => '已暂停',
      OfflineState.ready => '已下载',
      OfflineState.failed => item.error ?? '下载失败',
    };
    final ready = item.state == OfflineState.ready;
    final canPause = item.active || item.state == OfflineState.queued;
    final canRetry =
        item.state == OfflineState.paused || item.state == OfflineState.failed;
    final detail = [
      status,
      if (item.state == OfflineState.downloading && fraction != null)
        '${(fraction * 100).floor()}%',
      if (item.state == OfflineState.downloading && progress.total != null)
        '${progress.completed}/${progress.total} 项',
      if (item.bytes > 0)
        '${(item.bytes / (1024 * 1024)).toStringAsFixed(1)} MB',
      if (ready)
        item.danmakuSaved
            ? '弹幕已下载'
            : item.downloadingDanmaku
            ? '正在下载弹幕'
            : item.danmakuUnavailable
            ? '暂无可用弹幕'
            : '弹幕待下载',
    ].join(' · ');
    final title = request.title.isEmpty
        ? '第 ${request.sort.toStringAsFixed(0)} 集'
        : request.title;
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 4, 10),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    request.subject.displayName,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  Text('$title · ${request.rule.name} · ${request.line}'),
                  const SizedBox(height: 4),
                  Text(detail, style: Theme.of(context).textTheme.bodySmall),
                  if (item.active) ...[
                    const SizedBox(height: 6),
                    LinearProgressIndicator(value: fraction),
                  ],
                ],
              ),
            ),
            if (ready)
              IosGlassIconButton(
                onPressed: play,
                tooltip: '播放',
                symbol: 'play.fill',
                icon: const SolarIcon('play-circle', fallback: Icons.play_arrow_rounded),
              )
            else if (canPause)
              IconButton(
                onPressed: () => OfflineDownloads.instance.pause(item),
                tooltip: '暂停',
                icon: const SolarIcon('pause-circle', fallback: Icons.pause_rounded),
              )
            else if (canRetry)
              IosGlassIconButton(
                onPressed: () => OfflineDownloads.instance.retry(item),
                tooltip: '重新下载',
                symbol: 'arrow.clockwise',
                icon: const SolarIcon('refresh', fallback: Icons.refresh_rounded),
              ),
            if (ready && !item.danmakuSaved && !item.downloadingDanmaku)
              IosGlassIconButton(
                onPressed: () =>
                    OfflineDownloads.instance.downloadDanmaku(item),
                tooltip: '补下弹幕',
                symbol: 'text.bubble',
                icon: const SolarIcon('chat-round', fallback: Icons.chat_bubble_outline_rounded),
              ),
            IconButton(
              onPressed: delete,
              tooltip: '删除',
              icon: const SolarIcon('trash-bin', fallback: Icons.delete_outline),
            ),
          ],
        ),
      ),
    );
  }
}
