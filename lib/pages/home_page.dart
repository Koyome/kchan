/// 首页：每日放送时间轴（Kazumi 首页布局）+ 热门/本季
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../api/bangumi_api.dart';
import '../models.dart';
import '../store/local_store.dart';
import '../theme.dart';
import '../widgets/announcement.dart';
import '../widgets/app_logo.dart';
import '../widgets/remote_announcement.dart';
import '../widgets/update_prompt.dart';
import '../api/subject_scores.dart';
import '../widgets/common.dart';
import '../widgets/ios_glass_icon_button.dart';
import '../widgets/loading.dart';
import 'detail_page.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key, this.api});
  final BangumiApi? api;
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  List<CalendarDay>? _days;
  String? _error;
  bool _loading = false;
  int _loadId = 0;
  DateTime _season = _seasonStart(DateTime.now());
  int _selectedDay = DateTime.now().weekday; // 1=周一

  BangumiApi get _api => widget.api ?? BangumiApiHolder.api;
  bool get _isCurrentSeason => _season == _seasonStart(DateTime.now());

  @override
  void initState() {
    super.initState();
    _load();
    // 【v2.2.0】番剧更新时刻表（有就显示「几点几分更新」，没有就只显示日期）
    unawaited(_api.loadAirTimes());
    // 【v2.1.12】启动公告：首帧后弹出（关闭后 14 天内不再显示）
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      maybeShowAnnouncement(context).then((_) async {
        if (!mounted) return;
        // 先看有没有远程公告（推送生效），再检查更新
        await maybeShowRemoteAnnouncement(context);
        if (mounted) maybePromptUpdate(context);
      });
    });
    // 【v1.9.2】中文名在后台补齐后无感刷新（不再阻塞首屏）
    BangumiApi.nameEnrichTick.addListener(_onNamesEnriched);
  }

  @override
  void dispose() {
    BangumiApi.nameEnrichTick.removeListener(_onNamesEnriched);
    super.dispose();
  }

  /// 后台补完中文名：用缓存回填后轻量刷新（不发请求）
  void _onNamesEnriched() {
    if (!mounted || !_isCurrentSeason || _days == null) return;
    setState(() {
      _days = [
        for (final d in _days!)
          CalendarDay(
            weekday: d.weekday,
            weekdayCn: d.weekdayCn,
            items: BangumiApi.refillChineseNames(d.items),
          )
      ];
    });
  }

  void _observeScores() {
    final days = _days;
    if (days == null) return;
    final ids = <int>[
      for (final d in days)
        for (final s in d.items) s.id,
    ];
    if (ids.isNotEmpty) SubjectScores.instance.observe(ids, force: true);
  }

  Future<void> _load({bool force = false, DateTime? season}) async {
    if (_loading && season == null) return;
    final loadId = ++_loadId;
    setState(() {
      if (season != null) {
        _season = season;
        _days = null;
      }
      _loading = true;
      _error = null;
    });
    try {
      final current = _isCurrentSeason;
      final days = current
          ? await _api.calendarFast(force: force)
          : await _api.archivedCalendar(_season, force: force);
      if (!mounted || loadId != _loadId) return;
      setState(() {
        _days = days;
        _loading = false;
      });
      if (current) _observeScores();
    } catch (e) {
      if (!mounted || loadId != _loadId) return;
      setState(() {
        _error = e.toString().replaceFirst('ApiException: ', '');
        _loading = false;
      });
    }
  }

  static const _weekLabels = ['一', '二', '三', '四', '五', '六', '日'];
  static const _seasonLabels = ['冬季', '春季', '夏季', '秋季'];

  static int _quarter(DateTime date) => (date.month - 1) ~/ 3;
  static DateTime _seasonStart(DateTime date) =>
      DateTime(date.year, _quarter(date) * 3 + 1);

  Future<void> _pickSeason() async {
    final latest = _seasonStart(DateTime.now());
    var year = _season.year;
    var quarter = _quarter(_season);
    final season = await showDialog<DateTime>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) {
          final lastQuarter = year == latest.year ? _quarter(latest) : 3;
          return AlertDialog(
            title: const Text('选择放送季度'),
            scrollable: true,
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                DropdownButton<int>(
                  isExpanded: true,
                  menuMaxHeight: 320,
                  value: year,
                  items: [
                    for (var y = latest.year; y >= 2001; y--)
                      DropdownMenuItem(value: y, child: Text('$y 年')),
                  ],
                  onChanged: (value) {
                    if (value == null) return;
                    setDialogState(() {
                      year = value;
                      if (year == latest.year && quarter > _quarter(latest)) {
                        quarter = _quarter(latest);
                      }
                    });
                  },
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    for (var q = 0; q < _seasonLabels.length; q++)
                      ChoiceChip(
                        label: Text(_seasonLabels[q]),
                        selected: quarter == q,
                        onSelected: q > lastQuarter
                            ? null
                            : (_) => setDialogState(() => quarter = q),
                      ),
                  ],
                ),
              ],
            ),
            actions: [
              if (!_isCurrentSeason)
                TextButton(
                  onPressed: () => Navigator.of(context).pop(latest),
                  child: const Text('回到本季'),
                ),
              FilledButton(
                onPressed: () =>
                    Navigator.of(context).pop(DateTime(year, quarter * 3 + 1)),
                child: const Text('查看放送'),
              ),
            ],
          );
        },
      ),
    );
    if (mounted && season != null && season != _season) {
      await _load(season: season);
    }
  }

  static String _weekday(int day) => '周${_weekLabels[day - 1]}';

  static String _dateLabel(DateTime date) =>
      '${date.year}年${date.month}月${date.day}日';

  Widget _seasonPicker() {
    final label = '${_season.year}年${_seasonLabels[_quarter(_season)]}';
    const icon = Icon(Icons.expand_more_rounded, size: 20);
    final fallback = TextButton.icon(
      onPressed: _pickSeason,
      icon: icon,
      iconAlignment: IconAlignment.end,
      label: Text(label, style: Theme.of(context).textTheme.titleLarge),
    );
    if (!useIosPresentation) return fallback;
    final latest = _seasonStart(DateTime.now());
    return IosGlassIconButton(
      symbol: 'chevron.down',
      tooltip: '选择放送季度 · $label',
      icon: icon,
      caption: label,
      width: 144,
      fallback: fallback,
      menuItems: [
        if (!_isCurrentSeason)
          (
            id: latest.year * 4 + _quarter(latest),
            title: '回到本季',
            symbol: 'arrow.uturn.backward',
            selected: false,
          ),
      ],
      menuGroups: [
        for (var year = latest.year; year >= 2001; year--)
          (
            title: '$year 年',
            items: [
              for (var q = 0; q <= (year == latest.year ? _quarter(latest) : 3); q++)
                (
                  id: year * 4 + q,
                  title: _seasonLabels[q],
                  symbol: '',
                  selected: year == _season.year && q == _quarter(_season),
                ),
            ],
          ),
      ],
      onMenuSelected: (id) {
        final season = DateTime(id ~/ 4, (id % 4) * 3 + 1);
        if (season != _season) unawaited(_load(season: season));
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final android = useMobilePresentation;
    final body = _buildBody();
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 18,
        title: android ? const Text('放送表') : Row(
          children: [
            // 【v2.2.0】左上角改用软件图标（与桌面/设置页同一张图），
            // 不再是那个红底白字「K」。AppLogo 走 rootBundle，绕开资产清单问题。
            const AppLogo(size: 26, radius: 7),
            const SizedBox(width: 9),
            const Text('K酱'),
            const SizedBox(width: 8),
            Text('追番 · 放送表', style: Theme.of(context).textTheme.labelSmall?.copyWith(fontSize: 10)),
          ],
        ),
        actions: [
          IconButton(
            onPressed: _loading ? null : () => _load(force: true),
            icon: _loading
                ? const SizedBox(width: 17, height: 17, child: KLoadingMark(strokeWidth: 1.7))
                : const Icon(Icons.refresh, size: 20),
            tooltip: '刷新',
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 16, 0),
            child: _seasonPicker(),
          ),
          _weekTabs(),
          Expanded(
            child: android
                ? RefreshIndicator.noSpinner(onRefresh: () => _load(force: true), child: body)
                : RefreshIndicator(color: K.accent, onRefresh: () => _load(force: true), child: body),
          ),
        ],
      ),
    );
  }

  Widget _buildBody() {
    if (_error != null && _days == null) {
      return ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        children: [
          const SizedBox(height: 100),
          ErrorBar(message: _error!, onRetry: _load),
        ],
      );
    }
    if (_days == null) {
      return useMobilePresentation
          ? _calendarSkeleton()
          : const Center(child: KLoadingMark(strokeWidth: 2));
    }
    final items = _days!
            .where((day) => day.weekday == _selectedDay)
            .firstOrNull
            ?.items ??
        const <Subject>[];

    return CustomScrollView(
      key: ValueKey((_season, _selectedDay)),
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        if (_error != null)
          SliverToBoxAdapter(
            child: ErrorBar(message: _error!, onRetry: () => _load(force: true)),
          ),
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
            child: Row(
              children: [
                Text('${items.length} 部', style: Theme.of(context).textTheme.labelSmall),
                const Spacer(),
                // 【v2.2.0】放送表数据实际刷新时刻（精确到分钟）
                if (!_isCurrentSeason)
                  Text('按首播星期分组', style: Theme.of(context).textTheme.labelSmall)
                else if (BangumiApi.calendarUpdatedAt != null)
                  Text(
                    '更新于 ${_two(BangumiApi.calendarUpdatedAt!.hour)}:'
                    '${_two(BangumiApi.calendarUpdatedAt!.minute)}',
                    style: Theme.of(context)
                        .textTheme
                        .labelSmall
                        ?.copyWith(fontSize: 10),
                  ),
              ],
            ),
          ),
        ),
        if (items.isEmpty)
          const SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.only(top: 40),
              child: Center(child: Text('这一天暂无放送数据')),
            ),
          ),
        SliverList.separated(
          itemCount: items.length,
          separatorBuilder: (_, __) => const Divider(indent: 16, endIndent: 16),
          itemBuilder: (_, i) => _row(items[i]),
        ),
        const SliverToBoxAdapter(child: SizedBox(height: 28)),
      ],
    );
  }

  Widget _calendarSkeleton() => ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(18, 14, 18, 24),
        children: [
          for (var i = 0; i < 6; i++)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 9),
              child: KShimmer(
                child: Row(
                  children: [
                    KSkeletonBlock(width: 66, height: 92, radius: 9),
                    SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          KSkeletonBlock(height: 14, width: double.infinity),
                          SizedBox(height: 10),
                          KSkeletonBlock(height: 10, width: 128),
                          SizedBox(height: 8),
                          KSkeletonBlock(height: 10, width: 80),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      );

  Widget _weekTabs() {
    final cs = Theme.of(context).colorScheme;
    return SizedBox(
      height: 52 + (MediaQuery.textScalerOf(context).scale(12.5) - 12.5).clamp(0, 60),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        itemCount: 7,
        separatorBuilder: (_, __) => const SizedBox(width: 7),
        itemBuilder: (_, i) {
          final day = i + 1;
          final android = useMobilePresentation;
          final active = day == _selectedDay;
          final isToday = _isCurrentSeason && day == DateTime.now().weekday;
          final selectedInk = cs.onPrimary;
          final selectedBg = cs.primary;
          final radius = BorderRadius.circular(android ? 10 : K.radiusSm);
          return Semantics(
            selected: active,
            button: true,
            child: Material(
              color: active ? selectedBg : cs.surface,
              shape: RoundedRectangleBorder(
                borderRadius: radius,
                side: BorderSide(color: active ? selectedBg : cs.outlineVariant, width: .9),
              ),
              child: InkWell(
                borderRadius: radius,
                onTap: () => setState(() => _selectedDay = day),
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: android ? 10 : 13, vertical: 4),
                  child: Row(
                    children: [
                      Text(
                        _weekday(day),
                        style: TextStyle(fontSize: 12.5, color: active ? selectedInk : cs.onSurface, height: 1.2),
                      ),
                      if (isToday) ...[
                        const SizedBox(width: 4),
                        Container(
                          width: 4,
                          height: 4,
                          decoration: BoxDecoration(
                            color: active ? selectedInk : cs.primary,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  /// 【v2.2.0】两位补零
  static String _two(int v) => v < 10 ? '0$v' : '$v';

  String _airLine(Subject s) {
    final parts = <String>[];
    var wd = s.airWeekday >= 1 && s.airWeekday <= 7 ? s.airWeekday : 0;
    // 【v2.2.0】搜索式放送表不返回 air_weekday（只有 air_date），
    // 这里按日期推星期，保证每张卡片都能看到「周几」。
    if (wd == 0 && s.airDate.isNotEmpty) {
      wd = DateTime.tryParse(s.airDate)?.weekday ?? 0;
    }
    if (useMobilePresentation) {
      final date = DateTime.tryParse(s.airDate);
      if (date != null) parts.add(_dateLabel(date));
      if (date == null && s.airDate.isNotEmpty) parts.add(s.airDate);
      if (wd > 0) parts.add(_weekday(wd));
    } else {
      if (wd > 0) parts.add(_weekday(wd));
      if (s.airDate.isNotEmpty) parts.add(s.airDate);
    }
    final tm = _isCurrentSeason ? BangumiApi.airTimeOf(s.id) : '';
    if (tm.isNotEmpty) parts.add('$tm 更新');
    return parts.isEmpty ? '放送时间未知' : parts.join(' · ');
  }

  Widget _row(Subject s) {
    final tt = Theme.of(context).textTheme;
    final cs = Theme.of(context).colorScheme;
    final android = useMobilePresentation;
    final windows = useWindowsPresentation;
    final coverWidth = windows ? 84.0 : (android ? 66.0 : 62.0);
    return InkWell(
      onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => DetailPage(subjectId: s.id, initial: s))),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
        child: Row(
          crossAxisAlignment: android || windows ? CrossAxisAlignment.center : CrossAxisAlignment.start,
          children: [
            KCover(url: s.images.cover, width: coverWidth, height: windows ? 118 : (android ? 92 : 87), radius: 9, subjectId: s.id),
            SizedBox(width: windows ? 16 : (android ? 14 : 12)),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(s.displayName, maxLines: 2, overflow: TextOverflow.ellipsis, style: tt.bodyLarge?.copyWith(
                    fontSize: windows ? 18 : 14.5, height: 1.35,
                    fontWeight: windows ? FontWeight.w600 : null,
                  )),
                  if (s.name.isNotEmpty && s.displayName != s.name)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(s.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: tt.labelSmall?.copyWith(fontSize: windows ? 12.5 : 10.5, letterSpacing: .2)),
                    ),
                  const SizedBox(height: 7),
                  if (android) ...[
                    Text(_airLine(s), style: tt.bodySmall?.copyWith(fontSize: 12, height: 1.35)),
                    if (s.score > 0 || Store.favorites.statusOf(s.id) != FavStatus.none)
                      const SizedBox(height: 4),
                  ],
                  Row(
                    children: [
                      if (s.score > 0) ...[
                        Icon(Icons.star_rounded, size: windows ? 16 : 13, color: K.accent.withValues(alpha: .8)),
                        const SizedBox(width: 3),
                        if (_isCurrentSeason)
                          LiveScoreText(
                            id: s.id,
                            fallback: s.score,
                            style: TextStyle(
                              fontFamily: K.monoFamily,
                              fontFamilyFallback: K.monoFallback,
                              fontSize: windows ? 15 : 12,
                              fontWeight: FontWeight.w600),
                          )
                        else
                          Text(s.score.toStringAsFixed(1),
                              style: TextStyle(
                                  fontSize: windows ? 15 : 12,
                                  fontWeight: FontWeight.w600)),
                        const SizedBox(width: 10),
                      ],
                      // 【v2.2.0】放送信息：星期 + 日期 +（时刻表里有的话）HH:mm
                      if (!android) Expanded(child: Text(
                        _airLine(s),
                        style: tt.labelSmall?.copyWith(fontSize: windows ? 12.5 : 10.5),
                      )),
                      if (android) const Spacer(),
                      _favTag(s),
                    ],
                  ),
                  if (s.tags.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(s.tags.take(4).join(' · '),
                          maxLines: 1, overflow: TextOverflow.ellipsis, style: tt.labelSmall?.copyWith(fontSize: 10, color: cs.onSurface.withValues(alpha: .42))),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _favTag(Subject s) {
    return AnimatedBuilder(
      animation: Store.favorites,
      builder: (context, _) {
        final st = Store.favorites.statusOf(s.id);
        if (st == FavStatus.none) return const SizedBox.shrink();
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(color: useMobilePresentation ? Theme.of(context).colorScheme.surfaceContainerHighest : K.accent, borderRadius: BorderRadius.circular(5)),
          child: Text(st.label, style: TextStyle(fontSize: 9.5, color: useMobilePresentation ? Theme.of(context).colorScheme.onSurface : Colors.white, height: 1.25)),
        );
      },
    );
  }
}
