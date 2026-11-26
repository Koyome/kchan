import 'package:flutter/material.dart';

import '../store/local_store.dart';
import '../widgets/common.dart';
import 'detail_page.dart';

class WatchFootprintPage extends StatelessWidget {
  const WatchFootprintPage({super.key});

  @override
  Widget build(BuildContext context) {
    final store = Store.watchFootprint;
    return Scaffold(
      appBar: AppBar(title: const Text('观看足迹')),
      body: ListenableBuilder(
        listenable: store,
        builder: (context, _) {
          final titles = store.titles;
          return ListView.builder(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
            itemCount: titles.isEmpty ? 2 : titles.length + 1,
            itemBuilder: (context, i) {
              if (i == 0) return _summary(context, store);
              if (titles.isEmpty) {
                return const Padding(
                  padding: EdgeInsets.symmetric(vertical: 28),
                  child: Center(child: Text('暂无达到观看标准的剧集')),
                );
              }
              final title = titles[i - 1];
              final subject = title.subject;
              return ListTile(
                contentPadding: const EdgeInsets.symmetric(
                  vertical: 5,
                  horizontal: 8,
                ),
                leading: KCover(
                  url: subject.images.cover,
                  width: 44,
                  height: 62,
                  radius: 6,
                  subjectId: subject.id,
                ),
                title: Text(
                  subject.displayName,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text('已计入 ${title.episodeCount} 集'),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) =>
                        DetailPage(subjectId: subject.id, initial: subject),
                  ),
                ),
              );
            },
          );
        },
      ),
    );
  }

  Widget _summary(BuildContext context, WatchFootprintStore store) {
    final theme = Theme.of(context);
    Widget count(int number, String label) => Expanded(
      child: Column(
        children: [
          Text('$number', style: theme.textTheme.headlineMedium),
          Text(label, style: theme.textTheme.bodyMedium),
        ],
      ),
    );

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            Row(
              children: [
                count(store.titleCount, '看过的番剧'),
                count(store.episodeCount, '观看总集数'),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              '每集实际覆盖 ${WatchFootprintStore.requiredPercent}% 后计入，同一集只计一次。'
              '足迹在本机从新版开始统计。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
