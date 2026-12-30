import 'dart:async';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import '../api/bangumi_api.dart';
import '../api/bangumi_comments.dart';
import '../api/episode_discussion.dart';
import '../models.dart';
import 'bangumi_avatar.dart';
import 'bangumi_comment_content.dart';

class EpisodeComments extends StatefulWidget {
  const EpisodeComments({
    super.key,
    required this.subjectId,
    required this.knownId,
    required this.current,
    required this.eligible,
    required this.hasSourceList,
    this.episodes,
    this.discussions,
    this.inPanel = false,
  });
  final int subjectId, knownId;
  final double current;
  final List<int> eligible;
  final bool hasSourceList, inPanel;
  final Future<List<Episode>>? episodes;
  final EpisodeDiscussions? discussions;

  @override
  State<EpisodeComments> createState() => _EpisodeCommentsState();
}

class _EpisodeCommentsState extends State<EpisodeComments> {
  List<Episode> _episodes = const [];
  int _playing = 0, _selected = 0, _request = 0, _catalog = 0;
  bool _loading = true, _newest = true;
  String? _error;
  List<EpisodeThread> _threads = [];
  int _count = 0;
  Timer? _catalogFallback;

  @override
  void dispose() {
    _catalogFallback?.cancel();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _loadEpisodes();
  }

  @override
  void didUpdateWidget(covariant EpisodeComments old) {
    super.didUpdateWidget(old);
    if (old.subjectId != widget.subjectId ||
        old.current != widget.current ||
        old.knownId != widget.knownId ||
        old.hasSourceList != widget.hasSourceList ||
        !listEquals(old.eligible, widget.eligible) ||
        (old.episodes != widget.episodes && _playing == 0)) {
      _loadEpisodes();
    }
  }

  Future<void> _loadEpisodes({bool retry = false}) async {
    final version = ++_catalog;
    _request++;
    setState(() {
      _episodes = const [];
      _threads = [];
      _count = 0;
      _selected = _playing = 0;
      _loading = true;
      _error = null;
    });
    // A slow directory must not permanently remove the episode picker.
    // Use a known episode while waiting, and still accept the late directory.
    _catalogFallback?.cancel();
    _catalogFallback = Timer(
      Duration(seconds: widget.knownId > 0 ? 1 : 10),
      () {
        if (mounted && version == _catalog) _applyCatalog(const []);
      },
    );
    var eps = <Episode>[];
    try {
      if (!retry && widget.episodes != null) {
        eps = await widget.episodes!;
      }
      if (!mounted || version != _catalog) return;
      if (eps.isEmpty && widget.subjectId > 0) {
        eps = await BangumiApiHolder.api.episodes(widget.subjectId);
      }
    } catch (_) {
      // Keep a known episode usable even if the directory is unavailable.
    }
    if (!mounted || version != _catalog) return;
    _catalogFallback?.cancel();
    _applyCatalog(eps);
  }

  void _applyCatalog(List<Episode> eps) {
    final byId = {
      for (final e in eps)
        if (e.id > 0 && e.type == 0 && e.sort.isFinite) e.id: e,
    };
    final list = byId.values.toList()..sort((a, b) => a.sort.compareTo(b.sort));
    final id = discussionEpisodeId(
      episodes: list,
      knownId: widget.knownId,
      current: widget.current,
      eligible: widget.eligible,
      hasSourceList: widget.hasSourceList,
    );
    if (id > 0 && !byId.containsKey(id)) {
      list.add(Episode(id: id, sort: widget.current));
    }
    setState(() {
      _episodes = list;
      _playing = id;
      if (id == 0) {
        _request++;
        _selected = 0;
        _threads = [];
        _count = 0;
        _loading = false;
        _error = list.isEmpty ? '未找到 Bangumi 分集信息。' : '无法匹配当前播放集，请手动选择分集。';
      }
    });
    if (id > 0 && id != _selected) unawaited(_select(id));
  }

  void _sort() {
    _threads.sort((a, b) {
      final date = a.createdAt.compareTo(b.createdAt);
      final byTime = date != 0 ? date : a.id.compareTo(b.id);
      return _newest ? -byTime : byTime;
    });
  }

  Future<void> _select(int id, {bool force = false}) async {
    final request = ++_request;
    setState(() {
      _selected = id;
      _threads = [];
      _count = 0;
      _loading = true;
      _error = null;
    });
    try {
      final result = await (widget.discussions ?? EpisodeDiscussions.instance)
          .load(id, force: force);
      if (!mounted || request != _request) return;
      setState(() {
        _threads = List.of(result);
        _sort();
        _count = result.fold<int>(0, (n, item) => n + item.count);
        _loading = false;
      });
    } catch (_) {
      if (!mounted || request != _request) return;
      setState(() {
        _loading = false;
        _error = '分集评论加载失败，请检查网络后重试。';
      });
    }
  }

