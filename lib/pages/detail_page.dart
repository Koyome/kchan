/// 番剧详情页：Bangumi 元数据 + 分集 + 播放源聚合
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable, defaultTargetPlatform;
import 'package:flutter/material.dart';

import '../api/bangumi_api.dart';
import '../api/cover_cache.dart';
import '../api/sefun_playback.dart';
import '../api/diag_log.dart' show kLog;
import '../api/episode_union.dart';
import '../api/follow_updates.dart';
import '../api/kazumi_rules.dart' show RuleRegistry;
import '../api/source_groups.dart';
import '../api/source_health.dart';
import '../api/playback_source_order.dart';
import '../api/subject_scores.dart';
import '../api/video_sources.dart';
import '../api/source_access.dart';
import 'source_access_page.dart';
import '../models.dart';
import '../store/local_store.dart';
import '../theme.dart';
import '../widgets/comments_section.dart';
import '../widgets/common.dart';
import '../widgets/loading.dart';
import 'player_page.dart';
import 'search_page.dart';

class DetailPage extends StatefulWidget {
  final int subjectId;
  final Subject? initial;
  final BangumiApi? api;
  final HistoryEntry? resumeEntry;

  /// 【E2E 自动化】源聚合完成后自动播放第一集（测试脚本用）
  final bool autoPlay;
  const DetailPage({super.key, required this.subjectId, this.initial, this.autoPlay = false, this.api, this.resumeEntry});

  @override
  State<DetailPage> createState() => _DetailPageState();
}

class _DetailPageState extends State<DetailPage> with WidgetsBindingObserver {
  SubjectDetail? _detail;
  List<Episode> _episodes = [];
  Future<List<Episode>>? _episodeMetadata;
  List<BgmCharacter> _chars = [];
  List<RelatedSubject> _related = [];
  bool _loadingCharacters = false;
  bool _loadingRelated = false;
  int _supplementRequest = 0;

  bool _loading = true;

  /// 评分/排名是否已经是「本次精确刷新」的值。
  ///
  /// 旧实现首帧直接渲染缓存里的 score/rank（内存 10 分钟、磁盘 24 小时），
  /// 用户会先看到旧数据、一秒后才跳成新值 —— 感知就是「旧数据没清掉」。
  /// 现在拿到精确结果前只显示「评分更新中…」占位。
  bool _scoreFresh = false;

  SubjectDetail? _verifiedRating;
  bool _ratingUnavailable = false;
  bool _ratingRefreshing = false;
  bool get _refreshExactRating =>
      (useMobilePresentation && !useIosPresentation) || useWindowsPresentation;
  bool get _episodeAwareSources => _refreshExactRating || useIosPresentation;

  String? _error;

  // 播放源聚合
  final Map<String, AggregatedSource> _sources = {};
  bool _sourceLoading = false;
  bool _sourceTried = false;

  /// 【v2.1.16】线路面板是**独立路由**，父页面 setState 不会重建它。
  /// 聚合结果陆续到达时靠这个 notifier 把新线路推进已打开的面板 ——
  /// 用户点「开始观看」立刻能进面板，不用等整轮聚合跑完（原来要等 20+ 秒）。
  final ValueNotifier<int> _sourcesRevision = ValueNotifier<int>(0);

  /// 本轮聚合里「已经出结论的源数 / 计划探测的源数」（面板进度文案用）
  int _sourceDone = 0;
  int _sourcePlanned = 0;

  /// 用户选中的播放源（线路）。空 = 自动取第一个可用源
  String _selectedSourceId = '';

  /// 当前生效的源：优先用户选择，其次「集数最多」的可用源
  ///
  /// 【v2.1.1】默认源从「第一个可用」改为「集数最多」：
  /// 各源更新速度不一，新番更新时常常只有个别源（如 DM84）有最新一集，
  /// 取第一个可用源会把最新一集藏在卡片后面。集数并列时保持原顺序
  /// （即仍为第一个可用源），不改变无更新时的体感。
  AggregatedSource? get _currentSource {
    final sel = _sources[_selectedSourceId];
    if (sel != null && sel.error == null && sel.bangumi.hasPlayableLine) {
      return sel;
    }
    // 【v2.1.17】默认源 = 排序后的第一条可用源（有效且集数最多），
    // 不再是「集号最大」——那条可能只收录了两集。
    for (final a in _sourceMenuGroups) {
      if (a.error == null && a.bangumi.hasPlayableLine) return a;
    }
    return null;
  }

  /// 一部番（含各线路）的最大集数；无剧集时为 0
  static double _maxEpisodeSort(SourceBangumi b) {
    var max = 0.0;
    for (final r in b.roads) {
      for (final e in r.episodes) {
        if (e.sort > max) max = e.sort.toDouble();
      }
    }
    for (final e in b.episodes) {
      if (e.sort > max) max = e.sort.toDouble();
    }
    return max;
  }

  int _tab = 0; // 0 分集 1 详情/简介 2 角色 3 相关

  /// 上次聚合成功的时间戳（用于「回到详情页时自动检测新一集」）
  DateTime? _sourcesFetchedAt;

