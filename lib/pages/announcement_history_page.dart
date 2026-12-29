import 'package:flutter/material.dart';

import '../store/notice_history.dart';
import '../widgets/k_notice_dialog.dart';
import '../widgets/remote_announcement.dart';

class AnnouncementHistoryPage extends StatefulWidget {
  const AnnouncementHistoryPage({super.key});
  @override
  State<AnnouncementHistoryPage> createState() =>
      _AnnouncementHistoryPageState();
}

class _AnnouncementHistoryPageState extends State<AnnouncementHistoryPage> {
  List<NoticeEntry>? _items;
  bool _loading = false;
  bool _offline = false;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    if (_loading) return;
    setState(() => _loading = true);
    if (_items == null) {
      final local = await NoticeHistory.load();
      if (!mounted) return;
      setState(() => _items = local);
    }
    final data = await fetchAnnouncementJson();
    final current = await NoticeHistory.load();
    if (!mounted) return;
    setState(() {
      _offline = data == null;
      _items = current;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    return Scaffold(
      appBar: AppBar(
        title: const Text('更新公告'),
        actions: [
          IconButton(
            onPressed: _loading ? null : _reload,
            tooltip: '刷新公告',
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 680),
            child: Column(
              children: [
                if (_loading) const LinearProgressIndicator(minHeight: 2),
                if (_offline)
                  const Padding(
                    padding: EdgeInsets.all(12),
                    child: Text('暂时无法刷新，已显示本机保存的记录。'),
                  ),
                if (items != null && items.isEmpty && !_loading)
                  const Text('暂无历史公告'),
                if (items != null)
                  Expanded(
                    child: RefreshIndicator(
                      onRefresh: _reload,
                      child: ListView.separated(
                        physics: const AlwaysScrollableScrollPhysics(),
                        itemCount: items.length,
                        separatorBuilder: (_, _) =>
                            const Divider(indent: 18, endIndent: 18, height: 1),
                        itemBuilder: (context, index) {
                          final item = items[index];
                          final kind = item.release ? '版本说明' : '公告';
                          return ListTile(
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 20,
                              vertical: 5,
                            ),
                            title: Text(item.title),
                            subtitle: Text('$kind · 发布于 ${item.dateText}'),
                            trailing: const Icon(Icons.chevron_right_rounded),
                            onTap: () => showKNotice(
                              context,
                              category: kind,
                              title: item.title,
                              body: AnnouncementContent(
                                imageUrl: item.image,
                                body: item.body,
                              ),
                              footnote: '发布日期 ${item.dateText}',
                              accept: '关闭',
                            ),
                          );
                        },
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
