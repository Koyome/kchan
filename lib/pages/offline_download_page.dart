import 'package:flutter/material.dart';

import '../api/kazumi_rules.dart';
import '../api/offline_downloads.dart';
import '../api/offline_media.dart';
import '../api/video_sources.dart';
import '../models.dart';
import 'player_page.dart';

typedef OfflineLine = ({
  String id,
  KazumiRule rule,
  String label,
  List<SourceEpisode> episodes,
});

class OfflineEpisodePicker extends StatefulWidget {
  const OfflineEpisodePicker({
    super.key,
    required this.subject,
    required this.sources,
    required this.lines,
    required this.loading,
    required this.retry,
  });

  final Subject subject;
  final Listenable sources;
  final List<OfflineLine> Function() lines;
  final bool Function() loading;
  final VoidCallback retry;

  @override
  State<OfflineEpisodePicker> createState() => _OfflineEpisodePickerState();
}

class _OfflineEpisodePickerState extends State<OfflineEpisodePicker> {
  final _selected = <String>{};
  String? _lineId;
  bool _saving = false;

  Future<void> _enqueue(OfflineLine line, List<SourceEpisode> episodes) async {
    setState(() => _saving = true);
    try {
      final added = await OfflineDownloads.instance.enqueue([
        for (final episode in episodes)
          OfflineRequest(
            subject: widget.subject,
            rule: line.rule,
            line: line.label,
            page: episode.pageUrl,
            title: episode.title,
            sort: episode.sort.toDouble(),
          ),
      ]);
      if (mounted) Navigator.pop(context, added);
    } catch (_) {
      if (!mounted) return;
      setState(() => _saving = false);
      _message(context, '无法保存下载任务，请检查本机存储空间');
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.sources,
      builder: (context, _) {
        final lines = widget.lines();
        final line = lines.where((line) => line.id == _lineId).firstOrNull;
        final episodes = line?.episodes ?? const <SourceEpisode>[];
        final selected = episodes
            .where((episode) => _selected.contains(episode.pageUrl))
            .toList();
        return SafeArea(
          top: false,
          child: Column(
            children: [
              Text('选择下载线路和剧集', style: Theme.of(context).textTheme.titleLarge),
              if (lines.isEmpty)
                Expanded(
                  child: Center(
                    child: widget.loading()
                        ? const CircularProgressIndicator(
                            semanticsLabel: '正在查找可用线路',
                          )
                        : TextButton(
                            onPressed: widget.retry,
                            child: const Text('暂无可用线路，重新加载'),
                          ),
                  ),
                )
              else ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                  child: DropdownButton<String>(
                    isExpanded: true,
                    value: line?.id,
                    hint: const Text('选择视频线路'),
                    items: [
                      for (final choice in lines)
                        DropdownMenuItem(
                          value: choice.id,
                          child: Text(
                            '${choice.rule.name} · ${choice.label}',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: _saving
                        ? null
                        : (id) => setState(() {
                            _lineId = id;
                            _selected.clear();
                          }),
                  ),
                ),
                if (line == null)
                  const Spacer()
                else ...[
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton(
                      onPressed: _saving
                          ? null
                          : () => setState(() {
                              _selected.clear();
                              if (selected.length != episodes.length) {
                                _selected.addAll(
                                  episodes.map((episode) => episode.pageUrl),
                                );
                              }
                            }),
                      child: Text(
                        selected.length == episodes.length ? '取消全选' : '全选',
                      ),
                    ),
                  ),
                  Expanded(
                    child: ListView.builder(
                      itemCount: episodes.length,
                      itemBuilder: (_, index) {
                        final episode = episodes[index];
                        return CheckboxListTile(
                          dense: true,
                          value: _selected.contains(episode.pageUrl),
                          title: Text(
                            episode.title.isEmpty
                                ? '第 ${episode.sort} 集'
                                : episode.title,
                          ),
                          onChanged: _saving
                              ? null
                              : (value) => setState(() {
                                  if (value == true) {
                                    _selected.add(episode.pageUrl);
                                  } else {
                                    _selected.remove(episode.pageUrl);
                                  }
                                }),
                        );
                      },
                    ),
                  ),
                ],
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                  child: SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: line == null || selected.isEmpty || _saving
                          ? null
                          : () => _enqueue(line, selected),
                      icon: const Icon(Icons.download_rounded),
                      label: Text(
                        _saving ? '正在添加…' : '下载 ${selected.length} 集',
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

class OfflineDownloadPage extends StatelessWidget {
  const OfflineDownloadPage({super.key});

  Future<void> _play(BuildContext context, OfflineItem item) async {
    try {
      final playback = await OfflineDownloads.instance.open(item);
      try {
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
                  return const Center(child: Text('暂无下载，从番剧详情添加剧集'));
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
              IconButton(
                onPressed: play,
                tooltip: '播放',
                icon: const Icon(Icons.play_arrow_rounded),
              )
            else if (canPause)
              IconButton(
                onPressed: () => OfflineDownloads.instance.pause(item),
                tooltip: '暂停',
                icon: const Icon(Icons.pause_rounded),
              )
            else if (canRetry)
              IconButton(
                onPressed: () => OfflineDownloads.instance.retry(item),
                tooltip: '重新下载',
                icon: const Icon(Icons.refresh_rounded),
              ),
            IconButton(
              onPressed: delete,
              tooltip: '删除',
              icon: const Icon(Icons.delete_outline),
            ),
          ],
        ),
      ),
    );
  }
}
