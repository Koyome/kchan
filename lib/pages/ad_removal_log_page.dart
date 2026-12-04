import 'package:flutter/material.dart';

import '../store/local_store.dart';

class AdRemovalLogPage extends StatelessWidget {
  const AdRemovalLogPage({super.key});

  static String _clock(int ms) {
    final duration = Duration(milliseconds: ms);
    final seconds = (duration.inSeconds % 60).toString().padLeft(2, '0');
    return '${duration.inMinutes}:$seconds';
  }

  static String _when(BuildContext context, DateTime time) {
    final localizations = MaterialLocalizations.of(context);
    return '${localizations.formatShortDate(time)} '
        '${localizations.formatTimeOfDay(TimeOfDay.fromDateTime(time))}';
  }

  @override
  Widget build(BuildContext context) {
    final store = Store.adRemovals;
    return Scaffold(
      appBar: AppBar(title: const Text('广告过滤日志')),
      body: ListenableBuilder(
        listenable: store,
        builder: (context, _) {
          final events = store.events;
          if (events.isEmpty) {
            return const Center(child: Text('还没有广告剔除记录'));
          }
          return ListView.builder(
            padding: const EdgeInsets.symmetric(vertical: 8),
            itemCount: events.length,
            itemBuilder: (context, index) {
              final event = events[index];
              final removal = event.removal;
              return ListTile(
                leading: const Icon(Icons.shield_outlined),
                title: Text(event.label),
                subtitle: Text(
                  [
                    '${event.offline ? '离线下载' : '在线播放'} · ${_when(context, event.at)}',
                    if (removal.host.isNotEmpty) removal.host,
                    for (final block in removal.blocks)
                      '${_clock(block.startMs)}–${_clock(block.endMs)} · 剔除 ${block.segments} 个广告分片',
                    if (removal.rejectedMedia > 0) '解析时拦截了独立广告视频',
                    if (removal.interstitials > 0)
                      '拦截 ${removal.interstitials} 个独立广告',
                  ].join('\n'),
                ),
              );
            },
          );
        },
      ),
    );
  }
}
