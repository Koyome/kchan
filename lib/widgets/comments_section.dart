/// 详情页「吐槽」tab —— 对齐 Kazumi 的 `info_comments_view`
///
/// 能力：
///   · 首屏拉第一页（20 条），滚动到底自动加载更多；
///   · **自动刷新**：tab 可见时每 30 秒静默拉一次第一页，新增的吐槽直接顶到最前
///     （只有内容真的变化时才重建，不会每次刷新都闪一下）；
///   · 手动刷新按钮 + 失败重试 + 空态；
///   · 头像走图片反代（`ImageProxy.candidates`），失败退回首字圆形占位。
///
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'loading.dart';
import 'bangumi_review_form.dart';
import '../api/account/bangumi_sync.dart';
import '../api/bangumi_collection.dart';
import '../store/local_store.dart' show FavStatus;

import 'bangumi_avatar.dart';
import 'bangumi_comment_content.dart';
import '../api/bangumi_comments.dart';
import '../theme.dart';

class CommentsSection extends StatefulWidget {
  const CommentsSection({
    super.key,
    required this.subjectId,
    required this.active,
    this.hotTags = const [],
    this.sync,
  });

  final int subjectId;
  final List<String> hotTags;
  final BangumiSync? sync;

  /// 该 tab 当前是否可见（不可见时暂停自动刷新，省流量）
  final bool active;

  @override
  State<CommentsSection> createState() => _CommentsSectionState();
}

class _CommentsSectionState extends State<CommentsSection> {
  final List<BangumiComment> _items = [];
  int _total = 0;
  int _offset = 0;
  bool _loading = true;
  bool _loadingMore = false;
  String? _error;
  DateTime? _updatedAt;
  Timer? _timer;
  int _request = 0;
  int _reviewId = 0;
  BangumiReview? _mine;
  bool _opening = false;
  (int, int, int?, bool)? _access;
  Future<BangumiReview?>? _reading;
  BangumiSync get _sync => widget.sync ?? BangumiSync.instance;

  void _bind() {
    _sync.addListener(_accessChanged);
    _sync.favorites.addListener(_accessChanged);
    _accessChanged();
  }

  void _unbind() {
    _sync.removeListener(_accessChanged);
    _sync.favorites.removeListener(_accessChanged);
  }

  void _accessChanged() {
    final followed =
        _sync.favorites.statusOf(widget.subjectId) != FavStatus.none;
    final key = (widget.subjectId, _sync.session, _sync.profile?.id, followed);
    if (_access == key) return;
    _access = key;
    _reviewId++;
    _reading = null;
    setState(() {
      _mine = null;
      _opening = false;
    });
    if (followed && _sync.profile != null && widget.active) {
      _reading = _readMine(_reviewId);
    }
  }

  Future<BangumiReview?> _readMine(int id) async {
    try {
      final result = await _sync.loadReview(widget.subjectId);
      if (!mounted || id != _reviewId) return null;
      setState(() => _mine = result);
      return result;
    } catch (e) {
      if (mounted && id == _reviewId && _opening) _message(reviewFailure(e));
      return null;
    } finally {
      if (mounted && id == _reviewId) _reading = null;
    }
  }