  String _label(Episode ep) {
    final title = ep.displayName;
    return '第 ${ep.sortLabel} 集${ep.id == _playing ? " · 播放中" : ""}${title.isEmpty ? "" : " · $title"}';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.inPanel)
          Padding(
            padding: const EdgeInsets.fromLTRB(17, 3, 6, 0),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '分集评论',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '关闭评论',
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
          ),
        if (_episodes.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: .65),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<int>(
                    key: const ValueKey('discussion-episode'),
                    menuMaxHeight: 280,
                    isExpanded: true,
                    isDense: true,
                    padding: const EdgeInsets.symmetric(vertical: 9),
                    borderRadius: BorderRadius.circular(14),
                    value: _selected == 0 ? null : _selected,
                    hint: const Text('选择评论分集'),
                    items: [
                      for (final episode in _episodes)
                        DropdownMenuItem(
                          value: episode.id,
                          child: Text(
                            _label(episode),
                            overflow: TextOverflow.ellipsis,
                            maxLines: 1,
                            style: theme.textTheme.bodyMedium,
                          ),
                        ),
                    ],
                    onChanged: (n) {
                      if (n != null && n != _selected) unawaited(_select(n));
                    },
                  ),
                ),
              ),
            ),
          ),
        if (_selected != 0)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 4, 0),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _loading || _error != null ? '评论' : '共 $_count 条',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
                for (final flag in [true, false])
                  TextButton(
                    onPressed: () => setState(() {
                      _newest = flag;
                      _sort();
                    }),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(42, 38),
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      foregroundColor: _newest == flag
                          ? cs.primary
                          : cs.onSurfaceVariant,
                    ),
                    child: Text(
                      flag ? '最新' : '最早',
                      style: TextStyle(
                        fontWeight: _newest == flag
                            ? FontWeight.bold
                            : FontWeight.normal,
                      ),
                    ),
                  ),
                IconButton(
                  tooltip: '刷新分集评论',
                  visualDensity: VisualDensity.compact,
                  onPressed: _loading
                      ? null
                      : () => _select(_selected, force: true),
                  icon: const Icon(Icons.refresh, size: 18),
                ),
              ],
            ),
          ),
        Expanded(
          child: _loading
              ? const Center(
                  child: SizedBox.square(
                    dimension: 22,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              : _error != null || _threads.isEmpty
              ? Center(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _error ?? '这一集还没有评论',
                          style: theme.textTheme.bodySmall,
                          textAlign: TextAlign.center,
                        ),
                        if (_error != null)
                          TextButton(
                            onPressed: () => _selected == 0
                                ? _loadEpisodes(retry: true)
                                : _select(_selected, force: true),
                            child: const Text('重试'),
                          ),
                      ],
                    ),
                  ),
                )
              : ListView.separated(
                  key: ValueKey((_selected, _newest)),
                  primary: false,
                  padding: const EdgeInsets.fromLTRB(14, 5, 14, 22),
                  itemCount: _threads.length,
                  separatorBuilder: (_, _) => Divider(
                    height: 24,
                    color: cs.outlineVariant.withValues(alpha: .55),
                  ),
                  itemBuilder: (context, i) {
                    final thread = _threads[i];
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (thread.post != null)
                          _post(thread.post!)
                        else
                          Text('原评论已删除', style: theme.textTheme.bodySmall),
                        if (thread.replies.isNotEmpty)
                          Container(
                            margin: const EdgeInsets.only(top: 9, left: 18),
                            padding: const EdgeInsets.fromLTRB(10, 1, 10, 10),
                            decoration: BoxDecoration(
                              color: cs.surfaceContainerLow,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Column(
                              children: [
                                for (final reply in thread.replies)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 10),
                                    child: _post(reply, reply: true),
                                  ),
                              ],
                            ),
                          ),
                      ],
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _post(BangumiComment comment, {bool reply = false}) {
    final theme = Theme.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!reply) ...[
          BangumiAvatar(url: comment.avatar, name: comment.nickname),
          const SizedBox(width: 9),
        ],
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      comment.nickname,
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  Text(
                    comment.dateLabel,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              BangumiCommentContent(
                comment.text,
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontSize: reply ? 12.5 : 13.5,
                  height: 1.5,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