  /// 聚合结果保鲜期：超过这个时长再回到详情页就自动重新聚合一次。
  ///
  /// 【v2.1.0】新番周更时，用户经常是「应用一直开着 / 从后台切回来」。
  /// 这时详情页里缓存的剧集列表还停在几小时前，看不到新出的一集。
  /// 设成 10 分钟：既不会在短时间内反复刷（引发用户反馈的「变卡」），
  /// 也能保证切回前台时拿到最新一集的可用资源。
  static const Duration _sourcesTtl = Duration(minutes: 10);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sourcesRevision.dispose();
    super.dispose();
  }

  /// 【v2.1.0】切回前台时自动检测新一集。
  ///
  /// 只在「页面可见 + 数据已过期 + 空闲中」时才重新聚合，
  /// 不阻塞 UI、不叠加并发（刷新中的请求由 `_sourceLoading` 挡住）。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    if (!mounted || _sourceLoading || ModalRoute.isCurrentOf(context) == false) return;
    final at = _sourcesFetchedAt;
    if (at == null) return;
    if (DateTime.now().difference(at) < _sourcesTtl) return;
    final s = _detail ?? widget.initial;
    if (s == null) return;
    kLog('[详情] 恢复前台：聚合结果已过期（${DateTime.now().difference(at).inMinutes} 分钟）→ 自动刷新线路');
    _loadSources(s);
  }

  Future<void> _load() async {
    kLog('[详情] 开始加载 subject=${widget.subjectId} autoPlay=${widget.autoPlay}');
    final request = ++_supplementRequest;
    setState(() {
      _loading = true;
      if (_refreshExactRating) {
        _verifiedRating = null;
        _ratingUnavailable = false;
        _ratingRefreshing = false;
      }
      _loadingCharacters = true;
      _loadingRelated = true;
      _error = null;
    });
    try {
      final api = widget.api ?? BangumiApiHolder.api;
      // 打开详情时取一次最新评分（只此一次，不做周期刷新）
      if (_refreshExactRating) {
        unawaited(_refreshRating());
      }
      // 【v2.1.6 首屏拆分】关键路径只留 subject + episodes：
      //
      // v1.9.1 曾把 4 个请求一起 `Future.wait`——但**等全部完成才渲染**，
      // 「角色 / 相关」这两个没人首屏看的 tab 数据也会拖住首屏最坏 6 秒，
      // 还把 `_loadSources`（播放源聚合，真正决定「能不能看」的）一起拖住。
      // Kazumi 的做法就是角色/相关分 tab 懒加载。
      //
      // 现在：subject + episodes 完成 → 立即渲染并**同时启动源聚合**；
      // 角色/相关转后台，完成后单独 setState 补上（不阻塞任何东西）。
      kLog('[详情] 拉取条目元数据 + 分集（首屏关键路径）…');

      final detailF = api.subject(widget.subjectId);
      final epsF = _episodeMetadata = api
          .episodes(widget.subjectId)
          .then((v) => v.toList())
          .catchError((_) => <Episode>[]);

      // 后台补：角色 / 相关（各自失败只留空，不碰首屏）
      unawaited(api
          .characters(widget.subjectId)
          .then((v) => v.toList())
          .then((chars) {
        if (!mounted || request != _supplementRequest) return;
        setState(() => _chars = chars);
      }).catchError((_) {}).whenComplete(() {
        if (mounted && request == _supplementRequest) {
          setState(() => _loadingCharacters = false);
        }
      }));
      unawaited(api
          .relations(widget.subjectId)
          .then((v) => v.toList())
          .then((rel) {
        if (!mounted || request != _supplementRequest) return;
        setState(() => _related = rel);
      }).catchError((_) {}).whenComplete(() {
        if (mounted && request == _supplementRequest) {
          setState(() => _loadingRelated = false);
        }
      }));
      // 【v2.1.10 · 逐项等待 + 分段日志】
      // 原来用 `Future.wait([detailF, epsF])`：任一项抛错就整体失败，
      // 而且外层 catch 不打日志 → 详情页会「静默卡死」，无法定位。
      // 现在分开等、各带日志，谁出问题一眼可见。
      final SubjectDetail detail;
      List<Episode> eps;
      try {
        detail = await detailF;
        kLog('[详情] ① 条目元数据到位: ${detail.displayName}');
      } catch (e, st) {
        kLog('[详情] ① 条目元数据失败: $e\n$st');
        rethrow;
      }
      if (!mounted || request != _supplementRequest) return;
      if (_refreshExactRating) {
        setState(() {
          _detail = detail;
          _loading = false;
          _sourceLoading = true;
        });
      }
      try {
        eps = await epsF;
        kLog('[详情] ② 分集到位: ${eps.length} 集');
      } catch (e) {
        // 分集失败不该拖死整页 —— 用空列表兜底，详情仍可浏览
        kLog('[详情] ② 分集失败（用空列表兜底，不阻塞详情）: $e');
        eps = const <Episode>[];
      }
      kLog('[详情] 元数据 OK: ${detail.displayName}（分集 ${eps.length}）');
      if (!mounted || request != _supplementRequest) return;
      setState(() {
        _detail = detail;
        _episodes = eps.where((e) => e.type == 0).toList();
        if (_episodes.isEmpty) _episodes = eps;
        _loading = false;
      });
      _loadSources(detail);
      if (_refreshExactRating) return;

      // 【v2.2.0 · 评分实时更新】首屏渲染用的是缓存（可能评分已过时）。
      // 这里在后台强制走网络拉一次最新数据，评分/排名有变化就刷新。
      // 用户看到的流程：页面秒开 → 如果评分变了，数字自动更新（无感）。
      unawaited(api
          .subject(widget.subjectId, force: true, exact: true)
          .then((fresh) {
        if (!mounted || _detail == null) return;
        // 无论变没变都写进全局评分表：列表页（首页/搜索/热门）立刻同步
        SubjectScores.instance.put(
          widget.subjectId,
          score: fresh.score,
          rank: fresh.rank,
          total: fresh.total,
        );
        // 旧快照（评分人数更少）不允许覆盖已显示的新数据
        if (fresh.total > 0 &&
            _detail!.total > 0 &&
            fresh.total < _detail!.total) {
          kLog('[详情] 忽略旧快照：${fresh.total} 人 < ${_detail!.total} 人');
          if (mounted) setState(() => _scoreFresh = true);
          return;
        }
        if (fresh.score != _detail!.score || fresh.rank != _detail!.rank) {
          kLog('[详情] 评分实时更新: ${_detail!.score} → ${fresh.score}'
              '（排名 ${_detail!.rank} → ${fresh.rank}）');
          setState(() => _detail = fresh);
        }
        if (mounted) setState(() => _scoreFresh = true);
      }).catchError((_) {
        // 失败也要放行：宁可显示缓存值，也不能一直「更新中」
        if (mounted) setState(() => _scoreFresh = true);
      }));
    } catch (e) {
      // 【v2.1.10】必须打日志：原来这里只 setState 不打日志，
      // 导致「详情页加载失败」在诊断日志里完全静默 ——
      // 排查时看不到是谁抛的错，只能盲猜。
      kLog('[详情] 加载失败: $e');
      if (!mounted || request != _supplementRequest) return;
      setState(() {
        if (_refreshExactRating) _detail ??= _verifiedRating;
        _error = e.toString().replaceFirst('ApiException: ', '');
        _loading = false;
      });
      if (widget.initial != null) {
        _loadSources(SubjectDetail(
            id: widget.initial!.id,
            name: widget.initial!.name,
            nameCn: widget.initial!.nameCn));
      }
    }
  }

  Future<void> _refreshRating() async {
    if (_ratingRefreshing) return;
    final request = _supplementRequest;
    final api = widget.api ?? BangumiApiHolder.api;
    setState(() => _ratingRefreshing = true);
    try {
      final fresh = await api.latestSubject(widget.subjectId);
      if (!mounted || request != _supplementRequest) return;
      // 同步给列表页：首页/搜索/追番的卡片立刻用上最新评分与人数
      SubjectScores.instance.put(
        widget.subjectId,
        score: fresh.score,
        rank: fresh.rank,
        total: fresh.total,
      );
      setState(() {
        _verifiedRating = fresh;
        _ratingUnavailable = false;
        if (_error != null) _detail ??= fresh;
      });
    } catch (error) {
      if (!mounted || request != _supplementRequest) return;
      kLog('[评分] #${widget.subjectId} 无法更新: $error');
      setState(() {
        _ratingUnavailable = true;
        _verifiedRating = null;
      });
    } finally {
      if (mounted && request == _supplementRequest) {
        setState(() => _ratingRefreshing = false);
      }
    }
  }

  /// 聚合各播放源
  ///
  /// 【v1.9.1】从「等全部」改为「来一个显示一个」。
  ///
  /// 【v1.9.3 · 快车道】默认开启的源从 2 条增加到 6 条后，
  /// 若全部一起并发，首屏仍要等**最慢那条**（体检数据里 TvTFun 近 6s）。
  /// 所以按实测耗时排序，先跑最快的 [RuleRegistry.fastLaneCount] 条，
  /// 它们出结果后**立刻渲染**，剩余源在下一帧再补 ——
  /// 用户体感是「点进去就有剧集」，而不是等最慢的源。
  Future<void> _loadSources(Subject subject) async {
    setState(() {
      _sourceLoading = true;
      _sourceTried = true;
      _sourceDone = 0;
      _sourcePlanned = 0;
    });
    _sourcesRevision.value++;
    _bangumiLookups = 0; // 每轮聚合重新计数（反查 Bangumi 限 3 次）
    final title = subject.displayName.isNotEmpty ? subject.displayName : subject.name;
    _sourceTitle = title;
    // 【v2.1.0】备用名：Bangumi 的中文名与日文名都记下。
    // 新番最常见「中文名搜不到、日文名能搜到」（或反过来）——
    // 实测 FQDM 搜「转生就是剑 第二季」0 条、搜「転生したら剣でしたII」命中。
    // 主名无结果时单源会自动用备用名重试（见 _runOneSource）。
    final alt = (title == subject.nameCn) ? subject.name : subject.nameCn;
    _sourceAltTitle = alt.trim();

    // 排序：离线分类打底 + **被动健康记录**微调
    //
    // 被动记录的意思是：只在用户真实搜索时记一笔成败，**不发任何额外请求**。
    // 连续失败 2 次的源排到最后（但仍会尝试），成功过的按实测耗时排。
    // 30 分钟自动过期，所以源站恢复后会自动回到前面。
    //
    // 为什么不做启动探测：曾经试过并发探 86 个源，结果启动瞬间抢带宽，
    // 把数据源请求拖成不稳定 —— 用户反馈「所有数据源不可达」。已撤回。
    final sources = SourceRegistry.active.toList()
      ..sort((a, b) {
        final probe = SourceHealth.probePriority(a.name)
            .compareTo(SourceHealth.probePriority(b.name));
        if (probe != 0) return probe;
        final ca = SourceClassifier.classify(a.rule);
        final cb = SourceClassifier.classify(b.rule);
        final la = SourceHealth.sortScore(a.rule.name,
            staticFallback: ca.latencyMs);
        final lb = SourceHealth.sortScore(b.rule.name,
            staticFallback: cb.latencyMs);
        // 【v2.2.2】用户指定顺序：moonci 第一、DM84 最后。
        // 但「连续失败的源」仍然优先降权到最末（线路不在线时不占前排）。
        final degradedA = SourceHealth.isDegraded(a.rule.name);
        final degradedB = SourceHealth.isDegraded(b.rule.name);
        if (degradedA != degradedB) return degradedA ? 1 : -1;
        final pa = SourceHealth.priorityRank(a.rule.name);
        final pb = SourceHealth.priorityRank(b.rule.name);
        if (pa != pb) return pa.compareTo(pb);
        if (la != lb) return la.compareTo(lb);
        return ca.kind.index.compareTo(cb.kind.index);
      });

    final isMobile = useMobilePresentation;

    // 【v2.1.16 · 缩短「可用线路出现时间」】
    // 快车道从 3 条提到 5 条（手机端）：实测每条「搜索 + 取分集」约 1~2s，
    // 5 条并发仍远低于链路承载，但**第一条可用线路出现得更早**。
    // 桌面端维持 3 条（红线：电脑端行为不变）。
    // 【v2.2.0】手机端快车道 5 → 6：默认启用的线路正好 6 条，这样第一波就
    // 全部并发出发，不再有「第二批要等第一批」的额外等待；桌面端维持 3 条。
    final fastCount = isMobile ? 6 : RuleRegistry.fastLaneCount;
    final fast = sources.take(fastCount).toList();
    final rest = sources.skip(fastCount).toList();
    _sourcePlanned = sources.length;
    kLog('[聚合] 共 ${sources.length} 条线路：快车道 ${fast.length} 条 '
        '(${fast.map((s) => s.name).join(",")})，补充 '
        '${rest.length} 条 (${rest.map((s) => s.name).join(",")})');

    // 快车道：先跑，出结果立即渲染
    final fastPending = [for (final s in fast) _runOneSource(s, title)];

    // 补充车道：等快车道全部有结论后再发（避免抢带宽把首屏拖慢）
    final remaining = () async {
      await Future.wait(fastPending);
      if (!mounted) return;
      // 【v2.1.11 · 分批并发】
      //
      // 旧代码把剩下几十条线路**一次性全部并发**发出。手机上这会瞬间占满
      // 连接数：不仅详情页自己慢十几秒，还会把首页/搜索的请求一起挤住，
      // 表现就是「所有数据源又慢又经常不可达」。
      //
      // 改成分批（每批 6 条），保留多源并进的优势，但不再打满链路。
      const batchSize = 6;
      for (var i = 0; i < rest.length; i += batchSize) {
        if (!mounted) return;
        final end = i + batchSize > rest.length ? rest.length : i + batchSize;
        final batch = rest.sublist(i, end);
        await Future.wait([for (final s in batch) _runOneSource(s, title)]);
      }
      if (!mounted) return;
      setState(() => _sourceLoading = false);
      _sourcesRevision.value++;
      // 记录聚合完成时间，供「切回前台自动检测新一集」判断新鲜度
      _sourcesFetchedAt = DateTime.now();
      _recordFollowLatest();
    }();
    unawaited(remaining);

    // 【E2E 自动化】等第一条可用线路出来就自动播放（测试专用）
    if (widget.autoPlay) {
      await Future.wait(fastPending);
      if (!mounted) return;
      var usable = _currentSource;
      if (usable == null || usable.bangumi.episodes.isEmpty) {
        // 快车道没出结果：等补充车道
        await remaining;
        if (!mounted) return;
        usable = _currentSource;
      }
      if (usable != null && usable.bangumi.hasPlayableLine) {
        final subject2 = _detail ?? widget.initial;
        kLog('[E2E] 自动播放 ${usable.source.name} 第 1 集');
        await Future<void>.delayed(const Duration(milliseconds: 300));
        if (mounted) {
          final hit = _firstPlayableOf(usable);
          if (hit != null) {
            await _playFromSource(usable, hit.episode, subject2,
                lineIndex: hit.lineIndex);
          }
        }
      } else {
        kLog('[E2E] 无可用源可自动播放');
      }
    }
  }

  /// 当前聚合用的番名（单源刷新时复用）
  String _sourceTitle = '';

  /// 备用番名（日文/中文中的另一个；主名搜不到时兜底用）
  String _sourceAltTitle = '';

  /// 正在单独刷新中的源（卡片上显示转圈）
  final Set<String> _refreshingSources = {};

  /// 单源聚合：搜索 → 分集。
  ///
  /// 【v2.1.0 · 新番修复】两处实测驱动的调整：
  ///   1. 超时 10s → 15s：DM84 这类「慢但没死」的源在新番高峰期
  ///      单请求就要 6~7s，10s 外层超时把它整源误判成「连接失败」；
  ///   2. 主名无命中/异常时，用**备用名**（日文 ↔ 中文）重试一次：
  ///      实测 FQDM 用中文名搜不到「转生就是剑 第二季」，换日文名即命中。
  ///
  /// 超时只对慢源生效；各源并发聚合，快车道的首屏不受影响。
  void _requireAccess(VideoSource s, String title, SourceAccessRequired access) {
    _sources[s.id] = AggregatedSource(source: s, bangumi: SourceBangumi(title: title),
        error: access.label, access: access);
  }

  Future<void> _runOneSource(VideoSource s, String title, {bool isManualRefresh = false}) async {
    if (isManualRefresh) {
      setState(() => _refreshingSources.add(s.id));
      _sourcesRevision.value++;
    }
    // 【v2.1.16】手机端单个源的超时从 15s 收到 10s：
    // 实测正常源 1~3s 就有结论，15s 只对「已经半死的源」有意义，
    // 而它会把整轮聚合（24 条源）拖到 20 秒以上 —— 用户看到的「线路加载过慢」。
    final isMobile = defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS;
    // 【v2.2.0】手机端单源 10s → 8s：坏线路每条要烧掉整个超时，
    // 6 条并发时最坏等待从 10s 降到 8s（桌面端保持 15s，红线不动）。
    final perSourceTimeout = Duration(seconds: isMobile ? 8 : 15);
    final sw = Stopwatch()..start();
    try {
      final hits = await s.search(title).timeout(perSourceTimeout);
      if (hits.isEmpty) {
        // 主名未收录 → 备用名兜底（只多一次搜索，命中即换备用名展示）
        final alt = _sourceAltTitle;
        if (alt.isNotEmpty && alt != title) {
          final altHits = await s
              .search(alt)
              .timeout(perSourceTimeout)
              .catchError((_) => const <SourceSearchItem>[],
                  test: (e) => e is! SourceAccessRequired);
          if (altHits.isNotEmpty) {
            kLog('[聚合] ${s.name} 主名「$title」未命中，备用名「$alt」命中 ${altHits.length} 条');
            await _fillSource(s, alt, altHits, sw);
            return;
          }
        }
      }
      await _fillSource(s, title, hits, sw);
    } on SourceAccessRequired catch (access) {
      _requireAccess(s, title, access);
    } catch (e) {
      // 主名抛错（超时/连接失败）也试一次备用名：有的源只是对某个词不响应
      final alt = _sourceAltTitle;
      if (alt.isNotEmpty && alt != title) {
        try {
          final altHits = await s.search(alt).timeout(perSourceTimeout);
          if (altHits.isNotEmpty) {
            kLog('[聚合] ${s.name} 主名「$title」异常，备用名「$alt」命中 ${altHits.length} 条');
            await _fillSource(s, alt, altHits, sw);
            return;
          }
        } on SourceAccessRequired catch (access) {
          _requireAccess(s, alt, access);
          return;
        } catch (_) {/* 备用名也失败，落回原错误 */}
      }
      // 被动健康：这个源这次真的连不上，记一笔（连续 2 次才降权）
      SourceHealth.reportFailure(s.name);
      _sources[s.id] = AggregatedSource(
          source: s, bangumi: SourceBangumi(title: title), error: '连接失败');
      kLog('[聚合] ${s.name} kw="$title" 失败(${sw.elapsedMilliseconds}ms): '
          '${e.toString().split('\n').first}');
    } finally {
      if (isManualRefresh) _refreshingSources.remove(s.id);
      // 无论成功/失败/走备用名分支，都算「这条源已有结论」：
      // 进度与面板刷新统一放在 finally，避免提前 return 把计数漏掉。
      if (mounted) {
        setState(() {
          if (!isManualRefresh) _sourceDone++;
        });
        // 让已经打开着的线路面板立刻看到这条结果
        _sourcesRevision.value++;
      }
    }
  }

  Future<void> _fillSource(VideoSource s, String title, List<SourceSearchItem> hits, Stopwatch sw) async {
    // 被动健康：搜索有命中就说明这个源此刻是通的，记下耗时。
    // （放在方法开头，避免下面候选校验的 return 绕过统计。）
    if (hits.isNotEmpty) {
      SourceHealth.reportSuccess(s.name, sw.elapsedMilliseconds);
    }
    // 【v2.1.3】候选三重校验（目标 = 搜索关键词，即「用户想要的番」）：
    //   ① 季数不符（候选是上一季/基础名条目）→ 拒；
    //   ② 表面重合（归一化相等/包含/Jaccard）→ 过；
    //   ③ 表面不过（典型：站内译名与 Bangumi 不同，如「转生成为魔剑」vs
    //      「转生就是剑」）→ 用 **Bangumi 搜索反查**候选标题：能搜到本番
    //      （前 3 条含 subject id）= 同一部番的另一种译名 → 过；否则拒。
    // 实测：DM84 搜日文返回 28 条垃圾（首选「乙女游戏 第二季」，季数相同
    // 骗过打分）→ 反查指向 264089 ≠ 本番 → 拒；moonci/FQDM 的正确条目
    // 「转生成为魔剑(了)第二季」→ 反查命中 412008 → 保留。
    final ranked = SourceMatch.rank(hits, title);
    if (ranked.isNotEmpty) {
      final best = ranked.first;
      final mismatch = SourceMatch.seasonMismatch(title, best);
      final plausible = mismatch ? false : await _candidatePlausible(title, best);
      if (mismatch || !plausible) {
        _sources[s.id] = AggregatedSource(
            source: s,
            bangumi: SourceBangumi(title: title),
            error: mismatch ? '未收录（仅找到同名旧季）' : '未收录（候选与目标不符）');
        kLog('[聚合] ${s.name} kw="$title" 弃用候选「${best.title}」'
            '（${mismatch ? "季数不符" : "反查非本番"}）${sw.elapsedMilliseconds}ms');
        return;
      }
    }
    if (hits.isEmpty) {
      _sources[s.id] = AggregatedSource(
          source: s, bangumi: SourceBangumi(title: title), error: '未收录');
    } else {
      // 【v2.1.3】用搜索关键词（而非首条命中的标题）做季数校验的目标：
      // 关键词才是「用户想要的番」，命中条目由 SourceMatch.rank 重排后择优
      final isMobile = defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS;
      final b = await s
          .bangumiDetail(fallbackTitle: title, seeds: hits)
          .timeout(Duration(seconds: isMobile ? 8 : 15));
      _sources[s.id] = AggregatedSource(
          source: s, bangumi: b, error: b.episodes.isEmpty ? '未收录可播放剧集' : null);
    }
    kLog('[聚合] ${s.name} kw="$title" ok ${sw.elapsedMilliseconds}ms');
  }

  /// 本页反查 Bangumi 的次数（每次聚合最多 3 次，防止多源垃圾各查一遍）
  int _bangumiLookups = 0;

  /// 候选可信性：先表面重合（免网络），不行就 Bangumi 搜索反查（译名词典）
  Future<bool> _candidatePlausible(String target, SourceSearchItem best) async {
    if (SourceMatch.surfacePlausible(target, best)) return true;
    final s = _detail ?? widget.initial;
    final sid = s?.id ?? 0;
    if (sid <= 0) return false;
    if (++_bangumiLookups > 3) return false;
    try {
      final r = await BangumiApiHolder.api.searchSubjects(best.title, limit: 5)
          .timeout(const Duration(seconds: 10));
      final hit = r.items.take(3).any((x) => x.id == sid);
      if (hit) {
        kLog('[聚合] 候选「${best.title}」反查 Bangumi 命中本番（id=$sid），判定为同番异译名');
      }
      return hit;
    } catch (_) {
      return false; // 反查失败按不可信处理（宁缺勿滥）
    }
  }

  /// 聚合出结果后，把「扫到的最新集数」回写给追番检测。
  ///
  /// 不回写会误报：用户在详情页刷新看到第 25 集，后台快照还停在 24，
  /// 下一轮定时扫描拿 25 比 24，又亮一次红点——可用户早看过了。
  /// 回写后基线跟着走，红点只在**真的**出新集时才亮。
  ///
  /// 【v2.1.1】取**所有源**的最大集数，而不是只看当前生效源：
  /// 新番更新时常常只有个别源（如 DM84）有最新一集，只看当前源
  /// 会把基线记低，下一轮后台扫描又会误报一次红点。
  void _recordFollowLatest() {
    var max = 0.0;
    var maxSource = '';
    for (final a in _sources.values) {
      if (a.error != null || !a.bangumi.hasPlayableLine) continue;
      final v = _maxEpisodeSort(a.bangumi);
      if (v > max) {
        max = v;
        maxSource = a.source.name;
      }
    }
    // 【v2.1.3】并集选集的体检日志：一眼看出「有几集可播、每集来自谁」，
    // 排查「源更新了但点不了」时直接看这行。
    try {
      final grid = _buildEpisodeGrid();
      final playable = grid.where((g) => g.choices.isNotEmpty).length;
      final bySource = <String, int>{};
      for (final g in grid) {
        final b = g.best;
        if (b == null) continue;
        bySource[b.tag.source.name] = (bySource[b.tag.source.name] ?? 0) + 1;
      }
      kLog('[选集] 并集共 ${grid.length} 格：可播 $playable 格'
          '${grid.length > playable ? "（${grid.length - playable} 格所有源都没有）" : ""}'
          '，最优来源分布 $bySource');
    } catch (e) {
      kLog('[选集] 并集统计失败：$e');
    }
    if (max <= 0) return;
    final s = _detail ?? widget.initial;
    if (s == null) return;
    FollowUpdateService.instance.recordLatest(s.id, max, sourceName: maxSource);
  }

  /// 手动刷新单条线路（卡片上的刷新按钮）
  Future<void> _refreshSource(AggregatedSource agg) async {
    if (_refreshingSources.contains(agg.source.id)) return;
    final title = agg.access != null && agg.bangumi.title.isNotEmpty
        ? agg.bangumi.title
        : _sourceTitle.isNotEmpty ? _sourceTitle
        : ((_detail ?? widget.initial)?.displayName ?? '');
    if (title.isEmpty) return;
    await _runOneSource(agg.source, title, isManualRefresh: true);
  }

  /// 手动刷新全部线路（面板右上角「重试」）
  ///
  /// 【v2.1.16】改为复用 [_loadSources]：它已经带「手机端只探 24 条 + 快车道
  /// 5 条 + 分批 6 条」的节流策略。旧实现直接并发全部 86 条 active 源，
  /// 在手机上等于自废武功（瞬间打满连接数），也是「越刷新越慢」的来源。
  Future<void> _refreshAllSources() async {
    if (_sourceLoading) return;
    final s = _detail ?? widget.initial;
    if (s == null) return;
    kLog('[聚合] 用户点击「重新探测全部线路」');
    await _loadSources(s);
  }

  static String _stripBracket(String t) => t.replaceAll(RegExp(r'\s*\[[^\]]*\]\s*$'), '').trim();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      // 【v2.1.12】按设计稿：「开始观看」固定在右下角
      floatingActionButton: _loading ? null : _watchFab(),
      floatingActionButtonLocation: FloatingActionButtonLocation.endFloat,
      body: _loading
          ? useMobilePresentation
              ? _loadingDetail()
              : const Center(child: KLoadingMark(strokeWidth: 2))
          : CustomScrollView(
              slivers: [
                if (useMobilePresentation || useWindowsPresentation) _androidAppBar(),
                if (useMobilePresentation)
                  _androidPosterHeader()
                else if (useWindowsPresentation)
                  _windowsPosterHeader()
                else
                  _header(),
                if (_error != null) SliverToBoxAdapter(child: ErrorBar(message: _error!, onRetry: _load)),
                if (!useMobilePresentation) SliverToBoxAdapter(child: _favBar()),
                SliverToBoxAdapter(child: _tabBar()),
                if (_tab == 0) SliverToBoxAdapter(child: _infoTab()),
                if (_tab == 1)
                  SliverToBoxAdapter(
                    child: CommentsSection(
                      subjectId: (_detail ?? widget.initial)?.id ?? widget.subjectId,
                      active: _tab == 1,
                      hotTags: _reviewTags(),
                    ),
                  ),
                if (_tab == 2) _charTab(),
                if (_tab == 3) SliverToBoxAdapter(child: _relatedTab()),
                const SliverToBoxAdapter(child: SizedBox(height: 40)),
              ],
            ),
    );
  }

  SliverAppBar _androidAppBar() => const SliverAppBar(pinned: true);

  Widget _windowsPosterHeader() {
    final subject = _detail ?? _verifiedRating ?? widget.initial;
    if (subject == null) return const SliverToBoxAdapter();
    final theme = Theme.of(context);
    final coverWidth = (MediaQuery.sizeOf(context).width * .33).clamp(102.0, 188.0);
    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 8, 24, 20),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            KCover(
              url: subject.images.cover, width: coverWidth, height: coverWidth * 1.4,
              radius: 10, subjectId: subject.id,
            ),
            const SizedBox(width: 24),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(subject.displayName, style: theme.textTheme.headlineMedium?.copyWith(
                    fontSize: 34, fontWeight: FontWeight.w700,
                  )),
                  if (subject.name != subject.displayName)
                    Text(subject.name, style: theme.textTheme.bodyMedium),
                  const SizedBox(height: 12),
                  _ratingMetadata(subject, theme.colorScheme, showFavorite: false),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  double _androidCoverWidth(double width) =>
      (width * (useIosPresentation ? .42 : .46)).clamp(100.0, 174.0);

  Widget _loadingDetail() => CustomScrollView(
        slivers: [
          _androidAppBar(),
          if (widget.initial != null || _detail != null || _verifiedRating != null)
            _androidPosterHeader(),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(18, 12, 18, 30),
            sliver: SliverToBoxAdapter(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final width = _androidCoverWidth(constraints.maxWidth);
                  return Semantics(
                    label: '正在加载番剧详情',
                    child: KShimmer(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (widget.initial == null && _detail == null && _verifiedRating == null) ...[
                            KSkeletonBlock(width: constraints.maxWidth * .68, height: 26),
                            const SizedBox(height: 16),
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                KSkeletonBlock(width: width, height: width * 1.4, radius: 12),
                                const SizedBox(width: 16),
                                const Expanded(child: _MetaSkeleton()),
                              ],
                            ),
                            const SizedBox(height: 20),
                          ],
                          const KSkeletonBlock(width: 158, height: 14),
                          const SizedBox(height: 22),
                          for (final fraction in [1.0, .95, .66]) ...[
                            KSkeletonBlock(width: constraints.maxWidth * fraction, height: 11),
                            const SizedBox(height: 9),
                          ],
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ],
      );

  ImageProvider? _shownPoster;

  Widget _androidPosterHeader() {
    final subject = _detail ?? _verifiedRating ?? widget.initial;
    if (subject == null) return const SliverToBoxAdapter();
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 2, 18, 14),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final coverWidth = _androidCoverWidth(constraints.maxWidth);
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(subject.displayName, style: theme.textTheme.titleLarge?.copyWith(
                  fontSize: 24,
                  fontWeight: FontWeight.w800,
                )),
                if (subject.name.isNotEmpty && subject.displayName != subject.name)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(subject.name, style: theme.textTheme.bodySmall),
                  ),
                const SizedBox(height: 14),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    KCover(
                      url: subject.images.cover,
                      width: coverWidth,
                      height: coverWidth * 1.4,
                      radius: 12,
                      subjectId: subject.id,
                      onImageReady: useIosPresentation ? (image) => _shownPoster = image : null,
                    ),
                    const SizedBox(width: 16),
                    Expanded(child: _ratingMetadata(subject, colors)),
                  ],
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _ratingMetadata(Subject subject, ColorScheme colors, {bool showFavorite = true}) {
    final rating = _refreshExactRating ? _verifiedRating : (_scoreFresh ? _detail : null);
    final score = rating?.score ?? 0;
    final rank = rating?.rank ?? 0;
    final total = rating?.total ?? 0;
    final waiting = _refreshExactRating
        ? rating == null && (_ratingRefreshing || !_ratingUnavailable)
        : !_scoreFresh && _error == null;
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (subject.airDate.isNotEmpty) ...[
          _metaLabel('放送开始'),
          _metaValue(subject.airDate, colors,
              size: useWindowsPresentation ? 21 : (useIosPresentation ? 19 : 18)),
          const SizedBox(height: 9),
        ],
        if (score > 0) ...[
          _metaLabel(total > 0 ? '$total 人评分' : '评分'),
          Wrap(
            spacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _metaValue(score.toStringAsFixed(1), colors,
                  size: useWindowsPresentation ? 36 : (useIosPresentation ? 29 : 27)),
              _stars(score, colors),
            ],
          ),
        ] else if (waiting) ...[
          const KShimmer(child: KSkeletonBlock(width: 76, height: 23)),
        ] else
          Text(_ratingUnavailable ? '评分暂不可用' : '暂无评分', style: theme.textTheme.bodySmall),
        const SizedBox(height: 9),
        _metaLabel('Bangumi Ranked'),
        if (rank > 0)
          _metaValue('#$rank', colors,
              size: useWindowsPresentation ? 27 : (useIosPresentation ? 22 : 20))
        else if (waiting)
          const KShimmer(child: KSkeletonBlock(width: 55, height: 19))
        else
          Text(_ratingUnavailable ? '排名暂不可用' : '暂无排名', style: theme.textTheme.bodySmall),
        if (showFavorite) ...[
          const SizedBox(height: 10),
          _metaLabel('追番状态'),
          const SizedBox(height: 3),
          FavStatusBar(subject: subject, compact: true, liquidGlass: true),
        ],
      ],
    );
  }

  // ---- 顶部 ----
  /// 星级（5 颗，半星用 star_half）
  Widget _stars(double score, ColorScheme cs) {
    final full = score / 2;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < 5; i++)
          Icon(
            full >= i + 0.75
                ? Icons.star_rounded
                : (full >= i + 0.25
                    ? Icons.star_half_rounded
                    : Icons.star_border_rounded),
            size: 15,
            color: cs.primary,
          ),
      ],
    );
  }

  /// 头部信息的小标签（灰、小号）
  Widget _metaLabel(String text) => Text(
        text,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
            fontSize: useWindowsPresentation ? 13 : (useIosPresentation ? 12 : 11),
            color: Theme.of(context).colorScheme.onSurfaceVariant),
      );

  /// 头部信息的值（大号、强调色）
  Widget _metaValue(String text, ColorScheme cs, {double size = 16.5}) => Text(
        text,
        style: TextStyle(
            fontSize: size, height: 1.25, fontWeight: FontWeight.w700, color: cs.primary),
      );

  Widget _header() {
    final s = _detail ?? widget.initial;
    if (s == null) return const SliverToBoxAdapter(child: SizedBox.shrink());
    final cs = Theme.of(context).colorScheme;
    final cover = s.images.cover;
    return SliverAppBar(
      expandedHeight: 318,
      pinned: true,
      backgroundColor: cs.surface,
      flexibleSpace: FlexibleSpaceBar(
        collapseMode: CollapseMode.parallax,
        background: Stack(
          fit: StackFit.expand,
          children: [
            if (cover.isNotEmpty)
              Image(
                  // 【v1.6.0 移动端】头图按屏幕实际像素解码：手机上原来一律 800px 宽
                  // 解码，低性能机首屏要多吃几 MB 内存、滚动掉帧。
                  image: ResizeImage(
                    useMobilePresentation
                        ? CoverImage(cover, subjectId: s.id)
                        : NetworkImage(ImageProxy.candidates(cover, subjectId: s.id).first),
                    width: (MediaQuery.sizeOf(context).width *
                            MediaQuery.of(context).devicePixelRatio)
                        .clamp(240.0, 720.0)
                        .round(),
                  ),
                  fit: BoxFit.cover,
                  filterQuality: FilterQuality.medium,
                  errorBuilder: (_, __, ___) => const SizedBox.shrink()),
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [cs.surface.withValues(alpha: .35), cs.surface.withValues(alpha: .92), cs.surface],
                  stops: const [0, .72, 1],
                ),
              ),
            ),
            Positioned(
              left: 16,
              right: 16,
              bottom: 16,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  // ── 名字在封面**上面** ──
                  Text(
                    s.displayName,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleLarge?.copyWith(
                        fontSize: 21,
                        fontWeight: FontWeight.w800),
                  ),
                  if (s.name.isNotEmpty && s.displayName != s.name)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        s.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                            fontSize: 10.5,
                            letterSpacing: .2),
                      ),
                    ),
                  const SizedBox(height: 12),
                  // ── 大封面 + 右侧信息 ──
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      KCover(
                          url: cover,
                          width: 126,
                          height: 176,
                          radius: 11,
                          subjectId: s.id),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (s.airDate.isNotEmpty) ...[
                              _metaLabel('放送开始'),
                              _metaValue(s.airDate, cs),
                              const SizedBox(height: 12),
                            ],
                            if (!_scoreFresh)
                              Row(
                                children: [
                                  const SizedBox(
                                    width: 12,
                                    height: 12,
                                    child: KLoadingMark(
                                        strokeWidth: 1.6),
                                  ),
                                  const SizedBox(width: 8),
                                  Text('评分更新中…',
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodySmall),
                                ],
                              )
                            else
                            AnimatedBuilder(
                              animation: SubjectScores.instance,
                              builder: (context, _) {
                                final score = SubjectScores.instance
                                    .scoreOf(s.id, s.score);
                                final rank = SubjectScores.instance
                                    .rankOf(s.id, s.rank);
                                final total = SubjectScores.instance
                                    .totalOf(s.id, s.total);
                                return Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    _metaLabel('$total 人评分'),
                                    Row(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.center,
                                      children: [
                                        if (score > 0) ...[
                                          Text(
                                            score.toStringAsFixed(1),
                                            style: Theme.of(context)
                                                .textTheme
                                                .headlineSmall
                                                ?.copyWith(
                                                    fontWeight: FontWeight.w800,
                                                    color: cs.primary,
                                                    height: 1.1),
                                          ),
                                          const SizedBox(width: 8),
                                          _stars(score, cs),
                                        ] else
                                          Text('暂无评分',
                                              style: Theme.of(context)
                                                  .textTheme
                                                  .bodySmall),
                                      ],
                                    ),
                                    if (rank > 0) ...[
                                      const SizedBox(height: 10),
                                      _metaLabel('Bangumi Ranked'),
                                      _metaValue('#$rank', cs),
                                    ],
                                  ],
                                );
                              },
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  List<String> _reviewTags() {
    final counts = _detail?.tagCounts ?? const <String,int>{};
    final labels = <String>{...counts.keys, ...?_detail?.tags, ...?widget.initial?.tags}.toList();
    if (counts.isNotEmpty) {
      labels.sort((a,b)=>(counts[b]??0).compareTo(counts[a]??0));
    }
    return labels;
  }

  Widget _tabBar() {
    // 【v2.1.18】用户要求：吐槽紧跟在简介之后（简介 → 吐槽 → 角色 → 相关）
    const tabs = ['简介', '吐槽', '角色', '相关'];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 4),
      child: SizedBox(
        height: 38,
        child: Row(
          children: [
            for (int i = 0; i < tabs.length; i++)
              Padding(
                padding: const EdgeInsets.only(right: 20),
                child: InkWell(
                  borderRadius: BorderRadius.circular(6),
                  onTap: () => setState(() => _tab = i),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      Text(
                        tabs[i],
                        style: TextStyle(
                          fontFamily: K.monoFamily, fontFamilyFallback: K.monoFallback,
                          fontSize: 13,
                          letterSpacing: 1,
                          fontWeight: _tab == i ? FontWeight.w700 : FontWeight.w400,
                          color: _tab == i ? K.accent : Theme.of(context).colorScheme.onSurface.withValues(alpha: .55),
                        ),
                      ),
                      const SizedBox(height: 5),
                      AnimatedContainer(
                        duration: const Duration(milliseconds: 160),
                        height: 2,
                        width: _tab == i ? 22 : 0,
                        color: K.accent,
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  // ---- 剧集 tab ----
  List<Widget> _episodeSlivers() {
    // 【v2.1.12】按用户要求简化：不再展示「播放资源」与「剧集列表」，
    // 只保留收藏栏 + 一个「开始观看」入口。
    // 线路选择放进点开后的面板（Kazumi 同款 tab），不再占详情页空间。
    // 追番状态已上移到头部下方，这里不再重复
    return const <Widget>[];
  }

  /// 右下角固定的「开始观看」（设计稿要求）
  ///
  /// 【v2.1.16】其**右上方**新增「重试加载」小按钮（用户要求）：
  /// 只在线路还在探测 / 一条可用线路都没有时出现 —— 有可用线路时
  /// 不需要它占位置（面板里另有一个常驻重试）。
  Widget _watchFab() {
    final needRetry = _sourceLoading || _playableSources.isEmpty;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (needRetry) ...[
          SizedBox(
            width: 40,
            height: 40,
            child: FloatingActionButton(
              heroTag: 'retry-sources',
              mini: true,
              elevation: 2,
              onPressed: _sourceLoading ? null : () => _refreshAllSources(),
              tooltip: _sourceLoading
                  ? '正在探测线路 $_sourceDone/$_sourcePlanned'
                  : '重试加载线路',
              backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
              foregroundColor: Theme.of(context).colorScheme.onSurface,
              child: _sourceLoading
                  ? Padding(
                      padding: const EdgeInsets.all(9),
                      child: KLoadingMark(
                          strokeWidth: 1.8,
                          color: Theme.of(context).colorScheme.onSurface),
                    )
                  : const Icon(Icons.refresh_rounded, size: 20),
            ),
          ),
          const SizedBox(height: 10),
        ],
        FloatingActionButton.extended(
          heroTag: 'watch',
          onPressed: _showPlaySourcesSheet,
          icon: const Icon(Icons.play_arrow_rounded, size: 26),
          label: Text(
              _sourceLoading && _playableSources.isEmpty
                  ? '探测线路 $_sourceDone/$_sourcePlanned'
                  : '开始观看',
              style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700)),
        ),
      ],
    );
  }

  /// 唯一的播放入口：开始观看（无可用源时直接打开线路面板）
  Widget _watchCta() {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    AggregatedSource? agg = _currentSource;
    if (agg == null || agg.error != null || !agg.bangumi.hasPlayableLine) {
      for (final g in _sortedSources) {
        if (g.error == null && g.bangumi.hasPlayableLine) {
          agg = g;
          break;
        }
      }
    }
    final ready = agg != null;
    final first = _episodes.isNotEmpty ? _episodes.first.sortLabel : '';

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
      child: Row(
        children: [
          Expanded(
            child: SizedBox(
              height: 50,
              child: FilledButton.icon(
                onPressed: ready
                    ? () => _startWatching(agg!)
                    : () => _showPlaySourcesSheet(),
                icon: const Icon(Icons.play_arrow_rounded, size: 26),
                label: Text(
                  ready
                      ? (first.isEmpty ? '开始观看' : '开始观看 · 第 $first 集')
                      : '开始观看',
                  style: const TextStyle(
                      fontSize: 16, fontWeight: FontWeight.w700),
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          SizedBox(
            height: 50,
            child: OutlinedButton(
              onPressed: _showPlaySourcesSheet,
              style: OutlinedButton.styleFrom(
                foregroundColor: cs.onSurface,
                side: BorderSide(color: cs.outlineVariant),
                padding: const EdgeInsets.symmetric(horizontal: 14),
              ),
              child: const Text('线路', style: TextStyle(fontSize: 14)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _favBar() {
    final s = _detail ?? widget.initial;
    if (s == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 【v2.1.12】按用户要求：不再平铺五个按钮，只留一个「追番状态」入口
          Row(
            children: [
              Text('追番状态',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      fontSize: 10.5, letterSpacing: 1.2)),
              const SizedBox(width: 10),
              FavStatusBar(subject: s, compact: true, liquidGlass: true),
            ],
          ),
        ],
      ),
    );
  }

  /// 「播放资源」区：一个「开始观看」主按钮 + 各源卡片。
  ///
  /// 【v1.9.2 · 对齐 Kazumi 的「开始观看 → 播放来源」流程】
  /// Kazumi 是：详情页点「开始观看」→ 弹出来源面板（列出每个源 + 它的搜索结果）
  /// → 点某条结果 → 进入播放页，播放页顶部显示番剧名，下面可选「播放线路1/2…」。
  ///
  /// 这里把同样的流程做出来，但**保留 K酱 原有的并发预取优势**：
  /// 各源在你还在看详情页时就已经搜好了（`_sources` 缓存），
  /// 所以「开始观看」面板是**打开即出结果**，不像 Kazumi 还要现场检索。
  Widget _sourceSection() {
    final cs = Theme.of(context).colorScheme;
    final playable = _playableSources;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(right: 8),
          child: Row(
            children: [
              Expanded(child: K.sectionLabel('播放资源', cs.onSurface)),
              // 手动刷新全部线路（对齐 Kazumi 顶栏刷新的体验）
              IconButton(
                onPressed: _sourceLoading ? null : _refreshAllSources,
                icon: _sourceLoading
                    ? const SizedBox(
                        width: 14, height: 14, child: KLoadingMark(strokeWidth: 1.6))
                    : const Icon(Icons.refresh, size: 17),
                tooltip: '刷新全部线路',
                visualDensity: VisualDensity.compact,
                color: cs.onSurface.withValues(alpha: .65),
              ),
            ],
          ),
        ),
        if (_sources.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Column(
              children: [
                for (final agg in _sources.values) _sourceCard(agg),
              ],
            ),
          ),
        if (_sourceLoading)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Row(
              children: [
                SizedBox(width: 14, height: 14, child: KLoadingMark(strokeWidth: 1.6)),
                SizedBox(width: 10),
                Text('正在聚合播放源…', style: TextStyle(fontSize: 12.5)),
              ],
            ),
          )
        else if (_sources.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(
              _sourceTried ? '暂无可用播放源' : '等待加载',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        // ── 开始观看 / 播放来源 主按钮 ──
        if (playable.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 2),
            child: Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: () => _startWatching(playable.first),
                    icon: const Icon(Icons.play_arrow_rounded, size: 20),
                    label: Text(
                      _episodes.isEmpty ? '开始观看' : '开始观看 · 第 ${_episodes.first.sortLabel} 集',
                      style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                    ),
                    style: FilledButton.styleFrom(
                      backgroundColor: K.accent,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(K.radiusSm)),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: () => _showPlaySourcesSheet(),
                  icon: const Icon(Icons.list_alt_rounded, size: 18),
                  label: Text('播放来源 (${playable.length})',
                      style: const TextStyle(fontSize: 12.5)),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(K.radiusSm)),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  /// 【v2.1.17】线路排序：**有效且集数多**的排前面。
  ///
  /// 用户反馈「线路排序有误」：旧实现按固定 priorityOrder / 健康分排，
  /// 结果一条只收录 2 集的源排在收录 25 集的前面 —— 用户点开就发现没几集。
  ///
  /// 现在的比较顺序：
  ///   ① 可用（无错误且有可播线路）优先；
  ///   ② 集数多的优先（这是用户最直观的「这条线路全不全」）；
  ///   ③ 播放线路条数多的优先（可切换的余量）；
  ///   ④ 健康分/延迟（SourceHealth），最后按名字稳定排序。
  int _sourceCompare(AggregatedSource a, AggregatedSource b) {
    final oa = _usable(a) ? 0 : (a.access != null ? 1 : 2);
    final ob = _usable(b) ? 0 : (b.access != null ? 1 : 2);
    if (oa != ob) return oa - ob;
    final ea = a.bangumi.episodes.length;
    final eb = b.bangumi.episodes.length;
    if (ea != eb) return eb - ea;
    // 【v2.2.2 · 用户要求】集数并列时按显式优先级：
    //   moonci 第一、DM84 最后；anime7 / akianime 排在 DM84 之前。
    final pa = SourceHealth.priorityRank(a.source.name);
    final pb = SourceHealth.priorityRank(b.source.name);
    if (pa != pb) return pa.compareTo(pb);
    final la = _lineCountOf(a);
    final lb = _lineCountOf(b);
    if (la != lb) return lb - la;
    final sa = SourceHealth.sortScore(a.source.name);
    final sb = SourceHealth.sortScore(b.source.name);
    if (sa != sb) return sa.compareTo(sb);
    return a.source.name.compareTo(b.source.name);
  }

  List<AggregatedSource> get _sortedSources =>
      _sources.values.toList()..sort(_sourceCompare);

  List<AggregatedSource> get _sourceMenuGroups => useMobilePresentation
      ? orderPlaybackSources(
          _sources.values,
          (group) => group.source.name,
          ready: _usable,
          needsAccess: (group) => group.access != null,
          episodeCount: (group) => group.bangumi.playableEpisodeCount,
          mp4: (group) => isMp4PlaybackSource(group.source.name, [
            for (final episode in group.bangumi.episodes) episode.pageUrl,
            for (final road in group.bangumi.roads)
              for (final episode in road.episodes) episode.pageUrl,
          ]),
        )
      : _sortedSources;

  /// 可播放的源（有线路且有剧集）
  List<AggregatedSource> get _playableSources {
    final list = _sourceMenuGroups
        .where(_usable)
        .toList();
    // 用户选中的源排最前，方便「开始观看」直接用它的默认剧集
    final sel = _selectedSourceId;
    if (sel.isNotEmpty) {
      list.sort((a, b) {
        if (a.source.id == sel) return -1;
        if (b.source.id == sel) return 1;
        return 0;
      });
    }
    return list;
  }

  /// 「开始观看」：用当前选中源（或第一条可用源）的第一集起播
  Future<void> _startWatching(AggregatedSource agg) async {
    final s = _detail ?? widget.initial;
    final hit = _firstPlayableOf(agg);
    if (hit == null) {
      _showPlaySourcesSheet();
      return;
    }
    // 优先用 Bangumi 的集号/集名（收藏与进度记录以 Bangumi 为准）
    Episode? bgm;
    for (final e in _episodes) {
      if (e.sort == hit.episode.sort) {
        bgm = e;
        break;
      }
    }
    await _playFromSource(agg, hit.episode, s,
        bgmEpisode: bgm, lineIndex: hit.lineIndex);
  }

  /// 某个源的第一条可播线路的第一集
  static ({SourceEpisode episode, int lineIndex})? _firstPlayableOf(
      AggregatedSource agg) {
    final roads = agg.bangumi.roads.where((r) => r.episodes.isNotEmpty).toList();
    if (roads.isNotEmpty) {
      return _automaticRoad(roads, roads.first.episodes.first, 0);
    }
    if (agg.bangumi.episodes.isNotEmpty) {
      return (episode: agg.bangumi.episodes.first, lineIndex: 0);
    }
    return null;
  }

  /// 每个源的线路数
  static int _lineCountOf(AggregatedSource agg) =>
      agg.bangumi.roads.where((r) => r.episodes.isNotEmpty).length;

  /// 【对齐 Kazumi `_SourceSheetView`】播放来源面板。
  ///
  /// 结构：顶部「播放来源」标题 + 概况；下面每个源一组
  /// （源名 + 状态 + 展开箭头），展开后列出该源的搜索结果（番剧条目），
  /// 点条目即进入播放页。默认展开第一个有结果的源。
  Future<void> _showPlaySourcesSheet() async {
    // 【v2.1.16 · 修「点开始观看要等很久」】
    //
    // 旧实现：聚合没跑完就**await 整轮聚合**（手机端 24 条源、每条最多 15s，
    // 最坏 20+ 秒），期间只弹一个 2 秒的 SnackBar —— 用户以为卡死。
    //
    // 现在：不等。面板立刻打开，内部按 revision 增量刷新，
    // 线路一条条出现；右上角常驻「重试」按钮可随时重来。
    if (!_sourceTried) {
      final s = _detail ?? widget.initial;
      if (s != null) unawaited(_loadSources(s));
    }
    // 默认展开面板里排序第一的可播源；无可用源时优先展开需验证的源。
    final groups = _sourceMenuGroups;
    final firstOk =
        groups.where((g) => g.error == null && g.bangumi.hasPlayableLine).toList();
    final firstAccess = groups.where((g) => g.access != null).toList();
    final autoExpand = firstOk.isNotEmpty
        ? firstOk.first.source.id
        : (firstAccess.isNotEmpty ? firstAccess.first.source.id : null);

    if (!mounted) return;
    await showModalBottomSheet(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surface,
      isScrollControlled: true,
      showDragHandle: true,
      constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.82),
      builder: (ctx) => _PlaySourcesSheet(
        subject: _detail ?? widget.initial,
        groupsOf: () => _sourceMenuGroups,
        revision: _sourcesRevision,
        loadingOf: () => _sourceLoading,
        progressOf: () => (done: _sourceDone, planned: _sourcePlanned),
        autoExpandId: autoExpand,
        refreshing: (agg) => _refreshingSources.contains(agg.source.id),
        lineCountOf: _lineCountOf,
        onPick: (agg, hit) {
          Navigator.pop(ctx);
          _startFromPick(agg, hit);
        },
        onRetry: (agg) {
          _refreshSource(agg);
        },
        onRetryAll: () {
          unawaited(_refreshAllSources());
        },
      ),
    );
  }

  Future<void> _startFromPick(
      AggregatedSource agg, ({SourceEpisode episode, int lineIndex}) hit) async {
    final s = _detail ?? widget.initial;
    Episode? bgm;
    for (final e in _episodes) {
      if (e.sort == hit.episode.sort) {
        bgm = e;
        break;
      }
    }
    await _playFromSource(agg, hit.episode, s,
        bgmEpisode: bgm, lineIndex: hit.lineIndex);
  }

  Widget _sourceCard(AggregatedSource agg) {
    final cs = Theme.of(context).colorScheme;
    final ok = agg.error == null && agg.bangumi.hasPlayableLine;
    final selected = ok && _currentSource?.source.id == agg.source.id;
    final lines = _lineCountOf(agg);
    final eps = agg.bangumi.episodes.length;
    return GestureDetector(
      // 可用源点击即选中为「当前线路」，剧集列表跟随切换；
      // 不可用源点击 = 手动刷新（很多「不可用」是站点抽风，刷新即恢复）
      onTap: ok
          ? () => setState(() => _selectedSourceId = agg.source.id)
          : () => _refreshSource(agg),
      child: Container(
        margin: const EdgeInsets.only(bottom: 9),
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
        decoration: BoxDecoration(
          border: Border.all(
              color: selected
                  ? K.accent
                  : (ok ? K.accent.withValues(alpha: .3) : cs.outlineVariant),
              width: selected ? 1.4 : .9),
          borderRadius: BorderRadius.circular(K.radiusSm),
          color: selected ? K.accent.withValues(alpha: .08) : (ok ? K.accent.withValues(alpha: .04) : null),
        ),
        child: Row(
          children: [
            Icon(
              selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
              size: 16,
              color: selected ? K.accent : (ok ? cs.onSurface.withValues(alpha: .4) : cs.outline),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(agg.source.name,
                            style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                      ),
                      if (selected) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                          decoration: BoxDecoration(
                            color: K.accent,
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: const Text('当前线路',
                              style: TextStyle(fontSize: 9, color: Colors.white, height: 1.3)),
                        ),
                      ] else if (agg.access != null) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                          decoration: BoxDecoration(
                            color: const Color(0xFFF5A623).withValues(alpha: .16),
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(
                              color: const Color(0xFFF5A623).withValues(alpha: .55),
                              width: .8,
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 5,
                                height: 5,
                                decoration: const BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: Color(0xFFF5A623),
                                ),
                              ),
                              const SizedBox(width: 4),
                              Text(
                                agg.access!.action == SiteAction.signIn ? '需登录' : '需验证',
                                style: TextStyle(
                                  fontSize: 9.5,
                                  fontWeight: FontWeight.w600,
                                  color: Theme.of(context).brightness == Brightness.dark
                                      ? const Color(0xFFFFCA58)
                                      : const Color(0xFFAD6200),
                                  height: 1.3,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    ok
                        ? '${lines > 1 ? "$lines 条播放线路 · " : ""}收录 $eps 集 · ${agg.bangumi.title}'
                        : (agg.error ?? ''),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(fontSize: 11.5),
                  ),
                ],
              ),
            ),
            // 【v1.5.0】单线路手动刷新：初始「不可用」的线路很多是站点抽风，
            // 点一下即可恢复（Kazumi 同款体验）；可用线路也可刷新取最新分集。
            if (_refreshingSources.contains(agg.source.id))
              const SizedBox(
                width: 22,
                height: 22,
                child: Padding(
                  padding: EdgeInsets.all(3),
                  child: KLoadingMark(strokeWidth: 1.6),
                ),
              )
            else
              IconButton(
                onPressed: () => _refreshSource(agg),
                icon: const Icon(Icons.refresh, size: 16),
                tooltip: '刷新该线路',
                visualDensity: VisualDensity.compact,
                color: cs.onSurface.withValues(alpha: .55),
              ),
            if (ok)
              Text('共 ${agg.bangumi.episodes.length} 集', style: Theme.of(context).textTheme.labelSmall?.copyWith(fontSize: 10.5))
            else
              Text('不可用', style: Theme.of(context).textTheme.labelSmall?.copyWith(fontSize: 10.5)),
          ],
        ),
      ),
    );
  }

  Widget _episodeGrid() {
    // 【v2.1.3 · 对齐 Kazumi 的「源原生分集」模型】
    //
    // 旧实现：格子只渲染 Bangumi 分集，再拿「当前选中的源」去逐集匹配 ——
    // 源没收到第 3 集时第 3 格就是「?」，用户以为软件没更新（实测 FQDM 等）。
    // Kazumi 的做法是：分集列表 = 源自己的列表，源有几集就显示几集、全部可点，
    // 用户不用理解「源」是什么。
    //
    // 现在把两者合起来：
    //   格子 = Bangumi 分集 ∪ 各源实际收录的集（并集）；
    //   每格只要能**从任意一条源**找到该集 → 可点，点击时自动挑最优源；
    //   全部源都没有 → 才显示「?」。
    final grid = _buildEpisodeGrid();
    if (grid.isEmpty) {
      return const SliverToBoxAdapter(
        child: EmptyHint(
            icon: Icons.playlist_remove,
            title: '暂无剧集信息',
            sub: 'Bangumi 与播放源都未提供分集'),
      );
    }

    final s = _detail ?? widget.initial;
    final multiSource =
        grid.any((g) => g.choices.length > 1) || _sources.length > 1;

    return SliverToBoxAdapter(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                  child: K.sectionLabel(
                      '剧集列表', Theme.of(context).colorScheme.onSurface)),
              if (multiSource)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Text(
                    '共 ${grid.length} 集 · 自动选源',
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                        fontSize: 10.5,
                        color: K.accent.withValues(alpha: .85)),
                  ),
                ),
            ],
          ),
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            padding: const EdgeInsets.symmetric(horizontal: 16),
            gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 78,
              childAspectRatio: 2.2,
              mainAxisSpacing: 8,
              crossAxisSpacing: 8,
            ),
            itemCount: grid.length,
            itemBuilder: (_, i) {
              final g = grid[i];
              final watched =
                  s != null && Store.progress.isWatched(s.id, g.label);
              return AnimatedBuilder(
                animation: Store.progress,
                builder: (context, _) => _epTile(g, watched, s),
              );
            },
          ),
        ],
      ),
    );
  }

  /// 判断一个聚合源是否可用于选集/播放
  static bool _usable(AggregatedSource a) =>
      a.error == null && a.bangumi.hasPlayableLine;

  /// 构建「并集」分集格子（Bangumi 集 ∪ 源集）
  ///
  /// 算法本体在 `lib/api/episode_union.dart`（纯 Dart）：
  /// 详情页与 `tool/verify_new_episode.dart` 共用同一份实现，
  /// 验证工具跑的就是本页正在跑的代码。
  List<UnionTile<AggregatedSource>> _buildEpisodeGrid() {
    final sources = <(UnionSource, AggregatedSource)>[];
    for (final agg in _sources.values) {
      if (!_usable(agg)) continue;
      sources.add((
        UnionSource(
          id: agg.source.id,
          name: agg.source.name,
          directPlay: agg.source.rule.isDirectPlay,
          latencyMs: SourceClassifier.classify(agg.source.rule).latencyMs,
          roads: [
            for (final r in agg.bangumi.roads)
              if (r.episodes.isNotEmpty) r.episodes,
          ],
          episodes: agg.bangumi.episodes,
        ),
        agg,
      ));
    }
    return buildEpisodeUnion<AggregatedSource>(
      bgmEpisodes: _episodes,
      sources: sources,
      hints: UnionRankHints(
        selectedSourceId: _selectedSourceId,
        currentSourceId: _currentSource?.source.id ?? '',
      ),
    );
  }

  /// 找「当前集之后/之前可播的下一集（可跨源）」——播放页自动连播用。
  ///
  /// 返回可以直接开播的目标；没有任何源有下一集时返回 null。
  ({AggregatedSource agg, SourceEpisode ep, int lineIndex, Episode? bgm})?
      _resolveAdjacentEpisode(double fromSort, int delta) {
    final grid = _buildEpisodeGrid();
    final target = fromSort.round();
    var idx = grid.indexWhere((g) => g.key == target);
    if (idx < 0) {
      // 当前源用了全局集号（如第二季从第 13 集起）：按绝对话数定位
      idx = grid.indexWhere((g) =>
          g.bgm?.ep == target ||
          g.choices.any((c) => c.ep.sort == target));
    }
    if (idx < 0) return null;
    final next = idx + delta;
    if (next < 0 || next >= grid.length) return null;
    final g = grid[next];
    final pick = g.best;
    if (pick == null) return null;
    return (agg: pick.tag, ep: pick.ep, lineIndex: pick.lineIndex, bgm: g.bgm);
  }

  /// 在选中源的**任意线路**里找这一集；返回剧集 + 线路序号。
  ///
  /// 相比旧版只扫合并列表，这里会优先返回「线路序号」，让播放页能直接
  /// 落到正确的播放线路上（而不是永远从线路1 开始）。
  ///
  /// 【v2.1.3】改用「并集格子」，本方法不再被格子调用（并集候选已在
  /// 构建时算好每集的候选源），保留给播放页换源等其它调用点。

  Widget _epTile(UnionTile<AggregatedSource> g, bool watched, Subject? s) {
    final cs = Theme.of(context).colorScheme;
    final pick = g.best;
    final cur = _currentSource;
    final label = g.labelText;
    // 两个「不打扰」的信息：
    //  · 这集由别的源提供（不是当前源）→ 小字标出来源，用户不用疑惑为什么能点；
    //  · 都拿不到 → 右下角「?」，点了给出解释。
    final autoFrom =
        (pick != null && cur != null && pick.tag.source.id != cur.source.id)
            ? pick.tag.source.name
            : '';
    final sub = autoFrom.isNotEmpty
        ? '来自 $autoFrom'
        : (pick?.ep.title.trim() ?? '');
    return GestureDetector(
      onTap: () {
        if (pick != null) {
          _playFromSource(pick.tag, pick.ep, s,
              bgmEpisode: g.bgm, lineIndex: pick.lineIndex);
        } else {
          _showNoSourceDialog(g);
        }
      },
      child: Container(
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: watched ? K.accent.withValues(alpha: .1) : Colors.transparent,
          border: Border.all(color: watched ? K.accent.withValues(alpha: .45) : cs.outlineVariant, width: .9),
          borderRadius: BorderRadius.circular(K.radiusSm),
        ),
        child: Stack(
          children: [
            Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      fontFamily: K.monoFamily, fontFamilyFallback: K.monoFallback,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: watched ? K.accent : cs.onSurface,
                    ),
                  ),
                  // 源站自己的集名（很多番和 Bangumi 的集号对不上，显示出来才不会点错）；
                  // 这集来自其他源时换成「来自 X」——比集名更重要的信息
                  if (sub.isNotEmpty && sub != label)
                    Padding(
                      padding: const EdgeInsets.only(top: 1, left: 3, right: 3),
                      child: Text(
                        sub,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            fontSize: 8.5,
                            height: 1.1,
                            color: autoFrom.isNotEmpty
                                ? K.accent.withValues(alpha: .8)
                                : cs.onSurface.withValues(alpha: .5)),
                      ),
                    ),
                ],
              ),
            ),
            if (watched)
              Positioned(
                right: 4,
                top: 4,
                child: Icon(Icons.check_circle, size: 11, color: K.accent),
              ),
            // 所有源都没有这一集 → 明确标出来，而不是点了才弹窗
            if (pick == null)
              Positioned(
                right: 4,
                bottom: 3,
                child: Icon(Icons.help_outline, size: 10, color: cs.outline),
              ),
          ],
        ),
      ),
    );
  }

  void _showNoSourceDialog(UnionTile<AggregatedSource> g) {
    final ep = g.bgm;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('第 ${g.labelText} 集'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text((ep?.displayName.isNotEmpty ?? false) ? ep!.displayName : g.title,
                style: const TextStyle(fontSize: 14)),
            if ((ep?.airdate ?? '').isNotEmpty) ...[
              const SizedBox(height: 6),
              Text('放送日期：${ep!.airdate}', style: Theme.of(ctx).textTheme.bodySmall),
            ],
            const SizedBox(height: 12),
            Text('所有已启用的播放源都还没有这一集。新番刚更新后源站可能延迟收录，'
                '稍等片刻再进入本页即会重新检测；也可到「设置 → 播放源」启用更多源。',
                style: Theme.of(ctx).textTheme.bodySmall?.copyWith(height: 1.6)),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
          if (ep != null)
            FilledButton(
              onPressed: () {
                Navigator.pop(ctx);
                if (_detail != null) Store.progress.markWatched(_detail!, ep.sort, epId: ep.id);
              },
              child: const Text('标记已看'),
            ),
        ],
      ),
    );
  }

  /// 播放某一集的某个源。
  ///
  /// 【v1.9.2 · 对齐 Kazumi 的线路模型】
  /// 传入 [lineIndex] 指定「进入哪一个播放线路」（0 = 线路1）。
  /// 旧实现只把 `bangumi.episodes`（各线路合并去重后的总列表）交给播放页，
  /// 于是播放页里根本没有「播放线路1 / 线路2」可选 —— 而站点其实提供了多条。
  /// 现在把该源**每条线路各自的剧集**一起传过去，播放页据此做线路切换。
  Future<void> _playFromSource(
    AggregatedSource agg,
    SourceEpisode se,
    Subject? s, {
    Episode? bgmEpisode,
    int lineIndex = 0,
  }) async {
    final route = _playerRoute(agg, se, s,
        bgmEpisode: bgmEpisode, lineIndex: lineIndex);
    if (route == null) return;
    await Navigator.of(context).push(route);
  }

  /// 【v2.1.3】播放页的跨源续播回调（见 [PlayerPage.crossEpisode]）。
  ///
  /// 当前源没有「下一集」时，从**所有源**里找紧邻的一集，用 pushReplacement
  /// 直接换一个新的播放页（承载新源的线路/备选数据），用户看到的是「播完了
  /// 自动接着播下一集」，不需要知道背后换了源。
  Future<bool> _crossEpisodeJump(double fromSort, int delta) async {
    if (!mounted) return false;
    final t = _resolveAdjacentEpisode(fromSort, delta);
    if (t == null) return false;
    final route = _playerRoute(t.agg, t.ep, _detail ?? widget.initial,
        bgmEpisode: t.bgm, lineIndex: t.lineIndex);
    if (route == null) return false;
    kLog('[选集] 跨源续播 → ${t.agg.source.name} 第 ${t.ep.sort} 集'
        '（本集来自第 $fromSort 集之后）');
    Navigator.of(context).pushReplacement(route);
    return true;
  }

  /// 构造播放页路由（含换源备选与线路数据）
  MaterialPageRoute<void>? _playerRoute(
    AggregatedSource agg,
    SourceEpisode se,
    Subject? s, {
    Episode? bgmEpisode,
    int lineIndex = 0,
  }) {
    final subject = s ?? widget.initial;
    if (subject == null) return null;
    final ep = bgmEpisode;

    // 构造「换线路」候选：同一集在其他可用源上的地址
    // 【Kazumi 对齐】直链源排最前：Windows 上 jx 源无法内置解析，
    // 自动切换时应优先落到能直接播的源。
    final others = _sources.values
        .where((o) =>
            o.source.id != agg.source.id &&
            o.error == null &&
            o.bangumi.hasPlayableLine)
        .toList();
    others.sort((a, b) {
      final ad = a.source.rule.isDirectPlay ? 0 : 1;
      final bd = b.source.rule.isDirectPlay ? 0 : 1;
      return ad.compareTo(bd);
    });
    List<PlayerAlternative> alternativesFor(
      Iterable<AggregatedSource> sources,
      double sort, {
      int? absolute,
      bool includeOtherEpisodes = false,
    }) {
      final result = <PlayerAlternative>[];
      for (final source in sources) {
        final hit = _matchInAnyLine(source, sort, absolute: absolute);
        if (hit == null && !includeOtherEpisodes) continue;
        final lines = _episodeAwareSources ? _playerLinesOf(source) : <PlayerLine>[];
        final first = hit == null ? lines.firstOrNull?.episodes.firstOrNull : null;
        if (hit == null && first == null) continue;
        result.add(PlayerAlternative(
          sourceName: source.source.name,
          rule: source.source.rule,
          pageUrl: hit?.episode.pageUrl ?? first!.pageUrl,
          episodeTitle: hit?.episode.title ?? first!.title,
          episodeSort: hit == null
              ? first!.sort.toDouble()
              : _episodeAwareSources ? sort : hit.episode.sort.toDouble(),
          lineIndex: hit?.lineIndex ?? 0,
          lines: lines,
        ));
      }
      return result;
    }
    final initialSort = se.sort.toDouble();
    final entry = widget.resumeEntry;
    final resume = entry != null &&
        ((ep != null && ep.id == entry.epId) || initialSort == entry.epSort)
        ? entry : null;
    final alts = alternativesFor(others, initialSort, absolute: ep?.ep);

    return MaterialPageRoute(
      builder: (_) => PlayerPage(
        subject: subject,
        poster: _shownPoster,
        rule: agg.source.rule,
        pageUrl: se.pageUrl,
        episodeTitle: se.title,
        episodeSort: se.sort.toDouble(),
        episodeId: ep?.id ?? 0,
        episodeDesc: ep?.displayName ?? '',
        bangumiEpisodes: _episodeMetadata,
        startLineIndex: lineIndex,
        startPositionMs: resume?.positionMs ?? 0,
        startDurationMs: resume?.durationMs ?? 0,
        alternatives: alts,
        sourceUpdates: useMobilePresentation ? _sourcesRevision : null,
        alternativesForEpisode: _episodeAwareSources
            ? (sort) => alternativesFor(
                useMobilePresentation
                    ? _sources.values.where(_usable)
                    : [agg, ...others],
                sort,
                absolute: sort == initialSort ? ep?.ep : null,
                includeOtherEpisodes: useMobilePresentation,
              )
            : null,
        lines: _playerLinesOf(agg),
        // 【v2.1.12】把源的分集也带过去：播放页竖屏选集条要用
        episodes: [
          for (final e in agg.bangumi.episodes)
            PlayerEpisodeOption.fromSource(e),
        ],
        crossEpisode: _crossEpisodeJump,
      ),
    );
  }

  /// 把某个聚合源的线路转成播放页用的模型
  static List<PlayerLine> _playerLinesOf(AggregatedSource agg) {
    final roads = agg.bangumi.roads.indexed
        .where((entry) => entry.$2.episodes.isNotEmpty).toList();
    if (roads.isEmpty) {
      if (agg.bangumi.episodes.isEmpty) return const [];
      return [
        PlayerLine(
          name: '播放线路1',
          offlineLabel: '默认线路',
          episodes: [
            for (final e in agg.bangumi.episodes)
              PlayerEpisodeOption.fromSource(e),
          ],
        )
      ];
    }
    return [
      for (var i = 0; i < roads.length; i++)
        PlayerLine(
          name: roads[i].$2.name.trim().isEmpty
              ? '播放线路${i + 1}'
              : roads[i].$2.name,
          offlineLabel: PlayerLine.downloadLabel(roads[i].$1, roads[i].$2.name),
          episodes: [
            for (final e in roads[i].$2.episodes)
              PlayerEpisodeOption.fromSource(e),
          ],
        ),
    ];
  }

  static ({SourceEpisode episode, int lineIndex}) _automaticRoad(
      List<SourceRoad> roads, SourceEpisode first, int index) {
    if (useMobilePresentation && roads.length > 1 && isSefunEpisode(first.pageUrl)) {
      for (var i = 0; i < roads.length; i++) {
        if (i == index) continue;
        for (final ep in roads[i].episodes) {
          if (ep.sort == first.sort &&
              SefunEpisodePlan.preferForAutoStart(first.pageUrl, ep.pageUrl)) {
            return (episode: ep, lineIndex: i);
          }
        }
      }
    }
    return (episode: first, lineIndex: index);
  }

  /// 在某个源的**任意线路**里找指定集数（换源时用；顺带记住是第几条线路）
  ///
  /// 【v2.1.2】支持多候选集号：先按 Bangumi 的 `sort`（本季内编号）匹配，
  /// 再按 `ep`（绝对话数）兜底 —— 有些源用全局编号（第二季从第 13 集起），
  /// 只匹配 sort 会整季对不上。
  static ({SourceEpisode episode, int lineIndex})? _matchInAnyLine(
      AggregatedSource agg, double sort, {int? absolute}) {
    final targets = <int>{sort.round()};
    if (absolute != null && absolute > 0) targets.add(absolute);
    final roads = agg.bangumi.roads.where((r) => r.episodes.isNotEmpty).toList();
    for (final target in targets) {
      if (roads.isNotEmpty) {
        for (var i = 0; i < roads.length; i++) {
          for (final e in roads[i].episodes) {
            if (e.sort == target) return _automaticRoad(roads, e, i);
          }
        }
      }
      for (final e in agg.bangumi.episodes) {
        if (e.sort == target) return (episode: e, lineIndex: 0);
      }
    }
    return null;
  }

  // ---- 详情 tab ----
  /// 简介是否已展开
  bool _summaryExpanded = false;

  Widget _infoTab() {
    final d = _detail;
    if (d == null) return const Padding(padding: EdgeInsets.all(16), child: Text('暂无详情'));
    final entries = d.infobox.entries.toList();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (d.summary.isNotEmpty) ...[
            Text('简介', style: Theme.of(context).textTheme.labelSmall?.copyWith(
              fontSize: useIosPresentation ? 12 : 10.5, letterSpacing: 1.2)),
            const SizedBox(height: 8),
            // 【v2.1.12】长简介折叠：默认 6 行，超出给「加载更多」
            Text(
              d.summary,
              maxLines: _summaryExpanded ? null : 6,
              overflow: _summaryExpanded ? TextOverflow.visible : TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    height: 1.75,
                    fontSize: useWindowsPresentation || useIosPresentation
                        ? 16 : (useMobilePresentation ? 15 : null),
                  ),
            ),
            if (d.summary.length > 90)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: () => setState(() => _summaryExpanded = !_summaryExpanded),
                  child: Text(_summaryExpanded ? '收起' : '加载更多',
                      style: const TextStyle(fontSize: 12.5)),
                ),
              ),
            const SizedBox(height: 6),
          ],
          // ── 标签（Kazumi 同款 chips，实时取 Bangumi 数据）──
          if (d.tags.isNotEmpty) ...[
            Text('标签', style: Theme.of(context).textTheme.labelSmall?.copyWith(fontSize: 10.5, letterSpacing: 1.2)),
            SizedBox(height: useMobilePresentation ? 5 : 8),
            Wrap(
              spacing: useMobilePresentation ? 5 : 8,
              runSpacing: useMobilePresentation ? 3 : 8,
              children: [
                if (useMobilePresentation || useWindowsPresentation)
                  for (final tag in _coreTags(d))
                    ActionChip(
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      padding: const EdgeInsets.symmetric(horizontal: 5),
                      labelPadding: const EdgeInsets.symmetric(horizontal: 3),
                      label: Text(
                        '$tag · ${d.tagCounts[tag] == null ? "人数未知" : "${d.tagCounts[tag]}"}',
                        style: const TextStyle(fontSize: 15.5),
                      ),
                      onPressed: () => Navigator.of(context).push<void>(
                        MaterialPageRoute(builder: (_) => SearchPage(initialTag: tag, api: widget.api)),
                      ),
                    )
                else
                for (final tag in d.tags.take(14))
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(9),
                      border: Border.all(
                          color: Theme.of(context).colorScheme.outlineVariant, width: .8),
                    ),
                    child: Text(tag, style: const TextStyle(fontSize: 12.5)),
                  ),
              ],
            ),
            const SizedBox(height: 18),
          ],
          if ((_refreshExactRating ? _verifiedRating?.score ?? 0 : d.score) > 0) ...[
            _statRow(d),
            const SizedBox(height: 18),
          ],
          Text('详细信息', style: Theme.of(context).textTheme.labelSmall?.copyWith(fontSize: 10.5, letterSpacing: 1.2)),
          const SizedBox(height: 8),
          Container(
            decoration: BoxDecoration(
              border: Border.all(color: Theme.of(context).colorScheme.outlineVariant, width: .8),
              borderRadius: BorderRadius.circular(K.radiusSm),
            ),
            child: Column(
              children: [
                for (int i = 0; i < entries.length; i++) ...[
                  if (i > 0) const Divider(height: 1),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 68,
                          child: Text(entries[i].key, style: Theme.of(context).textTheme.bodySmall?.copyWith(fontSize: 12)),
                        ),
                        Expanded(
                          child: Text(entries[i].value, style: Theme.of(context).textTheme.bodyMedium?.copyWith(fontSize: 12.8, height: 1.5)),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  List<String> _coreTags(SubjectDetail detail) {
    final tags = detail.tags.toSet().toList();
    final positions = {for (var i = 0; i < tags.length; i++) tags[i]: i};
    tags.sort((a, b) {
      final byCount = (detail.tagCounts[b] ?? -1).compareTo(detail.tagCounts[a] ?? -1);
      return byCount == 0 ? positions[a]!.compareTo(positions[b]!) : byCount;
    });
    return tags.take(12).toList();
  }

  Widget _statRow(SubjectDetail d) {
    final items = [
      ('想看', d.wishCount),
      ('在看', d.doingCount),
      ('看过', d.collectCount),
      ('搁置', d.onHoldCount),
      ('抛弃', d.droppedCount),
    ];
    return Row(
      children: [
        for (final it in items)
          Expanded(
            child: Column(
              children: [
                Text('${it.$2}', style: const TextStyle(fontFamily: K.monoFamily, fontFamilyFallback: K.monoFallback, fontSize: 15, fontWeight: FontWeight.w700)),
                const SizedBox(height: 2),
                Text(it.$1, style: Theme.of(context).textTheme.labelSmall?.copyWith(fontSize: 10)),
              ],
            ),
          ),
      ],
    );
  }

  // ---- 角色 tab ----
  Widget _charTab() {
    if (useMobilePresentation && _loadingCharacters && _chars.isEmpty) {
      return const SliverToBoxAdapter(
        child: Padding(padding: EdgeInsets.all(16), child: KListSkeleton()),
      );
    }
    if (_chars.isEmpty) {
      return const SliverToBoxAdapter(
        child: EmptyHint(icon: Icons.people_outline, title: '暂无角色数据'),
      );
    }
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      sliver: SliverLayoutBuilder(
        builder: (_, constraints) {
          final columns = (constraints.crossAxisExtent / 260).floor().clamp(1, 5);
          return SliverList.builder(
            itemCount: (_chars.length + columns - 1) ~/ columns,
            itemBuilder: (context, row) => Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(
                spacing: 8,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var column = 0; column < columns; column++)
                    Expanded(
                      child: row * columns + column < _chars.length
                          ? _characterCard(_chars[row * columns + column])
                          : const SizedBox.shrink(),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _characterCard(BgmCharacter character) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        border: Border.all(color: theme.colorScheme.outlineVariant, width: .8),
        borderRadius: BorderRadius.circular(K.radiusSm),
      ),
      child: Row(
        spacing: 10,
        children: [
          KCover(url: character.image, width: 42, height: 58, radius: 6),
          Expanded(
            child: Column(
              spacing: 3,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(character.name, style: theme.textTheme.titleSmall),
                if (character.relation.isNotEmpty)
                  Text(character.relation,
                    style: theme.textTheme.labelSmall?.copyWith(color: K.accent)),
                if (character.actors.isNotEmpty)
                  Text('CV ${character.actors.join(' / ')}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    )),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ---- 相关 tab ----
  Widget _relatedTab() {
    if (useMobilePresentation && _loadingRelated && _related.isEmpty) {
      return const Padding(padding: EdgeInsets.all(16), child: KListSkeleton());
    }
    if (_related.isEmpty) return const EmptyHint(icon: Icons.link_off, title: '暂无关联条目');
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      child: Column(
        children: [
          for (final r in _related)
            GestureDetector(
              onTap: () => Navigator.of(context).pushReplacement(MaterialPageRoute(builder: (_) => DetailPage(subjectId: r.id))),
              child: Container(
                margin: const EdgeInsets.only(bottom: 9),
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  border: Border.all(color: Theme.of(context).colorScheme.outlineVariant, width: .8),
                  borderRadius: BorderRadius.circular(K.radiusSm),
                ),
                child: Row(
                  children: [
                    KCover(url: r.image, width: useWindowsPresentation ? 60 : 40, height: useWindowsPresentation ? 84 : 56, radius: 6, subjectId: r.id),
                    const SizedBox(width: 11),
                    Expanded(
                      child: Text(r.displayName, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: useWindowsPresentation ? 16 : 13.5)),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                      decoration: BoxDecoration(
                        border: Border.all(color: Theme.of(context).colorScheme.outlineVariant, width: .8),
                        borderRadius: BorderRadius.circular(5),
                      ),
                      child: Text(r.relation, style: Theme.of(context).textTheme.labelSmall?.copyWith(fontSize: 10)),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

// ═══════════════════════ 播放来源面板（对齐 Kazumi `_SourceSheetView`） ═══════════════════════

/// 每个源一组：源名 + 状态 + 展开箭头；展开后列出该源的**播放线路**。
///
/// 为什么默认只展开「第一条可用源」而不是全部展开：
/// 站点搜索会返回一堆同名/相关条目，全展开会让面板长得没法用。
/// Kazumi 的做法就是默认只展示第一条 +「展开全部 N 个结果」，这里沿用，
/// 但把「结果条目」换成了**播放线路**（K酱 的聚合已经替用户选好了条目，
/// 用户真正要选的是线路）。
class _MetaSkeleton extends StatelessWidget {
  const _MetaSkeleton();

  @override
  Widget build(BuildContext context) => const Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          KSkeletonBlock(width: 56, height: 9),
          SizedBox(height: 6),
          KSkeletonBlock(width: 100, height: 18),
          SizedBox(height: 15),
          KSkeletonBlock(width: 64, height: 11),
          SizedBox(height: 6),
          KSkeletonBlock(width: 46, height: 25),
          SizedBox(height: 17),
          KSkeletonBlock(width: 84, height: 10),
          SizedBox(height: 6),
          KSkeletonBlock(width: 58, height: 18),
          SizedBox(height: 15),
          KSkeletonBlock(width: 92, height: 34, radius: 9),
        ],
      );
}

class _PlaySourcesSheet extends StatefulWidget {
  final Subject? subject;

  /// 读取当前聚合结果（面板打开期间会持续变化）
  final List<AggregatedSource> Function() groupsOf;

  /// 聚合结果版本号：每有一条源出结论就 +1，面板据此重建
  final ValueListenable<int> revision;

  final bool Function() loadingOf;
  final ({int done, int planned}) Function() progressOf;
  final String? autoExpandId;
  final bool Function(AggregatedSource) refreshing;
  final int Function(AggregatedSource) lineCountOf;
  final void Function(AggregatedSource, ({SourceEpisode episode, int lineIndex}))
      onPick;
  final void Function(AggregatedSource) onRetry;

  /// 重新探测全部线路（面板右上角的「重试」按钮）
  final VoidCallback onRetryAll;

  const _PlaySourcesSheet({
    required this.subject,
    required this.groupsOf,
    required this.revision,
    required this.loadingOf,
    required this.progressOf,
    required this.autoExpandId,
    required this.refreshing,
    required this.lineCountOf,
    required this.onPick,
    required this.onRetry,
    required this.onRetryAll,
  });

  @override
  State<_PlaySourcesSheet> createState() => _PlaySourcesSheetState();
}

class _PlaySourcesSheetState extends State<_PlaySourcesSheet> {
  /// 【v2.1.12 · Kazumi 同款】当前选中的线路（tab）
  String? _activeId;
  late final String _title;

  /// 该源是否可播放（有线路且无错误）
  bool _ok(AggregatedSource g) =>
      g.error == null && g.bangumi.hasPlayableLine;

  AggregatedSource? get _active {
    final groups = widget.groupsOf();
    if (groups.isEmpty) return null;
    final id = _activeId;
    if (id != null) {
      for (final g in groups) {
        if (g.source.id == id) return g;
      }
    }
    for (final g in groups) {
      if (_ok(g)) return g;
    }
    for (final g in groups) {
      if (g.access != null) return g;
    }
    return groups.first;
  }

  @override
  void initState() {
    super.initState();
    _activeId = widget.autoExpandId;
    final s = widget.subject;
    _title = s == null
        ? '播放来源'
        : (s.displayName.isNotEmpty ? s.displayName : s.name);
  }

  /// 该源的所有（非空）线路
  List<SourceRoad> _roadsOf(AggregatedSource agg) =>
      agg.bangumi.roads.where((r) => r.episodes.isNotEmpty).toList();

  @override
  Widget build(BuildContext context) {
    // 面板打开期间聚合还在跑：靠 revision 重建，线路「一条条冒出来」，
    // 不用等整轮 24 条源跑完（原来最坏 20+ 秒才看到第一条）。
    return AnimatedBuilder(
      animation: widget.revision,
      builder: (context, _) {
        final theme = Theme.of(context);
        final cs = theme.colorScheme;
        final groups = widget.groupsOf();
        final loading = widget.loadingOf();
        final prog = widget.progressOf();
        final playable =
            groups.where((g) => g.error == null && g.bangumi.hasPlayableLine).length;
        final accessCount = groups.where((g) => g.access != null).length;
        final totalLines = groups
            .where((g) => g.error == null)
            .fold<int>(0, (a, g) => a + widget.lineCountOf(g));
        final failCount = groups.where((g) => g.error != null && g.access == null).length;

        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 8, 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(_title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleLarge
                                ?.copyWith(fontWeight: FontWeight.w700)),
                        const SizedBox(height: 3),
                        Text(
                          playable > 0
                              ? '$playable 个可用来源 · $totalLines 条播放线路'
                                  '${accessCount > 0 ? " · $accessCount 个需验证" : ""}'
                                  '${loading ? " · 仍在探测 ${prog.done}/${prog.planned}" : ""}'
                              : (accessCount > 0
                                  ? '$accessCount 个来源需验证后可用'
                                      '${loading ? " · 仍在探测 ${prog.done}/${prog.planned}" : ""}'
                                  : (loading
                                      ? '正在探测线路 ${prog.done}/${prog.planned}…'
                                      : '暂无可播放线路')),
                          style: theme.textTheme.bodySmall
                              ?.copyWith(color: cs.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  // 【v2.1.16 · 用户要求】「开始观看」右上方的重试按钮：
                  // 线路探测慢/失败时，用户可以立刻重来一次，不必退出面板。
                  IconButton(
                    onPressed: loading ? null : widget.onRetryAll,
                    icon: loading
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: KLoadingMark(strokeWidth: 1.8))
                        : const Icon(Icons.refresh_rounded, size: 20),
                    tooltip: loading ? '正在探测…' : '重新探测全部线路',
                    visualDensity: VisualDensity.compact,
                    color: cs.onSurface.withValues(alpha: .7),
                  ),
                ],
              ),
            ),
            if (loading)
              if (useMobilePresentation)
                const KShimmer(child: KSkeletonBlock(height: 2))
              else LinearProgressIndicator(
                minHeight: 2,
                backgroundColor: cs.surfaceContainerHighest,
              ),
            const Divider(height: 1),
            if (groups.isEmpty)
              // 还没拿到任何一条源的结论：给出明确状态，而不是空白面板
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 28, 20, 34),
                child: Column(
                  children: [
                    if (loading) ...[
                      if (useMobilePresentation)
                        const KListSkeleton(rows: 2)
                      else const SizedBox(
                          width: 20,
                          height: 20,
                          child: KLoadingMark(strokeWidth: 1.8)),
                      const SizedBox(height: 12),
                    ],
                    Text(
                      loading
                          ? '正在探测线路 ${prog.done}/${prog.planned}…'
                          : '没有找到可用的播放线路',
                      style: theme.textTheme.bodyMedium
                          ?.copyWith(color: cs.onSurfaceVariant),
                    ),
                    if (!loading) ...[
                      const SizedBox(height: 12),
                      OutlinedButton(
                        onPressed: widget.onRetryAll,
                        child: const Text('重新探测'),
                      ),
                    ],
                  ],
                ),
              )
            else ...[
              // ── 线路 tab（Kazumi 同款：顶部横排切换线路）──
              SizedBox(
                height: 44,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
                  itemCount: groups.length,
                  separatorBuilder: (_, __) => const SizedBox(width: 8),
                  itemBuilder: (_, i) => _tab(groups[i]),
                ),
              ),
              const Divider(height: 1),
              // ── 选中线路的剧集列表 ──
              Flexible(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
                  children: [
                    if (_active == null)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 24),
                        child: Text('暂无可用来源，可点右上角重试',
                            textAlign: TextAlign.center,
                            style: theme.textTheme.bodyMedium
                                ?.copyWith(color: cs.onSurfaceVariant)),
                      )
                    else ...[
                      _body(_active!, showAll: true),
                    ],
                    if (loading)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(
                          '还有 ${prog.planned - prog.done} 条线路在探测'
                          '${failCount > 0 ? "（$failCount 条已失败）" : ""}…',
                          style: theme.textTheme.labelSmall?.copyWith(
                              fontSize: 10.5,
                              color: cs.onSurface.withValues(alpha: .45)),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  /// 单个线路 tab（带状态点：绿=可用，黄=需验证/登录，灰=失败）
  Widget _tab(AggregatedSource agg) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final selected = _active?.source.id == agg.source.id;
    final ok = _ok(agg);
    final access = agg.access;
    const amberDot = Color(0xFFF5A623);
    const amberSelectedDot = Color(0xFFFFD54F);
    final amberText = dark ? const Color(0xFFFFCA58) : const Color(0xFFAD6200);
    final accessTag = access == null
        ? null
        : (access.action == SiteAction.signIn ? '需登录' : '需验证');
    return InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: () {
        setState(() => _activeId = agg.source.id);
        if (access != null) {
          _verify(agg);
        } else if (!ok) {
          widget.onRetry(agg);
        }
      },
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        decoration: BoxDecoration(
          color: selected
              ? cs.primary
              : (access != null
                  ? amberDot.withValues(alpha: dark ? .18 : .14)
                  : cs.surfaceContainerHigh),
          borderRadius: BorderRadius.circular(20),
          border: access != null && !selected
              ? Border.all(
                  color: amberDot.withValues(alpha: dark ? .55 : .60),
                  width: 1,
                )
              : null,
        ),
        child: Row(
          children: [
            Text(
              agg.source.name,
              style: theme.textTheme.labelLarge?.copyWith(
                color: selected ? cs.onPrimary : cs.onSurface,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
            const SizedBox(width: 6),
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: access != null
                    ? (selected ? amberSelectedDot : amberDot)
                    : (ok
                        ? (selected ? cs.onPrimary : const Color(0xFF3FBF6B))
                        : (selected ? cs.onPrimary.withValues(alpha: .5) : cs.outline)),
              ),
            ),
            if (accessTag != null) ...[
              const SizedBox(width: 4),
              Text(
                accessTag,
                style: theme.textTheme.labelSmall?.copyWith(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: selected
                      ? cs.onPrimary.withValues(alpha: .92)
                      : amberText,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  bool _verifying = false;

  Future<void> _verify(AggregatedSource agg) async {
    final access = agg.access;
    if (access == null || _verifying || widget.refreshing(agg)) return;
    _verifying = true;
    try {
      final source = agg.source;
      final done = await openSourceAccess(context, source.name, access.entry.toString(),
          challenge: access, catalog: source is RuleVideoSource ? source : null);
      if (mounted && done) widget.onRetry(agg);
    } finally {
      _verifying = false;
    }
  }

  Widget _body(AggregatedSource agg, {required bool showAll}) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final access = agg.access;
    if (access != null) {
      final busy = widget.refreshing(agg);
      final dark = theme.brightness == Brightness.dark;
      const amber = Color(0xFFF5A623);
      final amberText = dark ? const Color(0xFFFFCA58) : const Color(0xFFAD6200);
      final statusTag = access.action == SiteAction.signIn ? '需登录' : '需验证';
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: amber.withValues(alpha: dark ? .18 : .14),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: amber.withValues(alpha: .55), width: .9),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 7,
                    height: 7,
                    decoration: const BoxDecoration(
                      shape: BoxShape.circle,
                      color: amber,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    statusTag,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: amberText,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            Text(
              access.action == SiteAction.signIn
                  ? access.message
                  : '${agg.source.name} · ${access.entry.host} 需要${access.label}',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 12),
            if (busy)
              const LinearProgressIndicator(minHeight: 2)
            else
              FilledButton.tonalIcon(
                onPressed: () => _verify(agg),
                style: FilledButton.styleFrom(
                  backgroundColor: amber.withValues(alpha: dark ? .22 : .16),
                  foregroundColor: amberText,
                ),
                icon: const Icon(Icons.lock_open_rounded, size: 18),
                label: Text(access.label),
              ),
          ],
        ),
      );
    }
    final roads = _roadsOf(agg);
    if (roads.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(34, 0, 12, 10),
        child: Text('这个源没有可播放的剧集',
            style:
                theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
      );
    }

    final shown = showAll ? roads : roads.take(1).toList();

    return Padding(
      padding: const EdgeInsets.fromLTRB(34, 0, 2, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < shown.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Material(
                color: cs.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(10),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  // 点某条线路 → 从该线路第 1 集开始播
                  onTap: () => widget.onPick(
                      agg, (episode: shown[i].episodes.first, lineIndex: i)),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                shown[i].name.trim().isEmpty
                                    ? '播放线路${i + 1}'
                                    : shown[i].name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodyLarge
                                    ?.copyWith(fontWeight: FontWeight.w500),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '${shown[i].episodes.length} 集 · 从「${shown[i].episodes.first.title}」开始',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall
                                    ?.copyWith(color: cs.onSurfaceVariant),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 10),
                        Icon(Icons.play_arrow_rounded,
                            color: K.accent, size: 22),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          if (roads.length > 1)
            TextButton(
              onPressed: () =>
                  setState(() {}),
              child: Text(
                  showAll ? '收起线路' : '展开全部 ${roads.length} 条线路'),
            ),
        ],
      ),
    );
  }
}