  void _message(String text) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _openReview() async {
    if (_opening) return;
    if (_sync.profile == null) {
      _message('请先在「我的 → Bangumi 账号」连接并授权。');
      return;
    }
    if (_sync.favorites.statusOf(widget.subjectId) == FavStatus.none) {
      _message('请先追番后再发表吐槽。');
      return;
    }
    final request = _reviewId;
    setState(() => _opening = true);
    try {
      final original = await (_reading ?? _readMine(request));
      if (!mounted ||
          request != _reviewId ||
          original == null ||
          ModalRoute.isCurrentOf(context) == false) {
        return;
      }
      final sync = _sync;
      final tags = widget.hotTags;
      setState(() => _opening = false);
      final saved = await showModalBottomSheet<BangumiReview>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        isDismissible: false,
        enableDrag: false,
        constraints: const BoxConstraints(maxWidth: 620),
        builder: (_) =>
            BangumiReviewForm(sync: sync, original: original, hotTags: tags),
      );
      if (!mounted || request != _reviewId || saved == null) return;
      setState(() => _mine = saved);
      _message(original.text.isEmpty ? '我的吐槽已发布' : '我的吐槽已更新');
      unawaited(_loadFirst(force: true));
    } finally {
      if (mounted && request == _reviewId) setState(() => _opening = false);
    }
  }

  Widget _entry(ColorScheme cs) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
      child: Material(
        color: cs.surfaceContainerLow,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(15),
          side: BorderSide(color: cs.outlineVariant.withValues(alpha: .6)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: _opening ? null : _openReview,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                Icon(Icons.edit_outlined, color: cs.primary, size: 19),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    '下面我简单喵两句',
                    style: TextStyle(
                      fontWeight: FontWeight.w500,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
                if (_opening)
                  const SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else
                  const Icon(Icons.chevron_right_rounded, size: 19),
              ],
            ),
          ),
        ),
      ),
    );
  }

  static const int _pageSize = 20;
  static const Duration _autoRefresh = Duration(seconds: 30);

  @override
  void initState() {
    super.initState();
    _bind();
    _loadFirst();
    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant CommentsSection old) {
    super.didUpdateWidget(old);
    if (old.sync != widget.sync) {
      final previous = old.sync ?? BangumiSync.instance;
      previous.removeListener(_accessChanged);
      previous.favorites.removeListener(_accessChanged);
      _access = null;
      _bind();
    }
    // A tab switch must not discard a confirmed review while the
    // public list is still cached or the account service is offline.
    if (!old.active && widget.active && _mine == null && _reading == null) {
      _access = null;
    }
    _accessChanged();
    if (old.subjectId != widget.subjectId) {
      _items.clear();
      _offset = 0;
      _total = 0;
      _error = null;
      _loading = true;
      _loadFirst();
    }
    if (old.active != widget.active) _syncTimer();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _unbind();
    super.dispose();
  }

  void _syncTimer() {
    _timer?.cancel();
    if (!widget.active) return;
    _timer = Timer.periodic(_autoRefresh, (_) {
      if (!mounted ||
          _loading ||
          _loadingMore ||
          ModalRoute.of(context)?.isCurrent == false) {
        return;
      }
      _loadFirst(silent: true, force: true);
    });
  }

  Future<void> _loadFirst({bool silent = false, bool force = false}) async {
    final request = ++_request;
    _loadingMore = false;
    if (!silent) setState(() => _loading = true);
    try {
      final page = await BangumiComments.firstPage(
        widget.subjectId,
        limit: _pageSize,
        force: force,
      );
      if (!mounted || request != _request) return;
      final before = _items.length;
      // 每个账号只有一条吐槽，刷新时用新内容替换旧内容。
      final seen = <String>{};
      String keyOf(BangumiComment c) =>
          c.userId > 0 ? '${c.userId}' : '${c.updatedAt}|${c.text.hashCode}';
      final merged = <BangumiComment>[];
      for (final c in [...page.items, if (silent) ..._items]) {
        if (seen.add(keyOf(c))) merged.add(c);
      }
      setState(() {
        _items
          ..clear()
          ..addAll(merged);
        _offset = silent && _offset > page.consumed
            ? (_offset + (page.total - _total).clamp(0, _pageSize)).toInt()
            : page.consumed;
        _total = page.total;
        _error = null;
        _loading = false;
        _updatedAt = DateTime.now();
      });
      if (silent && _items.length > before && before > 0) {
        final added = _items.length - before;
        if (added > 0 && mounted) {
          ScaffoldMessenger.maybeOf(context)?.showSnackBar(
            SnackBar(
              content: Text('新增 $added 条吐槽'),
              duration: const Duration(seconds: 2),
              behavior: SnackBarBehavior.floating,
            ),
          );
        }
      }
    } catch (e) {
      if (!mounted || request != _request) return;
      setState(() {
        _loading = false;
        _error = e is CommentsException ? e.message : '评论加载失败';
      });
    }
  }

  Future<void> _loadMore() async {
    if (_loadingMore || _loading) return;
    final request = _request;
    if (_offset >= _total) return;
    setState(() => _loadingMore = true);
    try {
      final page = await BangumiComments.more(
        widget.subjectId,
        offset: _offset,
        limit: _pageSize,
      );
      if (!mounted || request != _request) return;
      final seen = {
        for (final c in _items)
          c.userId > 0 ? '${c.userId}' : '${c.updatedAt}|${c.text.hashCode}',
      };
      setState(() {
        for (final c in page.items) {
          final k = c.userId > 0
              ? '${c.userId}'
              : '${c.updatedAt}|${c.text.hashCode}';
          if (seen.add(k)) _items.add(c);
        }
        _offset = page.consumed == 0 ? _total : _offset + page.consumed;
        _total = page.total > 0 ? page.total : _total;
        _loadingMore = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted || request != _request) return;
      setState(() {
        _loadingMore = false;
        _error = e is CommentsException ? e.message : '加载更多失败';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final canMore = _offset < _total;
    final me = _sync.profile;
    final mine = _mine;
    final publicMine = me == null
        ? null
        : _items.where((c) => c.userId == me.id).firstOrNull;
    // Never insert account data into the shared public list or its cache.
    final own = me != null && mine != null && mine.text.isNotEmpty
        ? BangumiComment(
            userId: me.id,
            nickname: me.name,
            avatar: me.avatar.isNotEmpty ? me.avatar : publicMine?.avatar ?? '',
            rate: mine.rate,
            text: mine.text,
            updatedAt: mine.updatedAt > 0
                ? mine.updatedAt
                : publicMine?.updatedAt ?? 0,
          )
        : publicMine;
    final visible = own == null
        ? _items
        : _items.where((c) => c.userId != own.userId).toList();
    final count =
        own != null && mine?.isPrivate != true && _total <= visible.length
        ? visible.length + 1
        : _total;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _entry(cs),
        // ── 标题行：条数 + 最后更新 + 刷新 ──
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 18, 8, 6),
          child: Row(
            children: [
              Text(
                '吐槽',
                style: Theme.of(context).textTheme.titleSmall?.copyWith(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(width: 8),
              if (count > 0)
                Text(
                  '$count 条',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    fontSize: 10.5,
                    color: cs.onSurface.withValues(alpha: .55),
                  ),
                ),
              const SizedBox(width: 8),
              if (_updatedAt != null)
                Text(
                  '更新于 ${_hms(_updatedAt!)}',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    fontSize: 10,
                    color: cs.onSurface.withValues(alpha: .38),
                  ),
                ),
              const Spacer(),
              IconButton(
                onPressed: _loading ? null : () => _loadFirst(force: true),
                icon: _loading
                    ? const SizedBox(
                        width: 15,
                        height: 15,
                        child: KLoadingMark(strokeWidth: 1.6),
                      )
                    : const Icon(Icons.refresh, size: 18),
                tooltip: '刷新吐槽',
                visualDensity: VisualDensity.compact,
                color: cs.onSurface.withValues(alpha: .6),
              ),
            ],
          ),
        ),
        if (own != null) _tile(own, true, mine: true),
        if (_loading && _items.isEmpty)
          if (useMobilePresentation)
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 14),
              child: KListSkeleton(),
            )
          else
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 26),
              child: Center(
                child: SizedBox(
                  width: 18,
                  height: 18,
                  child: KLoadingMark(strokeWidth: 1.8),
                ),
              ),
            )
        else if (_error != null && _items.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 18),
            child: Row(
              children: [
                Icon(Icons.cloud_off, size: 16, color: cs.error),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _error!,
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(fontSize: 12),
                  ),
                ),
                TextButton(
                  onPressed: () => _loadFirst(force: true),
                  style: TextButton.styleFrom(
                    minimumSize: const Size(48, 34),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                  child: const Text('重试', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
          )
        else if (_items.isEmpty && !canMore && own == null)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 22),
            child: Text(
              '还没有人吐槽，来聊聊这部番吧',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                fontSize: 12,
                color: cs.onSurface.withValues(alpha: .55),
              ),
            ),
          )
        else ...[
          for (int i = 0; i < visible.length; i++)
            _tile(visible[i], own == null && i == 0),
          if (canMore)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
              child: SizedBox(
                width: double.infinity,
                height: 38,
                child: OutlinedButton(
                  onPressed: _loadingMore ? null : _loadMore,
                  style: OutlinedButton.styleFrom(
                    side: BorderSide(color: cs.outlineVariant),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(K.radiusSm),
                    ),
                  ),
                  child: _loadingMore
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: KLoadingMark(strokeWidth: 1.6),
                        )
                      : Text(
                          '加载更多（$_total 条）',
                          style: const TextStyle(fontSize: 12.5),
                        ),
                ),
              ),
            )
          else
            const SizedBox(height: 18),
        ],
      ],
    );
  }

  Widget _tile(BangumiComment c, bool first, {bool mine = false}) {
    final canEdit =
        mine && _sync.favorites.statusOf(widget.subjectId) != FavStatus.none;
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
      decoration: BoxDecoration(
        border: first
            ? null
            : Border(
                top: BorderSide(
                  color: cs.outlineVariant.withValues(alpha: .45),
                  width: .6,
                ),
              ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          BangumiAvatar(url: c.avatar, name: c.nickname),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        c.nickname,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (c.rate > 0) ...[
                      const SizedBox(width: 6),
                      Icon(Icons.star_rounded, size: 12, color: cs.primary),
                      Text(
                        '${c.rate}',
                        style: TextStyle(fontSize: 11, color: cs.primary),
                      ),
                    ],
                    const SizedBox(width: 7),
                    if (mine)
                      DecoratedBox(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(8),
                          color: cs.primaryContainer,
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 3,
                          ),
                          child: Text(
                            '我的吐槽',
                            style: TextStyle(
                              color: cs.onPrimaryContainer,
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      )
                    else
                      Text(
                        c.dateLabel,
                        style: TextStyle(
                          fontSize: 10,
                          color: cs.onSurface.withValues(alpha: .38),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                BangumiCommentContent(
                  c.text,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.45,
                    color: cs.onSurface.withValues(alpha: .86),
                  ),
                ),
                if (mine) ...[
                  if (_mine?.tags.isNotEmpty == true)
                    Padding(
                      padding: const EdgeInsets.only(top: 5),
                      child: Text(
                        _mine!.tags.join(' · '),
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  Row(
                    children: [
                      if (_mine?.isPrivate == true)
                        const Padding(
                          padding: EdgeInsets.only(right: 5),
                          child: Tooltip(
                            message: '仅自己可见',
                            child: Icon(Icons.lock_outline, size: 13),
                          ),
                        ),
                      Expanded(
                        child: Text(
                          c.dateLabel,
                          style: TextStyle(
                            fontSize: 11,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                      if (canEdit)
                        TextButton(
                          onPressed: _opening ? null : _openReview,
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                          ),
                          child: const Text('修改'),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  static String _hms(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
}
