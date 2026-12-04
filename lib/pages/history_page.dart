/// 观看历史
///
/// 【v2.2.1】「我的下载」整块已撤除（用户决定下载功能暂不上线）：
/// 页面恢复成单列表，不再有 Tab、下载徽标与离线播放入口。
library;

import 'package:flutter/material.dart';

import '../api/video_sources.dart';
import '../store/local_store.dart';
import '../theme.dart';
import '../widgets/common.dart';
import 'detail_page.dart';
import 'player_page.dart';

class HistoryPage extends StatefulWidget {
  const HistoryPage({super.key, this.embedded = false});

  /// 嵌入「我的」页时不再自带 AppBar
  final bool embedded;

  @override
  State<HistoryPage> createState() => _HistoryPageState();
}

class _HistoryPageState extends State<HistoryPage> {
  static String _ago(int ts) {
    if (ts == 0) return '';
    final d = DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ts));
    if (d.inMinutes < 1) return '刚刚';
    if (d.inMinutes < 60) return '${d.inMinutes} 分钟前';
    if (d.inHours < 24) return '${d.inHours} 小时前';
    if (d.inDays < 30) return '${d.inDays} 天前';
    return '${(d.inDays / 30).floor()} 个月前';
  }

  static Future<void> _openEntry(BuildContext context, HistoryEntry e) async {
    final source = SourceRegistry.byName(e.sourceName);
    final hasEpisodePage = source != null && e.pageUrl.isNotEmpty;
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => hasEpisodePage || e.playUrl.isNotEmpty
          ? PlayerPage(
              subject: e.subject,
              rule: source?.rule,
              pageUrl: hasEpisodePage ? e.pageUrl : null,
              episodeTitle: e.epName.isNotEmpty
                  ? e.epName
                  : '第 ${e.epSort.toStringAsFixed(0)} 集',
              episodeSort: e.epSort,
              episodeId: e.epId,
              playUrl: e.playUrl.isEmpty ? null : e.playUrl,
              startPositionMs: e.positionMs,
              startDurationMs: e.durationMs,
              browseSources: () {
                Navigator.of(context).pushReplacement(MaterialPageRoute<void>(
                  builder: (_) => DetailPage(
                    subjectId: e.subject.id,
                    initial: e.subject,
                    resumeEntry: e,
                  ),
                ));
              },
            )
          : DetailPage(subjectId: e.subject.id, initial: e.subject),
    ));
  }

  static String _positionLabel(int milliseconds) {
    final position = Duration(milliseconds: milliseconds);
    final seconds = (position.inSeconds % 60).toString().padLeft(2, '0');
    return '${position.inMinutes}分$seconds秒';
  }

  List<Widget> _actions() => [
        AnimatedBuilder(
          animation: Store.history,
          builder: (context, _) => Store.history.items.isEmpty
              ? const SizedBox.shrink()
              : IconButton(
                  tooltip: '清空历史',
                  icon: const Icon(Icons.delete_sweep_outlined, size: 20),
                  onPressed: () async {
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (ctx) => AlertDialog(
                        title: const Text('清空观看历史？'),
                        content: const Text('仅清除历史记录，不影响收藏与观看进度。登录后会同步到其它设备。'),
                        actions: [
                          TextButton(
                              onPressed: () => Navigator.pop(ctx, false),
                              child: const Text('取消')),
                          FilledButton(
                              onPressed: () => Navigator.pop(ctx, true),
                              child: const Text('清空')),
                        ],
                      ),
                    );
                    if (ok == true) Store.history.clear();
                  },
                ),
        ),
      ];

  @override
  Widget build(BuildContext context) {
    const body = _HistoryList();

    if (!widget.embedded) {
      return Scaffold(
        appBar: AppBar(
          titleSpacing: 16,
          title: const Text('观看历史'),
          actions: _actions(),
        ),
        body: body,
      );
    }
    return Column(
      children: [
        SizedBox(
          height: 32,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: _actions(),
          ),
        ),
        Expanded(child: body),
      ],
    );
  }

  /// 【v2.2.0】展开这一部番看过的所有集（点哪集就从哪集续播）
  static void _showEpisodes(BuildContext context, HistoryGroup g) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 16, 12, 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(g.subject.displayName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  fontSize: 15, fontWeight: FontWeight.w700)),
                          const SizedBox(height: 2),
                          Text(
                              '共看过 ${g.episodeCount} 集 · '
                              '${_ago(g.lastWatchedAt)}',
                              style: TextStyle(
                                  fontSize: 11.5, color: cs.onSurfaceVariant)),
                        ],
                      ),
                    ),
                    TextButton(
                      onPressed: () {
                        Store.history.removeSubject(g.subject.id);
                        Navigator.of(ctx).pop();
                      },
                      child: const Text('删除记录',
                          style: TextStyle(fontSize: 12, color: Colors.redAccent)),
                    ),
                  ],
                ),
              ),
              Divider(height: 1, color: cs.outlineVariant),
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: g.episodes.length,
                  itemBuilder: (_, i) {
                    // 最近的排前面
                    final e = g.episodes[g.episodes.length - 1 - i];
                    return ListTile(
                      dense: true,
                      leading: Icon(Icons.play_circle_outline,
                          size: 20, color: K.accent),
                      title: Text(
                        '第 ${e.epSort.toStringAsFixed(0)} 集'
                        '${e.epName.isNotEmpty && e.epName != g.subject.displayName ? " · ${e.epName}" : ""}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 13),
                      ),
                      subtitle: Text(
                        '${e.sourceName} · ${_ago(e.watchedAt)}'
                        '${e.positionMs > 0 ? " · 已看 ${_positionLabel(e.positionMs)}" : ""}',
                        style: const TextStyle(fontSize: 11),
                      ),
                      onTap: () async {
                        Navigator.of(ctx).pop();
                        await _openEntry(context, e);
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 观看历史列表（原 HistoryPage.body 的内容原样搬过来）
class _HistoryList extends StatelessWidget {
  const _HistoryList();

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Store.history,
      builder: (context, _) {
        final groups = Store.history.groups();
        if (groups.isEmpty) {
          return const EmptyHint(
              icon: Icons.history,
              title: '还没有观看记录',
              sub: '开始追番后这里会按番剧汇总显示');
        }
        return ListView.separated(
          padding: const EdgeInsets.symmetric(vertical: 6),
          itemCount: groups.length,
          separatorBuilder: (_, __) => const Divider(indent: 16, endIndent: 16),
          itemBuilder: (context, i) {
            final g = groups[i];
            final latest = g.latest;
            final isMulti = g.episodeCount > 1;
            return InkWell(
              onTap: () => _HistoryPageState._openEntry(context, latest),
              onLongPress: () =>
                  _HistoryPageState._showEpisodes(context, g),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 6, 10),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    KCover(
                        url: g.subject.images.cover,
                        width: useWindowsPresentation ? 74 : 52,
                        height: useWindowsPresentation ? 104 : 72,
                        radius: 7,
                        subjectId: g.subject.id),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(g.subject.displayName,
                              maxLines: useWindowsPresentation ? 2 : 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: useWindowsPresentation ? 18 : 14,
                                fontWeight: useWindowsPresentation ? FontWeight.w600 : null,
                              )),
                          const SizedBox(height: 3),
                          Text(
                            '看到第 ${g.furthestSort.toStringAsFixed(0)} 集'
                            '${isMulti ? " · 共看过 ${g.episodeCount} 集" : ""}'
                            '${latest.epName.isNotEmpty && latest.epName != g.subject.displayName ? " · ${latest.epName}" : ""}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context)
                                .textTheme
                                .bodySmall
                                ?.copyWith(fontSize: useWindowsPresentation ? 14 : 12),
                          ),
                          const SizedBox(height: 6),
                          Row(
                            children: [
                              if (latest.sourceName.isNotEmpty)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 5, vertical: 1.5),
                                  decoration: BoxDecoration(
                                    border: Border.all(
                                        color: Theme.of(context)
                                            .colorScheme
                                            .outlineVariant,
                                        width: .8),
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  child: Text(
                                      latest.sourceName.toUpperCase(),
                                      style: const TextStyle(
                                          fontFamily: K.monoFamily,
                                          fontFamilyFallback: K.monoFallback,
                                          fontSize: 9,
                                          letterSpacing: .5,
                                          height: 1.3)),
                                ),
                              const SizedBox(width: 8),
                              if (latest.positionMs > 0) ...[
                                const SizedBox(width: 8),
                                Text('续播 ${_HistoryPageState._positionLabel(latest.positionMs)}',
                                    style: Theme.of(context)
                                        .textTheme
                                        .labelSmall
                                        ?.copyWith(fontSize: 10)),
                              ],
                              const Spacer(),
                              Text(_HistoryPageState._ago(g.lastWatchedAt),
                                  style: Theme.of(context)
                                      .textTheme
                                      .labelSmall
                                      ?.copyWith(fontSize: 10)),
                            ],
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '本剧的集',
                      icon: const Icon(Icons.more_vert, size: 20),
                      onPressed: () =>
                          _HistoryPageState._showEpisodes(context, g),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }
}
