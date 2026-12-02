import 'package:flutter/material.dart';

import '../api/offline_downloads.dart';
import '../api/play_resolver.dart';
import 'solar_icon.dart';

Future<void> showOfflineEpisodePicker(
  BuildContext context,
  List<OfflineRequest> episodes, {
  Map<String, ResolvedStream> prepared = const {},
}) async {
  if (episodes.isEmpty) return;
  final count = await showModalBottomSheet<int>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    showDragHandle: true,
    constraints: BoxConstraints(
      maxHeight: MediaQuery.sizeOf(context).height * .76,
    ),
    builder: (_) => _EpisodePicker(episodes: episodes, prepared: prepared),
  );
  if (!context.mounted || count == null) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text(count == 0 ? '所选剧集已在下载列表中' : '已将 $count 集加入下载队列')),
  );
}

class _EpisodePicker extends StatefulWidget {
  const _EpisodePicker({required this.episodes, required this.prepared});

  final List<OfflineRequest> episodes;
  final Map<String, ResolvedStream> prepared;

  @override
  State<_EpisodePicker> createState() => _EpisodePickerState();
}

class _EpisodePickerState extends State<_EpisodePicker> {
  final _selected = <String>{};
  bool _saving = false;

  Future<void> _save() async {
    setState(() => _saving = true);
    try {
      final count = await OfflineDownloads.instance.enqueue(
        widget.episodes.where((episode) => _selected.contains(episode.id)),
        prepared: widget.prepared,
      );
      if (mounted) Navigator.pop(context, count);
    } catch (_) {
      if (!mounted) return;
      setState(() => _saving = false);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('无法保存下载任务，请检查本机存储空间')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final first = widget.episodes.first;
    return SafeArea(
      top: false,
      child: Column(
        children: [
          ListTile(
            title: const Text('选择要下载的剧集'),
            subtitle: Text('${first.rule.name} · ${first.line}'),
            trailing: TextButton(
              onPressed: _saving
                  ? null
                  : () => setState(() {
                      if (_selected.length == widget.episodes.length) {
                        _selected.clear();
                      } else {
                        _selected.addAll(
                          widget.episodes.map((episode) => episode.id),
                        );
                      }
                    }),
              child: Text(
                _selected.length == widget.episodes.length ? '取消全选' : '全选',
              ),
            ),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: widget.episodes.length,
              itemBuilder: (_, index) {
                final episode = widget.episodes[index];
                final id = episode.id;
                return CheckboxListTile(
                  title: Text(
                    episode.title.isEmpty
                        ? '第 ${episode.sort.toStringAsFixed(0)} 集'
                        : episode.title,
                  ),
                  value: _selected.contains(id),
                  onChanged: _saving
                      ? null
                      : (checked) => setState(() {
                          if (checked == true) {
                            _selected.add(id);
                          } else {
                            _selected.remove(id);
                          }
                        }),
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _selected.isEmpty || _saving ? null : _save,
                icon: const SolarIcon(
                  'download-minimalistic',
                  fallback: Icons.download_rounded,
                ),
                label: Text(_saving ? '正在添加…' : '下载 ${_selected.length} 集'),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
