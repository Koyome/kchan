library;

import 'dart:async';
import 'dart:convert' show jsonEncode;
import 'dart:io' show HttpClient, HttpHeaders, Platform, Process;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../widgets/loading.dart';
import '../widgets/player_timeline.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart' as wv;

import '../api/danmaku_api.dart';
import '../api/account/account_api.dart' show AccountApi, AccountException;
import '../api/account/account_service.dart' show Account;
import '../api/danmaku_feed.dart';
import '../widgets/danmaku_panel.dart';
import '../widgets/episode_comments.dart';
import '../api/playback_input.dart';
import '../api/danmaku_source.dart';
import '../api/android_playback_notification.dart';
import '../api/ios_system_playback.dart';
import '../api/android_sniffer.dart';
import '../api/ad_trace_playlist.dart';
import '../api/hls_ad_signals.dart';
import '../api/ad_removal.dart';
import '../api/android_webview_resolver.dart' show AndroidWebViewResolver;
import '../api/edge_cdp_resolver.dart' show EdgeCdpResolver;
import '../api/bangumi_api.dart';
import '../api/diag_log.dart' show kLog;
import '../api/episode_union.dart' show matchEpisodes, matchEpisodeTitles;
import '../api/kazumi_rules.dart';
import '../api/media_cache.dart';
import 'source_access_page.dart';
import '../api/offline_downloads.dart';
import '../api/playback_motion.dart';
import '../api/playback_probe.dart';
import '../api/player_backend.dart';
import '../api/play_resolver.dart';
import '../api/screen_brightness.dart';
import '../widgets/playback_levels.dart';
import '../api/cast/cast_service.dart';
import '../widgets/cast_sheet.dart';
import '../api/super_resolution.dart';
import '../api/video_sources.dart';
import '../api/source_health.dart';
import '../api/playback_source_order.dart';
import '../api/resolver_platform.dart';
import '../api/video_sources.dart' show PlayInfo;
import '../api/window_ctl.dart' as windowCtl;
import '../api/ios_webview_resolver.dart';
import '../api/giri_playback.dart';
import '../api/sefun_playback.dart';
import '../api/xfdm_web_playback.dart';
import '../models.dart';
import '../store/local_store.dart';
import '../theme.dart';
import '../widgets/danmaku_layer.dart';
import '../widgets/offline_episode_picker.dart';
import '../widgets/ios_solar_icon.dart';
import '../widgets/ios_glass_icon_button.dart';
import '../widgets/solar_icon.dart';

class PlayerPage extends StatefulWidget {
  final Subject subject;
  final ImageProvider? poster;
  final KazumiRule? rule; // 播放源规则（需要解析时提供）
  final String? pageUrl; // 源站播放页
  final String? playUrl; // 已有直链（历史续播）
  final bool offline;
  final List<DanmakuItem> offlineDanmaku;
  final String episodeTitle;
  final double episodeSort;
  final int episodeId;
  final String episodeDesc;
  final Future<List<Episode>>? bangumiEpisodes;
  final int startPositionMs;
  final int startDurationMs;

  /// 同一番剧的可切换线路（(规则, 分集) 列表），供播放页内换源
  final List<PlayerAlternative> alternatives;
  final List<PlayerAlternative> Function(double episodeSort)? alternativesForEpisode;
  final Listenable? sourceUpdates;
  final VoidCallback? browseSources;

  /// 【v1.9.2】当前源的全部播放线路（Kazumi 的「播放线路1/2…」）。
  ///
  /// 旧版只有 `episodes`（各线路合并去重后的总列表），于是播放页里
  /// **看不到也没有办法切换**站点提供的多条线路。现在把每条线路各自的
  /// 剧集原样带进来，选集面板顶部就是 Kazumi 同款的线路切换按钮。
  final List<PlayerLine> lines;

  /// 【v2.1.12】该源的分集（无线路时用于选集条兜底）
  final List<PlayerEpisodeOption> episodes;

  /// 进入播放页时选中的线路序号（对应 [lines] 的下标）
  final int startLineIndex;

  /// 【v2.1.3】跨源续播回调（详情页注入）。
  ///
  /// 当「下一集/上一集」在当前源里找不到时调用：
  /// 返回 true = 已经切到别的源并开始播（本页会被替换）；
  /// false/null = 所有源都没有，播放页照旧提示「已经是最后一集」。
  final Future<bool> Function(double fromSort, int delta)? crossEpisode;

  const PlayerPage({
    super.key,
    required this.subject,
    this.poster,
    this.rule,
    this.pageUrl,
    this.playUrl,
    this.offline = false,
    this.offlineDanmaku = const [],
    required this.episodeTitle,
    required this.episodeSort,
    this.episodeId = 0,
    this.episodeDesc = '',
    this.bangumiEpisodes,
    this.startPositionMs = 0,
    this.startDurationMs = 0,
    this.alternatives = const [],
    this.alternativesForEpisode,
    this.sourceUpdates,
    this.browseSources,
    this.lines = const [],
    this.episodes = const [],
    this.startLineIndex = 0,
    this.crossEpisode,
  });

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

/// 备用线路
class PlayerAlternative {
  final String sourceName;
  final KazumiRule rule;
  final String pageUrl;
  final String episodeTitle;
  final double episodeSort;

  /// 【v1.9.2】该候选落在源内的第几条播放线路（0 = 线路1）
  final int lineIndex;
  final List<PlayerLine> lines;
  const PlayerAlternative({
    required this.sourceName,
    required this.rule,
    required this.pageUrl,
    required this.episodeTitle,
    required this.episodeSort,
    this.lineIndex = 0,
    this.lines = const [],
  });

  List<PlayerLine> get availableLines {
    if (lines.any((line) => line.episodes.isNotEmpty)) return lines;
    return [
      PlayerLine(
        name: '播放线路1',
        offlineLabel: '默认线路',
        episodes: [
          PlayerEpisodeOption(
            sort: episodeSort.round(),
            title: episodeTitle,
            pageUrl: pageUrl,
          ),
        ],
      ),
    ];
  }
}

/// 选集项（当前源的分集）
class PlayerEpisodeOption {
  final int sort;
  final String title;
  final String pageUrl;
  final bool guessedSort;
  const PlayerEpisodeOption({
    required this.sort,
    required this.title,
    required this.pageUrl,
    this.guessedSort = false,
  });

  factory PlayerEpisodeOption.fromSource(SourceEpisode episode) =>
      PlayerEpisodeOption(
        sort: episode.sort,
        title: episode.title,
        pageUrl: episode.pageUrl,
        guessedSort: episode.guessedSort,
      );

  static final _numberLabel = RegExp(
    r'^(?:第\s*|EP(?:ISODE)?\.?\s*)?(\d+)(?:\.0+)?\s*[集话話]?$',
    caseSensitive: false,
  );
  static final _fractionalLabel = RegExp(r'\d+\.\d*[1-9]\d*\s*(?:[集话話\]]|$)');
  static final _extraLabel = RegExp(
    r'^(?:第?\s*\d+\s*[集话話]\s*[·:：-]?\s*)?'
    r'(?:预告|預告|特[别別]篇|番外|花絮|[总総]集[篇編]|'
    r'(?:SP|PV|OP|ED|Trailer|Teaser)(?=\d|\b))',
    caseSensitive: false,
  );

  bool get canMatchBangumi {
    final name = title.trim();
    if (_extraLabel.hasMatch(name) || _fractionalLabel.hasMatch(name)) {
      return false;
    }
    return !guessedSort || name.isEmpty || _isNumberLabel(name);
  }

  bool _isNumberLabel(String name) =>
      int.tryParse(_numberLabel.firstMatch(name)?.group(1) ?? '') == sort;

  String caption(Map<int, String> titles) {
    final imported = canMatchBangumi ? titles[sort] : null;
    if (imported != null) return imported;
    final name = title.trim();
    return _isNumberLabel(name) ? '' : name;
  }
}

/// 【v1.9.2】一条播放线路（对齐 Kazumi 的 `Road`）
class PlayerLine {
  final String name;
  final List<PlayerEpisodeOption> episodes;
  final String? offlineLabel;
  const PlayerLine({
    required this.name,
    this.episodes = const [],
    this.offlineLabel,
  });

  static int episodeCount(
    List<PlayerLine> lines, [
    List<PlayerEpisodeOption> episodes = const [],
  ]) => {
    for (final episode in episodes)
      if (episode.pageUrl.isNotEmpty) episode.sort,
    for (final line in lines)
      for (final episode in line.episodes)
        if (episode.pageUrl.isNotEmpty) episode.sort,
  }.length;

  static String downloadLabel(int index, String name) {
    final number = '线路 ${index + 1}';
    final trimmed = name.trim();
    return trimmed.isEmpty || trimmed == number ? number : '$number · $trimmed';
  }
}

/// 播放阶段
enum _Stage { resolving, playing, manualFallback, failed }

class _PlayerPageState extends State<PlayerPage> {
  VideoHandle? _controller;
  PlayResolver? _resolver;

  _Stage _stage = _Stage.resolving;
  String? _error;
  String _statusText = '解析播放地址…';

  /// WebView 控制器（Android 上必须挂在树里；用于解析 & 兜底播放）
  wv.WebViewController? _wvCtrl;
  AndroidWebViewResolver? _androidResolver;
  EdgeCdpResolver? _edgeResolver;
  List<PlayerLine>? _switchedLines;
  List<PlayerLine> get _lines => _switchedLines ?? widget.lines;

  List<PlayerAlternative> get _alternatives {
    if (!_episodeAware && !_isIos) return widget.alternatives;
    final matches = widget.alternativesForEpisode?.call(_epSort) ??
        widget.alternatives.where((item) => item.episodeSort == _epSort);
    return matches.where((item) => item.sourceName != _rule?.name).toList();
  }

  bool get _canChooseEpisodes =>
      _currentEpisodes.isNotEmpty || _lines.isNotEmpty ||
      _alternatives.isNotEmpty || widget.sourceUpdates != null;

  /// 兜底：需要在 WebView 里播放的页面
  String? _manualUrl;
  /// 用户是否把 WebView 放大到全屏（兜底播放时）
  bool _webviewFullscreen = false;
  /// 解析过程中「前台跑 WebView」的目标


  /// 【v2.1.12】从「发起解析」到「播放器挂载」的总计时（用于验证 <5s）
  Stopwatch? _playStartSw;

  /// 【v2.1.12】最近一次 seek 的时间：看门狗据此豁免误判
  DateTime? _lastSeekAt;
  int _userSeekRevision = 0;
  int _footprintRevision = 0;
  bool _timelineDragging = false;
  final ValueNotifier<int?> _pendingSeekVisualMs = ValueNotifier(null);
  DateTime? _pendingSeekVisualUntil;

  /// 包装一次 seek：记录时间，供看门狗豁免
  void _markSeek({bool user = false}) {
    _lastSeekAt = DateTime.now();
    _footprintRevision++;
    if (user) {
      _foregroundRecovery.cancel();
      _userSeekRevision++;
      MediaCache.instance.cancelReadAhead(_cacheHandle?.playlistId);
      _lastKnownPosMs = 0;
    }
  }

  void _clearPendingUserSeek() {
    _pendingSeekVisualUntil = null;
    if (_pendingSeekVisualMs.value != null) _pendingSeekVisualMs.value = null;
  }

  Duration _clampUserSeek(VideoHandle c, Duration rawTarget) {
    final durMs = PlaybackInput.durationMs(c.duration.inMilliseconds, _pendingDurationMs);
    if (durMs <= 0) {
      return rawTarget < Duration.zero ? Duration.zero : rawTarget;
    }
    // 留出 500ms 片尾余量，避免拖到 ED 最末尾触发 libmpv/AVPlayer EOF 拒绝 seek 而弹回。
    final maxMs = durMs > 3000 ? durMs - 500 : durMs;
    return Duration(milliseconds: rawTarget.inMilliseconds.clamp(0, maxMs));
  }

  Duration _displayPositionForTimeline(VideoHandle c) {
    final pos = c.position;
    final pendingMs = _pendingSeekVisualMs.value;
    final until = _pendingSeekVisualUntil;
    if (pendingMs != null && until != null) {
      if ((pos.inMilliseconds - pendingMs).abs() <= 3500 ||
          DateTime.now().isAfter(until)) {
        _pendingSeekVisualUntil = null;
        // 避免在 build 阶段同步触发 notifyListeners，下一微任务清理即可。
        scheduleMicrotask(() {
          if (!_disposed && _pendingSeekVisualUntil == null &&
              _pendingSeekVisualMs.value != null) {
            _pendingSeekVisualMs.value = null;
          }
        });
      } else {
        return Duration(milliseconds: pendingMs);
      }
    }
    return pos;
  }

  /// 统一用户 seek：安全夹紧 + 目标位锁定防弹回 + 落位校验（被底层丢弃时自动补发一次）。
  void _performUserSeek(VideoHandle c, Duration rawTarget) {
    final generation = _switchGen;
    if (!identical(_controller, c) || _disposed) return;
    final target = _clampUserSeek(c, rawTarget);
    if (c.hasError) {
      _userSeekRevision++;
      _input?.cancelSeeks();
      setState(() => _queuedSeekMs = target.inMilliseconds);
      return;
    }
    _input?.cancelSeeks();
    _resumeController = null;
    _pendingResumeMs = 0;
    _queuedSeekMs = null;
    _autoNextTimer?.cancel();
    _completedHandled = false;
    final startPosMs = c.position.inMilliseconds;
    final targetMs = target.inMilliseconds;
    PlaybackProbe.log('SEEK', 'user seek → ${targetMs}ms (from ${startPosMs}ms)');
    _markSeek(user: true);
    if (_showUi && !_timelineDragging && !_seekDragging) _autoHideUi();
    final revision = _userSeekRevision;
    _pendingSeekVisualUntil = DateTime.now().add(const Duration(milliseconds: 2800));
    _pendingSeekVisualMs.value = targetMs;
    if (c.initialized) {
      _saveProgress(overridePositionMs: targetMs, force: true);
    }
    unawaited(_executeUserSeekWithVerify(
      c,
      target: target,
      startPosMs: startPosMs,
      generation: generation,
      revision: revision,
    ));
  }

  Future<void> _executeUserSeekWithVerify(
    VideoHandle c, {
    required Duration target,
    required int startPosMs,
    required int generation,
    required int revision,
  }) async {
    final targetMs = target.inMilliseconds;
    bool active() =>
        _isCurrent(generation) &&
        identical(_controller, c) &&
        revision == _userSeekRevision &&
        !c.hasError;
    if (!c.initialized || c.duration <= Duration.zero) {
      await waitForPlaybackSignal(c, () {
        if (!active()) return false;
        return c.initialized && (c.duration > Duration.zero || c.position > Duration.zero)
            ? true : null;
      }, timeout: const Duration(seconds: 4));
    }
    if (!active()) return;
    try {
      await _input?.jump(target);
    } catch (e) {
      kLog('[播放] seek 异常（将校验是否需要补发）: $e');
    }
    if (!active()) return;
    if (c.isCompleted &&
        c.duration.inMilliseconds > 0 &&
        targetMs >= c.duration.inMilliseconds - 2000) {
      return;
    }

    final jumpMs = (targetMs - startPosMs).abs();
    if (jumpMs < 3500) return;

    final tol = (jumpMs * 0.35).round() > 6000 ? (jumpMs * 0.35).round() : 6000;
    final landed = await waitForPlaybackSignal(
      c,
      () {
        if (!active()) return true;
        final posMs = c.position.inMilliseconds;
        final distToTarget = (posMs - targetMs).abs();
        final distFromStart = (posMs - startPosMs).abs();
        if (distToTarget <= tol) return true;
        if (distFromStart > 5000 && distToTarget < jumpMs * 0.7) return true;
        return null;
      },
      timeout: const Duration(milliseconds: 1400),
    );
    if (landed || !active()) {
      if (active()) _saveProgress();
      return;
    }

    if (c.isBuffering) {
      final landedAfterBuf = await waitForPlaybackSignal(
        c,
        () {
          if (!active()) return true;
          final posMs = c.position.inMilliseconds;
          if ((posMs - targetMs).abs() <= tol) return true;
          if (!c.isBuffering) return false;
          return null;
        },
        timeout: const Duration(milliseconds: 1800),
      );
      if (landedAfterBuf || !active() || c.isBuffering) return;
    }

    final nowPosMs = c.position.inMilliseconds;
    if ((nowPosMs - targetMs).abs() > 6000 && (nowPosMs - startPosMs).abs() < 6000) {
      kLog('[播放] 检测到 seek 未落位（仍在 ${(nowPosMs / 1000).toStringAsFixed(1)}s，'
          '目标 ${(targetMs / 1000).toStringAsFixed(1)}s），补发一次 seek');
      _pendingSeekVisualUntil = DateTime.now().add(const Duration(milliseconds: 2800));
      _pendingSeekVisualMs.value = targetMs;
      try {
        await _input?.jump(target);
      } catch (e) {
        kLog('[播放] 补发 seek 异常: $e');
      }
    }
  }

  /// 当前生效的规则（换线路后会变）
  late KazumiRule? _rule;
  late String? _pageUrl;
  late String _epTitle;
  late double _epSort;

  /// 【v1.9.2】当前所处的播放线路序号（对应 [PlayerPage.lines] 下标）。
  ///
  /// 站点常常提供多条线路（同一集在不同 CDN 上），Kazumi 让用户在
  /// 「选集」面板顶部直接切。这里同样支持：切线路只换剧集来源，
  /// 当前集号尽量保持不变。
  /// 【v2.1.17】切换代际：每次换线路/换集 +1。
  /// 旧的解析流程回来时发现代际变了就必须丢弃 —— 否则「先点的线路后到、
  /// 把后点的线路顶掉」，用户看到的就是集数/进度/播放状态错乱。
  int _switchGen = 0;

  /// 当前正在播的集 id（Bangumi）；切集后无法映射时置 0。
  /// 旧代码写进度用的是 `widget.episodeSort/episodeId`（永远是打开页面那一集），
  /// 切集后会把进度写到**错误的一集**上。
  late int _epId;

  /// 换线路时要沿用的播放位置（毫秒）；0 表示不沿用。
  int _pendingResumeMs = 0;
  int? _queuedSeekMs;
  late int _pendingDurationMs = widget.startDurationMs;
  VideoHandle? _resumeController;
  int _resumingPositionMs = 0;
  bool _playbackRequested = false;

  /// 最近一次已知的播放位置：流突然报错时拿它做续播（出错瞬间 position 可能是 0）
  int _lastKnownPosMs = 0;

  /// 【项5】竖屏选集网格：滚动控制器 / 当前列数 / 上次定位签名
  ScrollController? _epGridCtrl;
  String _epGridSig = '';
  List<Episode> _bangumiEpisodes = const [];
  List<PlayerEpisodeOption>? _titledLine;
  Map<int, String> _lineTitles = const {};

  int _lineIndex = 0;

  /// 当前线路的剧集（= `_lines[_lineIndex].episodes`；无线路时为混合列表）
  List<PlayerEpisodeOption> get _currentEpisodes {
    if (_lineIndex >= 0 &&
        _lineIndex < _lines.length &&
        _lines[_lineIndex].episodes.isNotEmpty) {
      return _lines[_lineIndex].episodes;
    }
    // 兜底 1：把所有线路的剧集合并（按集号去重）
    if (_lines.isEmpty) {
      // 兜底 2：连线路都没有时，用详情页带过来的分集（至少能显示集数）
      return _switchedLines == null ? widget.episodes : const [];
    }
    final seen = <int>{};
    final out = <PlayerEpisodeOption>[];
    for (final l in _lines) {
      for (final e in l.episodes) {
        if (seen.add(e.sort)) out.add(e);
      }
    }
    out.sort((a, b) => a.sort.compareTo(b.sort));
    return out;
  }

  Map<int, String> _episodeTitles(List<PlayerEpisodeOption> line) {
    if (_bangumiEpisodes.isEmpty) return const {};
    if (!identical(_titledLine, line)) {
      _titledLine = line;
      _lineTitles = matchEpisodeTitles(_bangumiEpisodes,
          line.where((episode) => episode.canMatchBangumi).map((e) => e.sort));
    }
    return _lineTitles;
  }

  String get _currentEpisodeTitle {
    final line = _currentEpisodes;
    final titles = _episodeTitles(line);
    for (final episode in line) {
      if (episode.pageUrl == _pageUrl && episode.sort == _epSort) {
        return episode.caption(titles);
      }
    }
    final byUrl = line.where((e) => e.pageUrl == _pageUrl);
    if (byUrl.length == 1) return byUrl.first.caption(titles);
    return _epTitle.trim();
  }

  /// 当前线路名（Kazumi 的「播放线路1/2…」）
  String get _lineName {
    if (_lineIndex >= 0 && _lineIndex < _lines.length) {
      final n = _lines[_lineIndex].name.trim();
      return n.isEmpty ? '播放线路${_lineIndex + 1}' : n;
    }
    return '播放线路1';
  }

  // ── 键盘快捷键（对齐 Kazumi `defaultShortcuts`）──
  //
  // Kazumi 的默认键位：
  //   空格 播放/暂停 · ←/→ 快退/快进（长按加速）· ↑/↓ 音量 · M 静音
  //   N 下一集 · P 上一集 · F 全屏 · Esc 退出全屏 · D 弹幕开关
  //   1/2/3 设为 1x/2x/3x · X 倍速+ · Z 倍速-
  // 这里全部实现（跳片头/截图这两项 K酱 没有对应能力，故省略）。
  //
  // 【关键】用 `FocusManager.addEarlyKeyEventHandler` 而不是包一层 `Focus`。
  //
  // 实测踩坑（2026-10-13，Windows 简中输入法）：包 `Focus` + `onKeyEvent`
  // 时按键会**先被输入法/焦点树消费** —— 实测按下 X 弹出的是微软拼音的
  // 候选框（"1下 2先 3想…"），播放器一个键都收不到。
  // Kazumi 官方用的就是 `addEarlyKeyEventHandler`：它在焦点树**之前**接管，
  // 因此不受 IME 与控件焦点影响 —— 这正是「快捷键必须看齐 Kazumi」的要点。
  final FocusNode _keyFocus = FocusNode(debugLabel: 'player-shortcuts');
  Timer? _keySeekTimer;
  bool _keySeekFast = false;
  double _lastVolumeBeforeMute = 1.0;
  bool _muted = false;
  /// 快捷键提示（屏幕中央短暂显示）
  String? _hint;
  Timer? _hintTimer;

  bool _landscape = false;
  bool _showUi = true;
  Timer? _uiTimer;
  Timer? _saveTimer;

  // ── 手势（v1.5.0 · 对齐 Kazumi/主流追番交互）──
  /// 长按倍速：按住时的倍速（松开恢复原速）
  PlaybackInput? _input;
  int _holdRevision = 0;
  bool get _longPressBoost => _input?.boosting ?? false;

  void _retireInput() {
    _holdRevision++;
    _userSeekRevision++;
    _input?.close();
    _input = null;
    _resumeController = null;
    _resumingPositionMs = 0;
    _seekDragging = false;
    _timelineDragging = false;
    _cancelKeySeek();
    _clearPendingUserSeek();
  }

  /// 滑屏 seek：拖动中标记 + 预览目标位置（松手才真正 seek）
  bool _seekDragging = false;
  int _seekBaseMs = 0;
  int _seekPreviewMs = 0;

  // ── v1.8.0 · 对齐 Kazumi 的播放交互 ──
  /// 竖向拖动手势（右侧半屏）调音量：0.0~1.0
  double _volume = 1.0;
  bool _volumeDragging = false;

  // ── v2.2.0 · 实时超分 / 画面亮度 ──────────────────────────────────
  /// 当前超分档位（持久化在 settings，默认关闭）
  SuperResolutionMode _srMode =
      SuperResolutionMode.fromStorage(Store.settings.superResolutionMode);

  bool get _srSupported => _controlsPlayer?.supportsSuperResolution ?? false;
  bool get _showSrControl => useMobilePresentation || _isWindows || _srSupported;
  bool get _canSwitchForSr => _controlsPlayer != null &&
      _openedMedia != null && mediaKitReady && !_iosAirPlay;

  String get _srAvailability {
    if (_controlsPlayer == null) return '视频就绪后可选择超分档位。';
    if (_iosAirPlay) return '隔空播放期间使用系统渲染，关闭后可启用超分。';
    if (_canSwitchForSr) return '选择档位后切换到 mpv，并从当前进度继续播放。';
    return '当前设备的超分内核尚未就绪。';
  }

  SuperResolutionMode _srAppliedMode = SuperResolutionMode.off;
  bool _srSwitching = false;
  ({String url, Map<String, String> headers, bool diskCachedHls})? _openedMedia;

  /// 屏幕亮度 0–100（0 最暗 / 100 最亮）。
  ///
  /// 【v2.2.0 修正】用户明确要求「调整屏幕亮度、0–100」：
  /// 不再用 mpv 的 `brightness`（那是画面 EQ，会让黑色发灰、UI 不跟着变），
  /// 改为原生窗口亮度（见 `screen_brightness.dart`）。
  double _brightness = 50;
  int _lightRevision = 0;
  bool _lightChanged = false;
  bool _gainChanged = false;

  /// 松手后 HUD 再停留约 1 秒（只在拖动时显示会「一闪而过」，很难确认调到多少）
  bool _brightnessHud = false;

  /// 屏幕亮度通道是否可用（Android 才有）
  final bool _brightnessSupported = ScreenBrightness.supported;
  bool _brightnessDragging = false;
  Timer? _brightnessHintTimer;
  Timer? _volumeHintTimer;
  /// 画面比例：0 原始 / 1 16:9 / 2 4:3 / 3 拉伸铺满
  int _fitMode = 0;
  /// 锁定控件（防误触，Kazumi 同款锁屏）
  bool _locked = false;
  /// 【v1.9.1 移除】此前这里有一个「规则声明的前贴广告时长」字段（_adSkipMs），
  /// 由 DM84 规则的 adSkipMs:16000 驱动、起播时无条件 seek 到 16s。
  /// 已按用户要求彻底移除：它会吞掉正片开头 16 秒，且不同集/不同线路的前贴
  /// 时长并不一致。真正的广告由「解析到广告域名判无效」+ HLS 注入广告区间
  /// 识别（adBlocker）处理，不靠写死秒数。
  ///
  /// 预检被拒后是否已重新解析过一次（防死循环）
  bool _preflightRetried = false;
  /// 常用倍速档位（Kazumi 同款列表）
  static const List<double> _speedPresets = <double>[
    0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0
  ];

  // ── 弹幕（弹弹play）──
  /// 弹幕调度器（多源）。凭证在构造时从 Store 读取 —— 见 _makeDanmakuApi。
  late DanmakuApi _danmakuApi;

  DanmakuFeed _feed = DanmakuFeed();
  String? _manualDanmaku;
  int _sourceRevision = 0;
  bool _communityStarted = false;
  bool _sendingDanmaku = false;
  DanmakuItem? _justSent;
  Timer? _sentTimer;

  int get _episodeKey => (_epSort * 100).round();
  String get _danmakuTitle => widget.subject.displayName.isNotEmpty
      ? widget.subject.displayName : widget.subject.name;

  void _resetDanmakuEpisode() {
    _danmakuGeneration++;
    _sourceRevision++;
    _manualDanmaku = null;
    _feed = DanmakuFeed();
    _communityStarted = false;
    _sentTimer?.cancel();
    _justSent = null;
    _danmakus = const [];
    _danmakuKey = UniqueKey();
    _danmakuLoadStarted = false;
  }

  bool _sameDanmakuEpisode(int generation) =>
      mounted && !_disposed && generation == _danmakuGeneration;

  Future<void> _readCommunity(int generation) async {
    if (_communityStarted || widget.offline || widget.subject.id <= 0 || !_sameDanmakuEpisode(generation)) return;
    _communityStarted = true;
    final token = Account.instance.token;
    final episode = _episodeKey;
    int? before;
    try {
      // Use bounded pages and stop as soon as the episode changes.
      for (var page = 0; page < 20; page++) {
        final data = await AccountApi.instance.danmakuPage(
            widget.subject.id, episode, token: token, before: before);
        if (!_sameDanmakuEpisode(generation) || Account.instance.token != token) return;
        final items = data['items'] as List;
        for (final row in items.whereType<Map>()) {
          _feed.add(row);
        }
        final next = data['before'];
        if (items.isEmpty || next is! int || next <= 0 ||
            (before != null && next >= before)) break;
        before = next;
      }
    } catch (_) {
      if (_sameDanmakuEpisode(generation)) _communityStarted = false;
    } finally {
      if (_sameDanmakuEpisode(generation) && Account.instance.token == token &&
          _feed.hasPosts) {
        _syncDanmakuClock(_controller);
        setState(() => _danmakus = _feed.timeline());
      }
    }
  }

  Future<void> _postDanmaku(int generation, String text) async {
    final token = Account.instance.token;
    final c = _controlsPlayer;
    if (token == null || token.isEmpty) {
      throw const AccountException('AUTH', '请登录 K酱账号后发送弹幕');
    }
    if (widget.offline || !_sameDanmakuEpisode(generation) || c == null ||
        !c.initialized || c.hasError || identical(_resumeController, c)) {
      throw const AccountException('WAIT', '请等待当前视频就绪');
    }
    if (_sendingDanmaku) throw const AccountException('BUSY', '正在发送上一条弹幕');
    _sendingDanmaku = true;
    try {
      final row = await AccountApi.instance.sendDanmaku(widget.subject.id,
          _episodeKey, c.position.inMilliseconds, text, token);
      if (!_sameDanmakuEpisode(generation)) return;
      if (Account.instance.token != token) {
        throw const AccountException('AUTH', '登录状态已变化，请重新打开弹幕面板');
      }
      final posted = _feed.add(row);
      if (posted == null) throw const FormatException();
      if (!_danmakuStyle.enabled) _toggleDanmaku();
      _syncDanmakuClock(_controller);
      _sentTimer?.cancel();
      setState(() {
        _justSent = posted;
        _danmakus = _feed.timeline();
      });
      _sentTimer = Timer(const Duration(seconds: 4), () {
        if (_sameDanmakuEpisode(generation)) setState(() => _justSent = null);
      });
    } finally {
      _sendingDanmaku = false;
    }
  }

  bool _danmakuPanelOpen = false;

  Future<void> _openDanmaku([DanmakuPanelTab tab = DanmakuPanelTab.settings]) async {
    if (_danmakuPanelOpen || _disposed) return;
    _danmakuPanelOpen = true;
    final generation = _danmakuGeneration;
    final api = widget.offline || tab == DanmakuPanelTab.send ? null : _makeDanmakuApi();
    final episode = _epSort == _epSort.round() ? _epSort.toStringAsFixed(0) : '$_epSort';
    _uiTimer?.cancel();
    _onLongPressEnd();
    if (tab == DanmakuPanelTab.send && Account.instance.loggedIn) {
      unawaited(AccountApi.instance.prewarm().then<void>((_) {}, onError: (Object _) {}));
    }
    try {
      await showGeneralDialog<void>(
        context: context,
        barrierDismissible: true,
        barrierLabel: '关闭弹幕面板',
        barrierColor: Colors.black26,
        transitionDuration: const Duration(milliseconds: 170),
        pageBuilder: (_, __, ___) => DanmakuPanel(
          initialTab: tab, title: _danmakuTitle, episode: '第 $episode 集',
          settings: Store.settings, catalogs: api?.catalogs ?? const {},
          currentSource: _manualDanmaku, canSend: Account.instance.loggedIn,
          isCurrent: () => _sameDanmakuEpisode(generation),
          onSend: (text) => _postDanmaku(generation, text),
          onSource: (label, items) {
            if (!_sameDanmakuEpisode(generation)) return;
            _sourceRevision++;
            _syncDanmakuClock(_controller);
            setState(() {
              _manualDanmaku = label;
              _danmakuLoadStarted = label != null;
              _danmakuStyle = _danmakuStyle.copyWith(enabled: true);
              if (label != null) {
                _feed.external = items;
                _danmakus = _feed.timeline();
                _danmakuKey = UniqueKey();
              }
            });
            if (label == null) {
              unawaited(_loadDanmaku(force: true));
            } else {
              unawaited(_readCommunity(generation));
              _showHint('弹幕已切换 · ${items.length} 条');
            }
          },
        ),
      );
    } finally {
      _danmakuPanelOpen = false;
      api?.dispose();
      if (mounted && !_disposed && _showUi) _autoHideUi();
    }
  }



  /// 弹幕条目（统一类型，来自 B站 或 弹弹play）
  List<DanmakuItem> _danmakus = const [];

  /// 弹幕时间轴只通知弹幕子树，避免每次播放器位置更新都重建整张播放页。
  final ValueNotifier<({int positionMs, bool playing, double speed})> _danmakuClock =
      ValueNotifier((positionMs: 0, playing: false, speed: 1.0));
  int _danmakuGeneration = 0;

  /// 当前是否已置「禁止息屏」（避免重复调用 Win32 API）
  bool _keepScreenOn = false;
  bool _playbackStarting = false;

  /// 本集的弹幕是否已开始加载（保证只加载一次，且与播放后端无关）
  bool _danmakuLoadStarted = false;

  /// 弹幕显示设置（开关 / 透明度 / 字号）
  DanmakuStyle _danmakuStyle = const DanmakuStyle();

  /// 弹幕层 key：换集/换源时用它强制重建，彻底重置时间轴与在场弹幕
  Key _danmakuKey = UniqueKey();

  DanmakuApi _makeDanmakuApi() => DanmakuApi(
        appId: Store.settings.danmakuAppId,
        appSecret: Store.settings.danmakuAppSecret,
        danmuApiBaseUrl: Store.settings.danmakuApiBaseUrl,
      );

  bool get _isAndroid => !kIsWeb && Platform.isAndroid;
  bool get _isWindows => !kIsWeb && Platform.isWindows;
  bool get _episodeAware => _isAndroid || _isWindows;
  bool get _useMediaCache => _isMobile || _isWindows;
  bool _isCurrent(int generation) =>
      mounted && !_disposed &&
      ((!_episodeAware && !_isIos) || generation == _switchGen);
  int get _initialPositionMs =>
      (_episodeAware || _isMobile) && _epSort != widget.episodeSort
          ? 0
          : widget.startPositionMs;
  int get _switchPositionMs => _queuedSeekMs ??
      ((_controller?.position.inMilliseconds ?? 0) > 0
          ? _controller!.position.inMilliseconds
          : (_pendingResumeMs > 0 ? _pendingResumeMs : _initialPositionMs));
  bool get _isIos => !kIsWeb && Platform.isIOS;
  bool get _isMobile => _isAndroid || _isIos;
  static const _iosPlayback = MethodChannel('me.koyome.kchan/ios_playback');
  late final AndroidPlaybackNotification? _playbackNotification = _isAndroid
      ? AndroidPlaybackNotification(widget.subject, _onNotificationCommand)
      : null;
  late final IosSystemPlayback? _iosSystemPlayback = _isIos
      ? IosSystemPlayback(widget.subject, _onIosSystemCommand, poster: widget.poster)
      : null;
  bool _episodeJumpPending = false;
  IosWebViewResolver? _iosResolver;
  bool _iosAirPlay = false;

  void _setKeepScreenOn(bool value) {
    if (_isIos) {
      unawaited(_iosPlayback.invokeMethod<void>('keepAwake', value));
    } else {
      windowCtl.setKeepScreenOn(value);
    }
  }

  /// 【v2.1.12】解析结果缓存：`源名|播放页` → 直链。
  ///
  /// 资源站直链通常有 30 分钟以上有效期，这里缓存 10 分钟。
  /// 命中后跳过「跑页面 JS」这一步，同一集重播接近秒开。
  static final Map<
      String,
      ({PlayInfo info, String via, int at})>
      _resolveCache = {};
  static const int _resolveTtlMs = 10 * 60 * 1000;

  @override
  void initState() {
    super.initState();
    _rule = widget.rule;
    _pageUrl = widget.pageUrl;
    _epTitle = widget.episodeTitle;
    _epSort = widget.episodeSort;
    _epId = widget.episodeId;
    _lineIndex = widget.startLineIndex.clamp(
        0, _lines.isEmpty ? 0 : _lines.length - 1);
    widget.bangumiEpisodes?.then((episodes) {
      if (!mounted || episodes.isEmpty) return;
      setState(() {
        _bangumiEpisodes = episodes;
        _titledLine = null;
      });
      _playbackNotification?.updateEpisode(_notificationEpisode);
      final controller = _controller;
      if (controller != null) _syncIosSystemPlayback(controller);
    }, onError: (Object _) {});
    _lifecycle.state = WidgetsBinding.instance.lifecycleState;
    if (SuperResolution.supported) {
      unawaited(SuperResolution.ensureReady());
    }
    if (_isMobile) {
      _volume = Store.settings.playerVolume ?? 1.0;
      _muted = _volume <= 0.001;
      _applyScreenLevel();
    }
    WidgetsBinding.instance.addObserver(_lifecycle);
    _lifecycle.onPause = () {
      _cancelKeySeek();
      _footprintRevision++;
      _saveProgress();
      if (_isMobile) {
        _onMobileInactive();
        // A suspended process may not get another turn of the save timer.
        unawaited(Store.progress.flush());
        unawaited(Store.history.flush());
      }
    };
    if (_isMobile) _lifecycle.onResume = _onMobileResume;
    // 【v2.0.0】弹幕调度器与显示设置必须在 boot 之前就绪：
    // `_loadDanmaku()` 在起播成功后立即调用，那时如果 `_danmakuApi` 还是
    // `late` 未初始化的状态，会抛 LateInitializationError。
    // （实测踩过：弹幕整体加载失败，但播放不受影响 —— 因为调用处有兜底。）
    _danmakuApi = _makeDanmakuApi();
    _danmakus = widget.offlineDanmaku;
    _danmakuStyle = DanmakuStyle(
      enabled: Store.settings.danmakuEnabled,
      opacity: Store.settings.danmakuOpacity,
      fontSize: Store.settings.danmakuFontSize,
      followVideoSpeed: _isMobile && Store.settings.danmakuFollowSpeed,
      showTop: !_isMobile || Store.settings.danmakuShowTop,
      showBottom: !_isMobile || Store.settings.danmakuShowBottom,
      blockedWords: _isMobile ? Store.settings.danmakuBlockedWords : const [],
    );
    if (_isMobile) Store.settings.addListener(_onDanmakuPreferencesChanged);
    // 【快捷键】全局提前接管键盘事件（见 `_keyFocus` 处的说明）
    FocusManager.instance.addEarlyKeyEventHandler(_onGlobalKey);
    // ═══════════════════════════════════════════════════════════════════
    // 【v2.1.16】移动端媒体磁盘缓存
    //
    // 打开本地代理后，HLS 分片会落盘到应用私有目录：
    //   · 换线路 / 重进播放 / 看门狗重建播放器 → 已下载分片不再重下；
    //   · 进度条的「已缓存」层直接用这里的数据算，比 mpv 的窗口更准。
    // 任何一步失败都自动退回直连（`MediaCache.prepare` 内部兜底）。
    // ═══════════════════════════════════════════════════════════════════
    if (_useMediaCache) {
      MediaCache.enabled = true;
      unawaited(MediaCache.instance.ensureStarted());
    }
    _boot();
  }

  final _foregroundRecovery = ForegroundPlaybackRecovery();
  Timer? _playbackErrorTimer;
  bool _resumeOnReturn = false;
  bool get _canProbePlayerUi => !_isMobile || _lifecycle.state == null ||
      _lifecycle.state == AppLifecycleState.resumed;
  bool get _inBackground => _isMobile && !_iosAirPlay &&
      (_lifecycle.state == AppLifecycleState.paused ||
       _lifecycle.state == AppLifecycleState.hidden ||
       _lifecycle.state == AppLifecycleState.detached);

  // Only sample system brightness in follow mode. A late read must not
  // overwrite a gesture, another foreground transition or a slider change.
  Future<void> _sampleScreen() async {
    final revision = ++_lightRevision;
    final value = await ScreenBrightness.current();
    if (mounted && !_disposed && revision == _lightRevision && value != null &&
        Store.settings.playerBrightness == null) {
      setState(() => _brightness = value.toDouble().clamp(1.0, 100.0));
    }
  }

  void _applyScreenLevel() {
    if (!_brightnessSupported || _inBackground) return;
    final level = Store.settings.playerBrightness;
    if (level == null) {
      unawaited(_sampleScreen());
    } else {
      _lightRevision++;
      _brightness = level;
      unawaited(ScreenBrightness.set(level));
    }
  }

  void _previewLight(double? value) {
    if (_disposed || !mounted) return;
    _lightRevision++;
    if (value == null) {
      unawaited(ScreenBrightness.reset().then((_) {
        if (mounted && !_disposed) return _sampleScreen();
      }));
    } else {
      setState(() => _brightness = value);
      if (!_inBackground) unawaited(ScreenBrightness.set(value));
    }
  }

  void _onMobileInactive() {
    _lightRevision++;
    if (_lifecycle.state == AppLifecycleState.paused) {
      unawaited(ScreenBrightness.reset());
    }
    _foregroundRecovery.cancel();
    _outWatchdog?.cancel();
    _rangeTimer?.cancel();
    if (_isIos) _resetSrDropSamples();
    if (_seekDragging) setState(() => _seekDragging = false);
    _timelineDragging = false;
    _onLongPressEnd();
    if (_lifecycle.state != AppLifecycleState.paused) return;
    if (_keepScreenOn) {
      _keepScreenOn = false;
      _setKeepScreenOn(false);
    }
    final c = _controller;
    if (!_inBackground || c == null || _stage != _Stage.playing) return;
    if (_autoNextTimer?.isActive == true) {
      _autoNextTimer?.cancel();
      _completedHandled = false;
    }
    // A system pause must not overwrite the last explicit play/pause command.
    _resumeOnReturn = _playbackRequested && !c.isCompleted;
    if (_resumeOnReturn || c.isPlaying) {
      unawaited(c.pause().catchError((Object e) {
        kLog('[播放] 切到后台暂停失败：$e');
      }));
    }
  }

  void _onMobileResume() {
    if (!mounted || _disposed) return;
    _applyScreenLevel();
    final c = _controller;
    final resume = _resumeOnReturn;
    _resumeOnReturn = false;
    if (c == null || _stage != _Stage.playing) return;
    _startOutputWatchdog();
    _startRangePolling();
    if (c.isPlaying && !_keepScreenOn) {
      _keepScreenOn = true;
      _setKeepScreenOn(true);
    }
    if (!_playbackRequested || _iosAirPlay) return;
    if (c.hasError) {
      unawaited(_onPlaybackError(c.errorText ?? '播放中断', c, _switchGen));
    } else if (c.isCompleted) {
      _onCompleted(c, _switchGen);
    } else if (resume) {
      _watchResumedPlayback(c);
      unawaited(_playMobile(c, _switchGen));
    }
  }

  void _watchResumedPlayback(VideoHandle c) {
    if (!_isMobile || _iosAirPlay || !_canProbePlayerUi) return;
    final generation = _switchGen;
    final saved = _lastKnownPosMs;
    _foregroundRecovery.watch(
      active: () => _isCurrent(generation) && identical(_controller, c) &&
          _stage == _Stage.playing && _canProbePlayerUi && _playbackRequested &&
          !_seekDragging && !_srSwitching && !_recovering && !_iosAirPlay &&
          !identical(_resumeController, c) && !c.isCompleted && !c.hasError,
      position: () => c.position,
      buffering: () => c.isBuffering,
      seek: () async {
        final position = c.position > Duration.zero
            ? c.position : Duration(milliseconds: saved);
        if (position <= Duration.zero || (c.duration > Duration.zero && position >= c.duration)) return;
        _markSeek();
        if (identical(_controller, c)) await _input?.jump(position);
      },
      play: c.play,
      restart: () => unawaited(_onPlaybackError('返回前台后播放进度停止', c, generation)),
    );
  }

  // ───────────────────── 键盘快捷键 ─────────────────────

  /// 切换弹幕显示（左下角按钮 / `D` 键共用）
  ///
  /// 【v2.0.0 修「弹幕能开不能关」】
  /// 原先存在**两个互不相干的状态**：
  ///   · `_danmakuVisible` —— 按钮与 `D` 键改的是它，但它只用于图标显隐；
  ///   · `_danmakuStyle.enabled` —— `DanmakuLayer` 真正读取的就是它。
  /// 两者从不同步，而 `DanmakuLayer.didUpdateWidget` 只在「样式变化」时
  /// 调 `controller.updateOption()`，样式没变 → 弹幕照旧 → 关不掉。
  ///
  /// 现在合并为单一事实来源，切换后就地更新 `_danmakuStyle`，
  /// 由 `didUpdateWidget` → `_applyStyle()` → `hideScroll/hideTop/hideBottom`
  /// 真正隐藏/恢复。
  void _toggleDanmaku() {
    final on = !_danmakuStyle.enabled;
    if (on) {
      if (_isMobile) _syncDanmakuClock(_controller);
      if (!widget.offline) {
        unawaited(_loadDanmaku(force: true));
      }
    }
    setState(() {
      _danmakuStyle = _danmakuStyle.copyWith(enabled: on);
    });
    _showHint(on ? '弹幕：开' : '弹幕：关');
  }

  void _syncDanmakuClock(VideoHandle? controller) {
    final next = (
      positionMs: controller?.position.inMilliseconds ?? 0,
      playing: (controller?.isPlaying ?? false) &&
          (!_isMobile || !(controller?.isBuffering ?? false)),
      speed: _isMobile ? (controller?.speed ?? 1.0) : 1.0,
    );
    if (next != _danmakuClock.value) _danmakuClock.value = next;
  }

  void _onDanmakuPreferencesChanged() {
    final settings = Store.settings;
    final style = _danmakuStyle;
    if (!mounted || (style.followVideoSpeed == settings.danmakuFollowSpeed &&
        style.showTop == settings.danmakuShowTop &&
        style.showBottom == settings.danmakuShowBottom &&
        style.fontSize == settings.danmakuFontSize &&
        style.opacity == settings.danmakuOpacity &&
        identical(style.blockedWords, settings.danmakuBlockedWords))) return;
    setState(() {
      _danmakuStyle = style.copyWith(
        followVideoSpeed: settings.danmakuFollowSpeed,
        showTop: settings.danmakuShowTop,
        showBottom: settings.danmakuShowBottom,
        blockedWords: settings.danmakuBlockedWords,
        fontSize: settings.danmakuFontSize,
        opacity: settings.danmakuOpacity,
      );
    });
  }

  bool _e2eToggleDone = false;

  /// 【自检】`KCHAN_E2E_DANMAKU_TOGGLE=1` 时，起播 12 秒后自动关一次、
  /// 18 秒后再开，用于验证「关得掉、开得回来」。
  ///
  /// 是否真的生效看两行日志：
  ///   `[自检] 弹幕开关 → 关`（页面状态）
  ///   `[弹幕] 显示开关 → 关`（DanmakuLayer 真正下发给渲染库）
  /// 后者缺失就说明状态没传到渲染层 —— 正是原 bug 的形态。
  void _e2eDanmakuToggle() {
    if (_e2eToggleDone) return;
    if (Platform.environment['KCHAN_E2E_DANMAKU_TOGGLE'] != '1') return;
    _e2eToggleDone = true;
    Timer(const Duration(seconds: 12), () {
      if (!mounted) return;
      kLog('[自检] 弹幕开关 → 关（切换前 enabled=${_danmakuStyle.enabled}）');
      _toggleDanmaku();
      kLog('[自检] 切换后 enabled=${_danmakuStyle.enabled}');
    });
    Timer(const Duration(seconds: 18), () {
      if (!mounted) return;
      kLog('[自检] 弹幕开关 → 开（切换前 enabled=${_danmakuStyle.enabled}）');
      _toggleDanmaku();
      kLog('[自检] 切换后 enabled=${_danmakuStyle.enabled}');
    });
  }

  /// 屏幕中央短暂提示（快捷键反馈）
  void _showHint(String text) {
    _hintTimer?.cancel();
    setState(() => _hint = text);
    _hintTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) setState(() => _hint = null);
    });
  }

  void _cancelKeySeek() {
    _keySeekFast = false;
    _keySeekTimer?.cancel();
    _keySeekTimer = null;
  }

  /// 桌面端全局键盘事件入口（对齐 Kazumi `PlayerKeyboardShortcuts`）。
  ///
  /// 由 `FocusManager.addEarlyKeyEventHandler` 调用 —— 在焦点树之前执行，
  /// 因此输入法与聚焦控件都抢不走按键。
  ///
  /// 必须做的「该不该处理」判断（照抄 Kazumi 的 `_shouldHandleShortcut`）：
  ///   - 底层路由不是当前页（比如弹了对话框）→ 不处理；
  ///   - 焦点在文本框里（用户正在输入）→ 不处理，否则打字会触发播放操作。
  KeyEventResult _onGlobalKey(KeyEvent event) {
    if (!mounted) return KeyEventResult.ignored;
    // 弹了对话框/底部面板时让它们自己处理（Esc 关面板等）
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) {
      _cancelKeySeek();
      return KeyEventResult.ignored;
    }
    // 正在文本框里打字 → 不抢按键
    final focus = FocusManager.instance.primaryFocus;
    final fctx = focus?.context;
    if (fctx != null &&
        (fctx.widget is EditableText ||
            fctx.findAncestorWidgetOfExactType<EditableText>() != null)) {
      _cancelKeySeek();
      return KeyEventResult.ignored;
    }
    return _onKey(event);
  }

  /// 桌面端键盘事件处理（键位映射本体）
  KeyEventResult _onKey(KeyEvent event) {
    // 只响应按下；重复事件里只有 ←/→ 需要（长按加速），单独处理
    final key = event.logicalKey;
    if (event is KeyUpEvent) {
      if (key == LogicalKeyboardKey.arrowRight && _keySeekFast) {
        _cancelKeySeek();
      }
      return KeyEventResult.ignored;
    }
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final repeat = event is KeyRepeatEvent;

    if (_locked) {
      _cancelKeySeek();
      if (key == LogicalKeyboardKey.escape) {
        if (repeat) return KeyEventResult.handled;
        if (_windowFullscreen) {
          _toggleFullscreen();
        } else {
          setState(() => _locked = false);
          _showHint('已解锁');
        }
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.keyL) {
        if (repeat) return KeyEventResult.handled;
        setState(() => _locked = false);
        _showHint('已解锁');
        return KeyEventResult.handled;
      }
      return KeyEventResult.handled;
    }

    if (_stage != _Stage.playing &&
        key != LogicalKeyboardKey.escape &&
        key != LogicalKeyboardKey.backspace &&
        key != LogicalKeyboardKey.keyF &&
        key != LogicalKeyboardKey.f11) {
      _cancelKeySeek();
      return KeyEventResult.ignored;
    }

    switch (key) {
      case LogicalKeyboardKey.space:
      case LogicalKeyboardKey.mediaPlayPause:
        if (repeat) return KeyEventResult.handled;
        _togglePlayPause();
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowRight:
        if (repeat) return KeyEventResult.handled;
        _seekRelative(const Duration(seconds: 5));
        // 长按 → 连续快进（忽略系统 KeyRepeatEvent，避免与 220ms 定时器双重叠加）
        _keySeekFast = true;
        _keySeekTimer?.cancel();
        _keySeekTimer = Timer.periodic(const Duration(milliseconds: 220), (_) {
          if (mounted && _keySeekFast && !_locked && _stage == _Stage.playing) {
            _seekRelative(const Duration(seconds: 5));
          } else {
            _cancelKeySeek();
          }
        });
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowLeft:
        _seekRelative(const Duration(seconds: -5));
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
        _changeVolume(0.05);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowDown:
        _changeVolume(-0.05);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.keyM:
        if (repeat) return KeyEventResult.handled;
        _toggleMute();
        return KeyEventResult.handled;
      case LogicalKeyboardKey.keyN:
        if (repeat) return KeyEventResult.handled;
        _jumpEpisode(1);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.keyP:
        if (repeat) return KeyEventResult.handled;
        _jumpEpisode(-1);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.keyF:
        if (repeat) return KeyEventResult.handled;
        _toggleFullscreen();
        return KeyEventResult.handled;
      // F11：Windows 上「全屏」的通用键位（浏览器/播放器都是它）。
      // 与 F、控制条上的全屏按钮等价。
      case LogicalKeyboardKey.f11:
        if (repeat) return KeyEventResult.handled;
        _toggleFullscreen();
        return KeyEventResult.handled;      case LogicalKeyboardKey.escape:
        if (repeat) return KeyEventResult.handled;
        if (_windowFullscreen) {
          _toggleFullscreen();
        } else if (_locked) {
          setState(() => _locked = false);
          _showHint('已解锁');
        } else if (_webviewFullscreen) {
          setState(() => _webviewFullscreen = false);
        } else {
          _closePlayer();
        }
        return KeyEventResult.handled;
      case LogicalKeyboardKey.backspace:
        // Windows 用户习惯：Backspace = 返回上一页
        if (repeat) return KeyEventResult.handled;
        if (_windowFullscreen) {
          _toggleFullscreen();
        } else {
          _closePlayer();
        }
        return KeyEventResult.handled;
      case LogicalKeyboardKey.keyD:
        if (repeat) return KeyEventResult.handled;
        // 与右上角按钮共用同一实现，避免两处状态再次分叉
        _toggleDanmaku();
        return KeyEventResult.handled;
      case LogicalKeyboardKey.keyX:
        _stepSpeed(1);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.keyZ:
        _stepSpeed(-1);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.digit1:
        _setSpeed(1.0);
        _showHint('倍速 1.0x');
        return KeyEventResult.handled;
      case LogicalKeyboardKey.digit2:
        _setSpeed(2.0);
        _showHint('倍速 2.0x');
        return KeyEventResult.handled;
      case LogicalKeyboardKey.digit3:
        _setSpeed(3.0);
        _showHint('倍速 3.0x');
        return KeyEventResult.handled;
      case LogicalKeyboardKey.keyL:
        if (repeat) return KeyEventResult.handled;
        setState(() => _locked = !_locked);
        _showHint(_locked ? '已锁定' : '已解锁');
        return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _togglePlayPause() {
    final c = _controller;
    if (c == null) return;
    final play = !c.isPlaying || c.isCompleted;
    final advancing = play && _willAdvanceFromEnd(c);
    unawaited(_setPlaying(c, play));
    if (!advancing) _showHint(play ? '播放中' : '已暂停');
  }

  bool _willAdvanceFromEnd(VideoHandle c) =>
      _isMobile && c.isCompleted && _autoNextTimer?.isActive == true;

  Future<void> _setPlaying(VideoHandle c, bool play, {bool fromSystem = false}) async {
    if (_stage != _Stage.playing || !identical(_controller, c)) return;
    if (play && _willAdvanceFromEnd(c)) {
      await _jumpEpisode(1);
      return;
    }
    if (play && c.isCompleted) _completedHandled = false;
    if (!play) _autoNextTimer?.cancel();
    _playbackRequested = play;
    _foregroundRecovery.cancel();
    _resumeOnReturn = play && _inBackground;
    if (_resumeOnReturn && !fromSystem) return;
    try {
      if (play) {
        if (_isMobile && c.hasError) {
          await _onPlaybackError(c.errorText ?? '播放中断', c, _switchGen);
          return;
        }
        if (_isMobile && !c.isPlaying && !c.isCompleted) _watchResumedPlayback(c);
        await c.play();
      } else {
        await c.pause();
        _saveProgress(force: true);
        unawaited(Store.progress.flush());
        unawaited(Store.history.flush());
      }
    } catch (error) {
      kLog('[播放] 播放控制失败：$error');
    }
  }

  String get _notificationEpisode {
    final sort = _epSort == _epSort.roundToDouble()
        ? _epSort.toStringAsFixed(0)
        : _epSort.toString();
    final title = _currentEpisodeTitle;
    final number = '第 $sort 集';
    if (title.isEmpty || title.replaceAll(' ', '') == number.replaceAll(' ', '')) {
      return number;
    }
    return '$number · $title';
  }

  void _showPlaybackNotification(VideoHandle controller, int generation) {
    final notification = _playbackNotification;
    if (notification == null || controller.hasError) return;
    final source = _rule?.name.trim() ?? '';
    final line = [source, if (_lines.isNotEmpty || source.isEmpty) _lineName]
        .where((part) => part.isNotEmpty)
        .join(' / ');
    notification.show(
      generation: generation,
      episode: _notificationEpisode,
      source: line,
      playing: controller.isPlaying && !controller.isCompleted,
      buffering: controller.isBuffering,
      canSkip: _canSkipForSystem,
    );
  }

  bool get _canSkipForSystem => widget.crossEpisode != null ||
      (_rule != null &&
          (_currentEpisodes.any((episode) => episode.sort > _epSort) ||
              _lines.any((line) => line.episodes.any((episode) => episode.sort == _epSort + 1))));

  void _syncIosSystemPlayback(VideoHandle controller) {
    final system = _iosSystemPlayback;
    if (system == null || _stage != _Stage.playing || controller.hasError) return;
    system.sync((
      episode: _notificationEpisode,
      positionMs: controller.position.inMilliseconds,
      durationMs: controller.duration.inMilliseconds,
      speed: controller.speed,
      playing: controller.isPlaying && !controller.isCompleted,
      buffering: controller.isBuffering,
      canNext: _canSkipForSystem,
      canPrevious: (_epSort > 1 && widget.crossEpisode != null) ||
          _currentEpisodes.any((episode) => episode.sort < _epSort) ||
          _lines.any((line) => line.episodes.any((episode) => episode.sort == _epSort - 1)),
    ));
  }

  Future<void> _onIosSystemCommand(String command, int generation, int? positionMs) async {
    final controller = _controller;
    if (!_isCurrent(generation) || generation != _switchGen ||
        _stage != _Stage.playing || controller == null) {
      return;
    }
    if (command == 'seek' && positionMs != null) {
      _performUserSeek(controller, Duration(milliseconds: positionMs));
      if (identical(_controller, controller)) _syncIosSystemPlayback(controller);
      return;
    }
    await _onNotificationCommand(command, generation);
    if (identical(_controller, controller)) _syncIosSystemPlayback(controller);
  }

  Future<void> _onNotificationCommand(String command, int generation) async {
    final controller = _controller;
    if (!_isCurrent(generation) || _stage != _Stage.playing || controller == null) return;
    try {
      switch (command) {
        case 'play':
          await _setPlaying(controller, true, fromSystem: true);
        case 'pause':
          await _setPlaying(controller, false);
        case 'previous':
        case 'next':
          await _jumpEpisode(command == 'previous' ? -1 : 1);
      }
    } catch (error) {
      kLog('[播放通知] 操作失败：$error');
    }
  }

  void _seekRelative(Duration delta) {
    PlaybackProbe.log('SEEK', 'user relative ${delta.inMilliseconds}ms');
    final c = _controller;
    if (c == null || !c.initialized) return;
    final target = _clampUserSeek(c, c.position + delta);
    _performUserSeek(c, target);
    _showHint('${delta.isNegative ? "◀" : "▶"} ${_fmt(target)} / ${_fmt(c.duration)}');
  }

  void _changeVolume(double delta) {
    _setVolumeLevel((_volume + delta).clamp(0.0, 1.0));
  }

  void _setVolumeLevel(double v, {bool hint = true}) {
    _volume = v;
    _muted = v <= 0.001;
    try {
      _controller?.setVolume(v);
    } catch (_) {}
    if (mounted) setState(() {});
    if (hint) _showHint('音量 ${(v * 100).round()}%');
  }

  void _toggleMute() {
    if (_muted) {
      _setVolumeLevel(_lastVolumeBeforeMute <= 0.001 ? 1.0 : _lastVolumeBeforeMute);
    } else {
      _lastVolumeBeforeMute = _volume;
      _setVolumeLevel(0);
    }
  }

  /// 倍速步进（X 加 / Z 减），按 `_speedPresets` 档位走
  Future<void> _stepSpeed(int dir) async {
    final cur = _controller?.speed ?? 1.0;
    var idx = _speedPresets.indexWhere((s) => (s - cur).abs() < 0.001);
    if (idx < 0) {
      // 当前不在档位上：找最接近的档
      idx = 0;
      for (var i = 0; i < _speedPresets.length; i++) {
        if (_speedPresets[i] <= cur) idx = i;
      }
    }
    final next = (idx + dir).clamp(0, _speedPresets.length - 1);
    final v = _speedPresets[next];
    await _setSpeed(v);
    _showHint('倍速 ${v}x');
  }

  /// 全屏切换。
  ///
  /// 【v1.9.3 · Windows 真全屏】旧实现在桌面端只弹一句
  /// 「请用窗口最大化（F11/双击标题栏）」—— 等于没实现，用户明确说过
  /// 「不能全屏幕模式播放……这些基本的都不能少」。
  ///
  /// 现在桌面端走 `window_ctl.dart`（**纯 Dart FFI 调 user32**，
  /// 不需要改 C++、也就不受本机 MinGW 工具链损坏的影响）：
  /// 去掉标题栏 + 覆盖所在显示器；全屏时同时隐藏我们的控制层，
  /// 按 Esc / F 退出并还原窗口样式。
  void _toggleFullscreen() {
    // 【v1.9.5 诊断】把每次调用与结果都记下来。
    // 之前用户反馈「还是不能全屏」，但日志里一条都没有 —— 无法判断到底是
    // 「按钮/按键没触发」还是「FFI 调了但没生效」。现在每一步都有记录。
    kLog('[全屏] 触发：android=${Platform.isAndroid} windows=${Platform.isWindows} '
        'isAndroid=$_isAndroid landscape=$_landscape '
        'windowFullscreen=$_windowFullscreen');
    if (_isAndroid || (!kIsWeb && Platform.isIOS)) {
      _toggleOrientation();
      _showHint(_landscape ? '竖屏' : '全屏');
      kLog('[全屏] 移动端 → 切横屏，landscape 现在=$_landscape');
      return;
    }
    // 桌面端
    final ok = windowCtl.toggleFullscreen();
    kLog('[全屏] windowCtl.toggleFullscreen() → $ok，'
        'isFullscreen=${windowCtl.isFullscreen}');
    if (!ok) {
      // FFI 不可用（非 Windows / 取窗口句柄失败）：退化为最大化
      final m = windowCtl.maximize();
      kLog('[全屏] 全屏失败 → 回退最大化=$m');
      _showHint(m ? '已最大化（全屏不可用）' : '当前平台不支持全屏');
      return;
    }
    setState(() {
      _windowFullscreen = windowCtl.isFullscreen;
      _showUi = true;
    });
    _showHint(_windowFullscreen ? '全屏（按 F 或 Esc 退出）' : '已退出全屏');
    _autoHideUi();
  }

  /// 【自检】`KCHAN_E2E_FULLSCREEN=1` 时，页面打开后自动进一次全屏。
  ///
  /// 为什么需要：自动化环境里**按键注入不可靠** ——
  /// `PostMessage` 到不了 Flutter 的键盘事件层、中文输入法会截走真实按键，
  /// 所以「全屏到底有没有生效」一直没法自动验证（这也是前几轮反复出问题的原因）。
  /// 这个钩子让脚本能触发全屏，从而用**截图 + 几何数据**确认结果。
  ///
  /// 【必须只跑一次】`_startPlayback()` 会被调用多次（重试、换线路、跨源切换），
  /// 早期版本没做幂等 → 钩子反复触发 → 全屏被开了又关，
  /// 验证时看起来就像「全屏坏掉了」。用 [_e2eFullscreenDone] 锁住。
  bool _e2eFullscreenDone = false;

  void _e2eAutoFullscreen() {
    if (_e2eFullscreenDone) return;
    final mode = Platform.environment['KCHAN_E2E_FULLSCREEN'];
    if (mode == null || mode.isEmpty) return;
    _e2eFullscreenDone = true;
    unawaited(Future<void>.delayed(const Duration(milliseconds: 2000), () async {
      if (!mounted) return;
      kLog('[自检] 进入前窗口状态');
      windowCtl.logGeometry(tag: '进入前');
      kLog('[自检] 自动触发全屏');
      _toggleFullscreen();
      if (mode != 'roundtrip') return;
      await Future<void>.delayed(const Duration(seconds: 4));
      if (!mounted) return;
      kLog('[自检] 自动退出全屏（验证还原）');
      windowCtl.logGeometry(tag: '退出前');
      _toggleFullscreen();
      await Future<void>.delayed(const Duration(seconds: 2));
      if (!mounted) return;
      windowCtl.logGeometry(tag: '还原后');
      kLog('[自检] 往返测试完成');
    }));
  }

  /// 桌面端是否处于窗口全屏
  bool _windowFullscreen = false;

  final _lifecycle = _LifecycleListener();

  // ───────────────────── 引导流程 ─────────────────────

  /// 本次播放会话已尝试过的源（防重复；解析失败、播放失败都会累积，
  /// 供「自动跨源切换」按顺序找到下一个没试过的源）。
  final Set<String> _triedSources = {};
  XfdmPlaybackRateLimit? _sourceRateLimit;
  String? _sefunError;
  String? _adFilterError;

  Future<void> _boot({
    String? overridePageUrl,
    KazumiRule? overrideRule,
    bool freshAttempt = false,
    bool forceResolve = false,
  }) async {
    if ((_episodeAware || _isMobile) && forceResolve) {
      if (_isMobile && _stage == _Stage.playing) {
        _saveProgress();
        final duration = _controller?.duration.inMilliseconds ?? 0;
        if (duration > 0) _pendingDurationMs = duration;
        _pendingResumeMs = _controller == null ? _switchPositionMs : _recoveryPosition(_controller!);
      }
      final generation = ++_switchGen;
      _autoRetried = false;
      _preflightRetried = false;
      _sameSourceRetry.reset();
      _retryWithNative = null;
      _invalidateResolvedMedia(overrideRule ?? _rule, overridePageUrl ?? _pageUrl);
      if (_isMobile) {
        setState(() {
          _stage = _Stage.resolving;
          _statusText = '正在重试当前线路…';
        });
      }
      await Future.wait<void>([
        _stopResolverWebView(),
        if (_isAndroid) AndroidSniffer.close(),
        if (_isMobile) _releaseMobilePlayer(),
      ]);
      if (!_isCurrent(generation)) return;
    }
    final generation = _switchGen;
    final pageUrl = overridePageUrl ?? _pageUrl;
    final rule = overrideRule ?? _rule;
    _sourceRateLimit = null;
    _sefunError = null;
    _adFilterError = null;

    if (freshAttempt) _triedSources.clear();
    if (rule != null) _triedSources.add(rule.name);

    // 【自检】`KCHAN_E2E_PLAY_URL=<直链>` —— 直接播该地址，完全绕过线路解析。
    //
    // 用途：验证弹幕开关、看门狗、防息屏时，不该被「解析源恰好挂了」干扰
    // （实测某些时段资源站集体不可达，导致所有依赖起播的验证都跑不起来）。
    //
    // 【注意】这里也要先触发弹幕加载 —— 否则走这条捷径时弹幕根本不会加载
    // （踩过：验证弹幕开关却看不到 [弹幕] 日志，误以为开关修复坏了）。
    final e2eUrl = Platform.environment['KCHAN_E2E_PLAY_URL'];
    if (e2eUrl != null && e2eUrl.isNotEmpty) {
      kLog('[自检] 使用 KCHAN_E2E_PLAY_URL 直接起播，跳过解析');
      unawaited(_loadDanmaku());
      await _startPlayback(PlayInfo(url: e2eUrl));
      return;
    }

    // 在线续播优先用剧集页重新解析，旧直链可能已经过期。
    final savedAddress = widget.playUrl;
    final savedGiriPage = savedAddress != null && isGiriPlayerPage(savedAddress);
    final savedUrl = savedGiriPage ? giriEpisodeMediaUrl(savedAddress) : savedAddress;
    if (savedUrl != null && savedUrl.isNotEmpty && overridePageUrl == null &&
        (widget.offline || !_isMobile || rule == null || (pageUrl ?? '').isEmpty)) {
      final savedType = mediaTypeForUrl(savedUrl) ?? 'video/mp4';
      var started = false;
      try {
        started = await _startPlayback(PlayInfo(
          url: savedUrl,
          type: savedType,
          urlIsCanonical: savedGiriPage,
          headers: savedGiriPage
              ? {'Referer': savedType == hlsMediaType
                  ? 'https://pl.girigirilove.com/' : 'https://ani.girigirilove.com/'}
              : const {},
        ));
      } catch (_) {
        if (!_isMobile) rethrow;
      }
      if (!started && _isCurrent(generation) && (_isMobile || widget.offline)) {
        await _failover(reason: widget.offline ? '无法播放这集本地视频' : '上次的播放地址已不可用');
      }
      return;
    }

    if (pageUrl == null || pageUrl.isEmpty || rule == null) {
      await _failover(reason: '缺少播放页地址或播放源');
      return;
    }

    setState(() {
      _stage = _Stage.resolving;
      _error = null;
      _statusText = '解析播放地址…';
    });

    var ok = await _resolveAndPlay(rule, pageUrl);
    if (!_isCurrent(generation)) return;
    // 【v1.5.0 · 自动重试】首个源解析失败时，隔 1.5s 自动重试一次再考虑换源
    // （站点抽风/CDP 冷启动导致的失败，重试一次大概率恢复——Kazumi 靠手动
    //   刷新解决的场景，这里自动做掉）。
    // 【v2.1.19】SPA 源（sorani 等）**不做同源重试**：
    // 实测同一页面重试只会再等一整个超时（16s），结果一模一样，
    // 用户却要多等 16 秒才能切到别的线路。
    final spaRule =
        rule.chapterMode == 'api' && !rule.chapterApiConfig.request.isEmpty;
    final fastIosSource = _isIos &&
        (isDirectVideoSource(rule.name) || isXfdmPlayPage(pageUrl) ||
         isSefunEpisode(pageUrl));
    if (!ok && !_isMobile && mounted && !_autoRetried && !spaRule && !fastIosSource &&
        _sourceRateLimit == null) {
      _autoRetried = true;
      setState(() => _statusText = '解析失败，自动重试中…');
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      if (!_isCurrent(generation)) return;
      ok = await _resolveAndPlay(rule, pageUrl);
    }
    if (ok || !_isCurrent(generation)) return;
    await _failover();
  }

  /// 本次会话是否已做过一次「同源自動重试」（换源/换集时重置）
  bool _autoRetried = false;

  /// 解析 + 播放一步完成。返回 true 表示「已经在播或已交给 WebView 播」，
  /// false 表示这条路走不通，应该换下一个源。
  /// 【v2.1.12】解析结果上报给 SourceHealth：
  /// 播放解析是最影响体感的一环，成功/失败都要参与线路排序。
  Future<bool> _resolveAndPlay(KazumiRule rule, String pageUrl) async {
    final generation = _switchGen;
    final sw = Stopwatch()..start();
    var ok = false;
    try {
      ok = await _resolveAndPlayInner(rule, pageUrl);
      return ok;
    } finally {
      sw.stop();
      if (!_isCurrent(generation)) {
        kLog('[播放] 已取消旧解析：${rule.name}');
      } else if (ok) {
        SourceHealth.reportSuccess(rule.name, sw.elapsedMilliseconds);
      } else if (loginSiteForEpisode(pageUrl) == null ||
          _sefunError != loginMessage(pageUrl)) {
        SourceHealth.reportFailure(rule.name);
      }
    }
  }

  Future<bool> _resolveAndPlayInner(KazumiRule rule, String pageUrl) async {
    final gen = _switchGen;
    final sefun = _isIos && isSefunEpisode(pageUrl);
    _playStartSw = Stopwatch()..start();
    // 【v2.1.12】先看解析缓存：同一集重播直接复用直链，跳过整个解析。
    final ck = '${rule.name}|$pageUrl';
    final cached = _resolveCache[ck];
    if (cached != null) {
      final now = DateTime.now().millisecondsSinceEpoch;
      final expiry = cached.info.expiresAtMs;
      final ttl = sefun ? 45000 : _resolveTtlMs;
      if (now - cached.at < ttl &&
          mediaUrlIsFresh(expiry, now)) {
        kLog('[播放] 命中解析缓存（${rule.name}），直接起播');
        var ok = false;
        try {
          ok = await _startPlayback(cached.info, via: '解析缓存/${cached.via}');
        } catch (error) {
          if (!_episodeAware && !_isIos) rethrow;
          kLog('[播放] 缓存直链起播失败：$error');
        }
        if (!_isCurrent(gen)) return false;
        if (ok) return true;
      }
      _resolveCache.remove(ck);
      kLog('[播放] 缓存地址不可用，重新解析');
    }

    // 【v2.1.12】开始新一轮解析前，先把现有播放器停住。
    // 否则「旧播放器 + 新播放器 + 站点 WebView」会同时出声 → 声音重叠。
    try {
      await _controller?.pause().timeout(const Duration(seconds: 6));
    } catch (_) {}

    if (!_isCurrent(gen)) return false;

    final sefunPlan = _isMobile && isSefunEpisode(pageUrl)
        ? SefunEpisodePlan(pageUrl, _lines.expand((line) => line.episodes)
            .where((episode) => episode.sort == _epSort)
            .map((episode) => episode.pageUrl))
        : null;
    final iosResolver = _isIos ? IosWebViewResolver(sefunPlan: sefunPlan) : null;
    if (iosResolver != null) {
      await _iosResolver?.close();
      if (!mounted || _disposed || gen != _switchGen) return false;
      _iosResolver = iosResolver;
    }
    final webview = createWebViewResolver(
      iosResolver: iosResolver,
      androidControllerFactory: _isAndroid ? () => _ensureWebView(gen) : null,
      forwardRequestHeaders: _isAndroid,
      preferHls: !isDirectVideoSource(rule.name) && !isMp4PlaybackSource(rule.name),
    );
    if (webview is AndroidWebViewResolver) _androidResolver = webview;
    if (webview is EdgeCdpResolver) _edgeResolver = webview;
    final adLabel = _isMobile ? _adLabel : null;
    final resolver = PlayResolver(
      webview: webview,
      sefunPlan: sefunPlan,
      onAdRemoval: (removal) {
        if (_isCurrent(gen) && Store.settings.adFilterEnabled) {
          Store.adRemovals.record(adLabel, removal);
        }
      },
      iosPlayback: _isIos,
      isCancelled: _episodeAware || _isIos ? () => !_isCurrent(gen) : null,
    );
    _resolver = resolver;

    final prepared = _preparedLmmEpisode;
    String? preparedLmmPlayer;
    if (prepared != null && prepared.page == pageUrl) {
      _preparedLmmEpisode = null;
      if (DateTime.now().difference(prepared.at) < const Duration(minutes: 30)) {
        preparedLmmPlayer = prepared.player;
      }
    }
    ResolvedStream stream;
    try {
      stream = await resolver.resolveEpisode(
        episodeUrl: pageUrl,
        rule: rule,
        preparedLmmPlayer: preparedLmmPlayer,
        // 【v2.1.12】手机端 7 秒：真机实测坏线路每条要烧掉一整个超时，
        // 11 秒 × 多条源会让用户以为卡死。7 秒足够正常线路解析完。
        // 【v2.1.18】按源分档：7sefun 要跑「跳域名 + JWT 挑战」两跳，
        // sorani 这类 API 型 SPA 首屏就要 15s，统一 12s 必然超时。
        webviewTimeout: Duration(seconds: _webviewTimeoutSec(rule)),
      );
    } on XfdmPlaybackRateLimit catch (error) {
      if (_isCurrent(gen)) {
        _sourceRateLimit = error;
        setState(() => _statusText = error.toString());
      }
      return false;
    } catch (e) {
      if (e is ResolveException &&
          (isIosDirectPlaybackPage(pageUrl) || e is SourcePageException) &&
          _isCurrent(gen)) {
        _sefunError = e.message;
        if (loginSiteForEpisode(pageUrl) != null) _manualUrl = pageUrl;
        setState(() => _statusText = e.message);
      }
      debugPrint('[Player] 解析异常: $e');
      return false;
    } finally {
      if (webview is AndroidWebViewResolver && identical(_androidResolver, webview)) {
        await _stopResolverWebView();
      }
      if (webview is EdgeCdpResolver && identical(_edgeResolver, webview)) {
        _edgeResolver = null;
      }
      if (iosResolver != null) {
        if (identical(_iosResolver, iosResolver)) _iosResolver = null;
        await iosResolver.close();
      }
    }
    if (!mounted) return true;
    if (gen != _switchGen) {
      kLog('[播放] 解析期间已切换线路/集数，丢弃本次结果（gen $gen→$_switchGen）');
      return false;
    }

    if (!stream.isEmpty) {
      final resolvedPage = sefunPlan?.selected ?? pageUrl;
      if (resolvedPage != pageUrl && _isCurrent(gen)) {
        final index = _lines.indexWhere((line) => line.episodes.any(
            (episode) => episode.sort == _epSort && episode.pageUrl == resolvedPage));
        _pageUrl = resolvedPage;
        if (index >= 0) _lineIndex = index;
        kLog('[播放] 七色番已从同集备用线路取得视频');
      }
      final info = PlayInfo(
        url: stream.urlForRule(rule),
        type: stream.type,
        headers: stream.headers,
        expiresAtMs: stream.expiresAtMs,
        urlIsCanonical: stream.urlIsCanonical,
      );
      kLog('[播放] ${rule.name} 解析成功 ${Uri.tryParse(info.url)?.host} '
          '(headers: ${stream.headers.keys.join(',')})');
      // 【v1.7.0 压测结论】部分源解析出的 m3u8 会被 CDN 直接拒绝（实测 DM84 的
      // hhplayer 域名对一切外部请求回 403）——地址"看起来有效"但必然播不了。
      // 与其等播放器报错再换源（白等十几秒），不如起播前先探 3 秒。
      // 【v2.2.0 · 广告策略变更（用户要求）】
      //
      // 旧实现：起播后由播放器按「扫描到的区间」seek 跳过广告。
      // 两个致命问题（用户原话「跳得突兀」「有些番开头莫名其妙跳过几十秒」）：
      //   1. 扫描是**另发一次请求**拿播放列表，部分资源站按请求随机注入广告，
      //      扫描到的那份和 mpv 实际播的那份**时间轴不一致** → 一 seek 就跳进正片；
      //   2. 即便一致，seek 也总有一帧广告闪过，观感很突兀。
      //
      // 现在：**播放器侧完全不碰广告**（不扫描、不 seek、不记区间）。
      // 广告改由缓存代理在改写 m3u8 时剔除（见 media_cache `_rewritePlaylist`），
      // 也就是「播放前就已经不在时间轴里」—— 既不会突兀跳，也不可能误伤开头。
      //
      // 直连播放（mp4 / 代理不可用）时**不做任何广告处理**，宁可看到广告，
      // 也不拿正片内容去赌。
      // 【v2.1.12 · 起播提速】不再阻塞在「预检 + 广告扫描」上：
      //   预检最多 4s×2、广告扫描要下载 m3u8 和子列表 —— 加起来 5~12 秒，
      //   正是用户实测「10~20 秒」的大头。
      //   现在：解析一完成就创建播放器；扫描放后台，失败也照样播放。
      _playStartSw ??= Stopwatch()..start();
      final bool pre;
      if (_isAndroid || (!kIsWeb && Platform.isIOS)) {
        pre = true; // 手机端跳过阻塞预检（mpv 打不开会 1~2s 内自己报错）
        kLog('[播放] 跳过阻塞预检（手机端），直接起播');
      } else {
        pre = await _preflightPlayable(stream);
        if (!_isCurrent(gen)) return false;
        kLog('[播放] 预检 ${pre ? '通过' : '失败(流被拒)'}');
      }
      if (pre) {
        // 【v2.2.0】广告已在代理层剔除，这里不再挂任何后台扫描任务。
        // ─────────────────────────────────────────────────────────────
        // 【v2.0.0】在这里就加载弹幕，**不等播放器就绪**。
        //
        // 原因：`VideoHandle.network()` 在 media-kit 起播失败时会自动回落 fvp，
        // 那条路径不会走到「控制器已就绪」分支 —— 导致弹幕静默失效
        // （实测日志里一条 [弹幕] 都没有）。
        // 弹幕与视频内核是两件独立的事，放这里与后端选择完全解耦。
        // ─────────────────────────────────────────────────────────────
        unawaited(_loadDanmaku());

        // 解析成功 → 用本地播放器播（比 WebView 更流畅，支持倍速/拖动）
        setState(() => _statusText = '加载播放器…');
        try {
          final ok = await _startPlayback(info, via: stream.via);
          if (ok && _isCurrent(gen)) {
            _resolveCache['${rule.name}|$resolvedPage'] = (
              info: info,
              via: stream.via,
              at: DateTime.now().millisecondsSinceEpoch,
            );
            unawaited(_preloadNextEpisode(rule));
          }
          return ok;
        } catch (e) {
          // 两种解码后端都起播失败时，回到自动换源，不让异常中断整条链。
          kLog('[播放] 当前线路起播失败: $e');
          return false;
        }
      }
      // 【v1.8.0 实测】DM84 这类源解析出的地址带**短时效 token**，
      // 偶发返回已过期地址 → 预检 403。这时重新解析一次拿新地址即可，
      // 比直接换源更快也更稳。
      if (!_preflightRetried) {
        _preflightRetried = true;
        kLog('[播放] 预检被拒，重新解析一次拿新地址');
        await Future<void>.delayed(const Duration(milliseconds: 800));
        if (!_isCurrent(gen)) return false;
        final again = await _resolveAndPlay(rule, pageUrl);
        if (again) return true;
      }
      return false;
    }

    // 【v2.1.12 · 按用户要求】**不再**回退到「网页内播放」。
    //
    // 以前这里会在 Android 上把资源站页面塞进 WebView，用户看到的是
    // 别人网站的视频播放器 —— 不符合「必须在软件内正常播放」。
    // 现在一律返回 false，交给上层自动换线路，直到用我们自己的
    // media_kit 播放器播出来为止。
    //
    // 解析到的页面地址仍然记下来，只用于失败视图里用户**主动**点
    // 「在浏览器打开」，绝不自动跳转。
    final manual = stream.manualPageUrl;
    if (manual != null && manual.isNotEmpty) _manualUrl = manual;
    return false;
  }

  /// 起播前预检：流地址是否真的可用。
  ///
  /// 【v1.9.3 · 新增 Content-Type 校验】
  /// 旧实现只看状态码，于是**「HTTP 200 + JSON 错误体」被当成可播**。
  /// 实测（moonci 线路的 CDN `apn.moedot.net`）：地址过期时返回
  ///   `200  application/json  {"code":401,"mes...}`
  /// 预检通过 → 交给播放器 → libmpv 报 `Failed to recognize file format`
  /// → 回落 fvp 也失败 → 用户看到的就是「随机加载失败」。
  /// 现在把这类响应判为不可播，直接触发换源/重新解析，失败率显著下降。
  ///
  /// 判定规则：
  /// - `200/206` + 内容是媒体（video/audio/mpegurl/octet-stream）→ 可播
  /// - `200/206` + 内容是 json/html → **不可播**（错误体）
  /// - `200/206` + 内容是 `text/plain` → 放行（部分 m3u8 用这个类型）
  /// - `403/404/410` → 明确被拒
  /// - `5xx` → 重试一次（源站抖动），仍 5xx 放行交给播放器兜底
  /// - 超时/网络异常 → 放行（探测环境与播放环境可能不一致，不误杀）
  Future<bool> _preflightPlayable(ResolvedStream stream) async {
    final url = normalizeMediaUrl(stream.url);
    if (!url.startsWith('http')) return true;
    for (var attempt = 0; attempt < 2; attempt++) {
      final client = HttpClient();
      try {
        final req = await client
            .getUrl(Uri.parse(url))
            .timeout(const Duration(seconds: 4));
        // 只要响应头，不下载 body（大文件会白耗流量）
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1');
        for (final e in stream.headers.entries) {
          try {
            req.headers.set(e.key, e.value);
          } catch (_) {}
        }
        final res = await req.close().timeout(const Duration(seconds: 4));
        final code = res.statusCode;
        final ct = (res.headers.contentType?.mimeType ?? '').toLowerCase();
        // 立刻放掉连接
        unawaited(res.drain<void>().catchError((_) {}));

        if (code == 200 || code == 206) {
          if (ct.isEmpty) return true; // 没给类型：不误杀
          if (ct.contains('json') || ct.contains('html') || ct.contains('xml')) {
            kLog('[播放] 预检发现错误体（$code $ct），判为不可播');
            return false;
          }
          return true;
        }
        if (code == 403 || code == 404 || code == 410) return false;
        if (code >= 500) continue; // 源站抖动 → 重试一次
        return true;
      } catch (_) {
        return true;
      } finally {
        client.close(force: true);
      }
    }
    return true; // 两次都 5xx：放行，交给播放器与重试逻辑
  }

  /// 跨源自动切换：当前源失败后，依次尝试备选线路里**没试过**的源。
  /// 备选列表在详情页生成时已按「直链源优先」排序。
  /// 全部失败时显示重试和可用线路。
  Future<void> _failover({String reason = ''}) async {
    if (_isMobile) {
      if (!_isCurrent(_switchGen)) return;
      _playbackNotification?.clear();
      _iosSystemPlayback?.clear();
      unawaited(_stopResolverWebView());
      setState(() {
        _stage = _Stage.failed;
        _error = _adFilterError ?? _sourceRateLimit?.toString() ?? _sefunError ??
            (reason.isEmpty ? '当前线路未能加载本集。' : reason);
      });
      return;
    }

    // 【v2.1.12】手机端限制自动换源次数：每条最多 11 秒，7 条全试会等太久。
    // 用进度文案告诉用户「在换线路」，而不是让他以为卡死。
    final maxSwitch = _useMediaCache ? 3 : 99;
    var generation = _switchGen;
    var switches = 0;
    while (_isCurrent(generation) && switches < maxSwitch) {
      PlayerAlternative? next;
      for (final a in _alternatives) {
        if (!_triedSources.contains(a.sourceName)) {
          next = a;
          break;
        }
      }
      if (next == null) break;
      _triedSources.add(next.sourceName);
      switches++;

      setState(() {
        _stage = _Stage.resolving;
        _statusText = reason.isEmpty
            ? '正在换线路（$switches/$maxSwitch）：${next!.sourceName}…'
            : reason;
      });
      reason = '';
      // 换源时同样沿用位置（同一集才会带过来，见上面的 _pendingResumeMs）
      if (next.episodeSort == _epSort &&
          _pendingResumeMs == 0 &&
          (_controller?.position.inMilliseconds ?? 0) > 3000) {
        _pendingResumeMs = _controller!.position.inMilliseconds;
      }
      final reset = _resetForSwitch(next.rule, next.pageUrl, next.episodeTitle,
          next.episodeSort, alternative: next);
      if (_episodeAware || _isIos) generation = _switchGen;
      await reset;
      if (!_isCurrent(generation)) return;
      if (await _resolveAndPlay(next.rule, next.pageUrl)) return;
    }

    if (!_isCurrent(generation)) return;
    // 【v2.1.12】所有线路都试过仍失败：只显示失败视图，**不再**把用户丢进网页。
    // 「在浏览器打开」保留为失败视图里的一个按钮，由用户自己决定。
    final sourceWait = _sourceRateLimit?.toString();
    final page = _pageUrl;
    final rule = _rule;
    final quickIosFailure = _isIos && page != null && rule != null &&
        (isDirectVideoSource(rule.name) || isXfdmPlayPage(page) || isSefunEpisode(page));
    final manual = _manualUrl ?? (sourceWait == null && !quickIosFailure &&
        page != null && rule != null ? await _safeManualPage(page, rule) : '');
    if (!_isCurrent(generation)) return;
    _manualUrl = manual.isNotEmpty ? manual : page;
    _playbackNotification?.clear();
    _iosSystemPlayback?.clear();
    unawaited(_stopResolverWebView());
    setState(() {
      _stage = _Stage.failed;
      _error = sourceWait ?? _sefunError ?? (_episodeAware ? '当前集暂时无法播放，请重试或切换线路。'
          : '已自动尝试 ${_triedSources.length} 个播放源，均无法解析出可播地址。\n'
          '这些线路可能都需要网页播放器（防盗链），可换一部番或稍后重试。');
    });
  }

  /// 换线路 / 换集前的统一清理（不触发解析）
  Future<void> _resetForSwitch(KazumiRule rule, String pageUrl, String epTitle,
      double epSort, {int? targetEpisodeId, PlayerAlternative? alternative}) async {
    _foregroundRecovery.cancel();
    _playbackErrorTimer?.cancel();
    _resumeOnReturn = false;
    _saveProgress();
    _retireInput();
    if (_isMobile || _isWindows) {
      if (_epSort == epSort) {
        final duration = _controller?.duration.inMilliseconds ?? 0;
        if (duration > 0) _pendingDurationMs = duration;
      } else {
        _pendingDurationMs = Store.history.entryOf(widget.subject.id, epSort)?.durationMs ?? 0;
        _queuedSeekMs = null;
      }
    }
    _playbackNotification?.suspend();
    _iosSystemPlayback?.suspend();
    Future<void>? cleanup;
    final tracksSwitch = _episodeAware || _isIos;
    if (tracksSwitch) {
      _switchGen++;
      final oldController = _controller;
      _controller = null;
      _saveTimer?.cancel();
      _rangeTimer?.cancel();
      _currentInfo = null;
      _preflightRetried = false;
      cleanup = Future.wait<void>([
        _stopResolverWebView(),
        if (_isAndroid) AndroidSniffer.close(),
        if (oldController != null) _disposePlayer(oldController),
      ]).then<void>((_) {}, onError: (Object error) {
        kLog('[播放] 切集清理失败：$error');
      });
    }
    _outWatchdog?.cancel();
    _outWatchdog = null;
    _autoNextTimer?.cancel();
    _autoNextTimer = null;
    _deadStrikes = 0;
    _recoverCount = 0;
    if (_keepScreenOn) {
      _keepScreenOn = false;
      _setKeepScreenOn(false);
    }
    if (!tracksSwitch) {
      await _controller?.dispose();
      _controller = null;
    }
    _completedHandled = false;
    _errorReported = false;
    // 【v2.2.0 · 连续切集/换线闪退的加固】
    // 每次切换都把「上一集的隐藏 WebView」和「原生嗅探」收干净：
    //   · WebView 里的页面自己会播音频、还会持续占内存（几十 MB/页面）；
    //   · 嗅探如果不关，上一个页面的请求回调会继续往 Dart 侧打。
    // 快速连续切换 3~5 次时，这些残留在旧实现里会叠起来 → 卡顿 → 被系统杀。
    if (!tracksSwitch) {
      unawaited(_stopResolverWebView());
      unawaited(AndroidSniffer.close());
      _switchGen++;
    }
    // 清掉上一集/上一条线路的缓存状态，避免进度条串台
    // （v2.2.0：广告区间已不在播放器侧，无需清理）
    MediaCache.instance.releasePlayback(_cacheHandle);
    _cacheHandle = null;
    _cachedRanges.value = const [];
    _timelineDragging = false;
    _clearPendingUserSeek();
    _currentPlayUrl = null;
    _rangeTick = 0;
    _lastKnownPosMs = 0;
    // 立刻切回「解析中」：否则旧实现会停在 playing 态，
    // 此时控制器已释放 → 播放区/进度条/暂停按钮全是错的状态。
    _stage = _Stage.resolving;
    _statusText = '切换中…';
    setState(() {
      _rule = rule;
      _pageUrl = pageUrl;
      _epTitle = epTitle;
      if (tracksSwitch) {
        _epId = targetEpisodeId ?? (_epSort == epSort ? _epId : 0);
      }
      if (alternative != null) {
        final lines = alternative.availableLines;
        _switchedLines = lines;
        _lineIndex = alternative.lineIndex.clamp(0, lines.length - 1);
      }
      if (_epSort != epSort) _resetDanmakuEpisode();
      _epSort = epSort;
      if (_discussionOpen) _discussionRevision.value++;
      _webviewFullscreen = false;
      _manualUrl = null;
      _autoRetried = false; // 换源/换集后允许新的一轮自动重试
      _sameSourceRetry.reset();
      _retryWithNative = null;
      _syncDanmakuClock(null);
    });
    if (cleanup != null) await cleanup;
  }

  Future<String> _safeManualPage(String pageUrl, KazumiRule rule) async {
    try {
      if (_resolver != null) return await _resolver!.manualPageFor(pageUrl, rule);
    } catch (_) {}
    return pageUrl;
  }

  /// 【v2.1.12 · 真机实测】停掉「解析用 WebView」的音频与解码。
  ///
  /// 症状：界面还停在解析中/解析失败，却能听到动漫声音 ——
  /// 声音来自这个隐藏 WebView（资源站页面自己开始播放），
  /// 而不是我们的播放器（此时 `_controller` 还是 null）。
  ///
  /// webview_flutter 没有「销毁控制器」的 API，所以用两招断音：
  ///   1. 注入脚本把所有 video/audio 静音并暂停；
  ///   2. 导航到 about:blank，卸载页面。
  Future<void> _stopResolverWebView() async {
    _edgeResolver?.cancel();
    _edgeResolver = null;
    final ios = _iosResolver;
    _iosResolver = null;
    _androidResolver?.close();
    _androidResolver = null;
    final c = _wvCtrl;
    _wvCtrl = null;
    if (ios != null) {
      try {
        await ios.close();
      } catch (error) {
        kLog('[播放] 关闭解析器失败：$error');
      }
    }
    if (c == null) return;
    if (mounted && !_disposed && _stage != _Stage.playing) {
      setState(() {});
    }
    try {
      await c.loadRequest(Uri.parse('about:blank'));
    } catch (_) {}
  }

  wv.WebViewController _ensureWebView(int generation) {
    if (!_isCurrent(generation)) throw StateError('解析已取消');
    final controller = wv.WebViewController();
    setState(() => _wvCtrl = controller);
    return controller;
  }

  // ───────────────────── 播放 ─────────────────────

  Future<bool> _startPlayback(PlayInfo info, {String via = '已有直链'}) async {
    // 【v2.1.17】并发起播改为**排队**：旧实现直接返回 false，
    // 上层会把它当成「这条线路失败」→ 触发换源，用户看到的就是「切线路后乱跳」。
    final gen = _switchGen;
    final sw = Stopwatch()..start();
    final tracksSwitch = _episodeAware || _isMobile;
    while (_playbackStarting &&
        (tracksSwitch ? _startingGeneration == gen : sw.elapsedMilliseconds < 5000)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (!_isCurrent(gen)) return false;
    }
    if (gen != _switchGen) return false; // 排队期间用户又切了
    _playbackStarting = true;
    _startingGeneration = gen;
    try {
      return await _startPlaybackInternal(info, via: via);
    } on HlsAdFilterException catch (error) {
      if (_isCurrent(gen)) _adFilterError = error.message;
      return false;
    } finally {
      if (!tracksSwitch || _startingGeneration == gen) _playbackStarting = false;
    }
  }

  int? _startingGeneration;

  /// 播放监测：位置采样与「非用户操作的前跳」判定
  String? _adTracePlaybackId;
  AdTracePlaylist? _adTraceLocalPlaylist;
  String? _adTraceRoute;

  void _markPlaybackAd() {
    final c = _controller;
    final run = _adTracePlaybackId;
    if (c == null || run == null || !PlaybackProbe.tracingAds) return;
    final mark = DateTime.now().microsecondsSinceEpoch;
    final positionMs = c.position.inMilliseconds;
    final playlistId = _cacheHandle?.playlistId;
    PlaybackProbe.log(
      'AD_MARK',
      'mark=$mark run=$run route=$_adTraceRoute posMs=$positionMs '
      'durMs=${c.duration.inMilliseconds} speed=${c.speed} '
      'viewport=${c.width}x${c.height}',
    );
    if (playlistId != null) {
      for (final detail in MediaCache.instance.adTraceAt(playlistId, positionMs)) {
        PlaybackProbe.log('AD_AT', 'mark=$mark $detail');
      }
    } else if (_adTraceLocalPlaylist case final trace?) {
      PlaybackProbe.log(
        'AD_AT',
        'mark=$mark id=local manifest=${trace.manifest} ${trace.near(positionMs)}',
      );
    } else {
      PlaybackProbe.log('AD_AT', 'mark=$mark mapping=unavailable');
    }
    unawaited(PlaybackProbe.flush());
    _showHint('已标记广告位置');
  }

  /// 当前这一集的直链信息（下载/投屏都从这里取，注意是**直连**地址，
  /// 不是 127.0.0.1 的缓存代理地址 —— 电视和下载器都访问不到本机回环）
  PlayInfo? _currentInfo;

  Future<bool> _startPlaybackInternal(PlayInfo info, {required String via}) async {
    if (!widget.offline &&
        Store.settings.adFilterEnabled &&
        !info.isProgressiveMp4 &&
        looksLikeAdUrl(info.url, type: info.type)) {
      final host = Uri.tryParse(info.url)?.host ?? '';
      if (host.isNotEmpty) {
        Store.adRemovals.record(_adLabel, AdRemoval(host, const [], 0, rejectedMedia: 1));
      }
      throw const HlsAdFilterException('已拦截此线路返回的疑似广告视频');
    }
    final gen = _switchGen;
    // 【v1.9.4 兜底】这里是**所有起播路径的唯一入口**（正常解析、重新解析、
    // 换线路、跨源切换都汇总到这里），所以在这里再还原一次双重编码，
    // 保证无论从哪条路进来，交给播放器的地址都是干净的。
    // 【v2.1.12 · 真机实测修「Failed to open」】
    //
    // 预检用的是我们的 HttpClient（带 UA + Referer），能过；
    // 但交给 mpv 的 headers 里**只有 Referer，没有 User-Agent**，
    // CDN（apn.moedot.net 等）直接拒绝 → mpv 报 Failed to open → 无画面。
    // 这里统一补上 UA（规则自带 UA 优先），与预检保持一致。
    if (!_isIos) _currentInfo = info;
    info = PlayInfo(
      url: !info.urlIsCanonical && info.expiresAtMs == null &&
              (_rule == null || !keepsMediaUrl(_rule!))
          ? normalizeMediaUrl(info.url) : info.url,
      type: info.type,
      expiresAtMs: info.expiresAtMs,
      urlIsCanonical: info.urlIsCanonical,
      headers: {
        ...info.headers,
        if (!info.headers.keys
            .any((k) => k.toLowerCase() == 'user-agent'))
          'User-Agent': (_rule != null && _rule!.userAgent.isNotEmpty)
              ? _rule!.userAgent
              : BangumiApi.userAgent,
      },
      adRanges: info.adRanges,
    );
    if (_isIos) _currentInfo = info;
    kLog('[播放] 开始起播流程 ${Uri.parse(info.url).host}');
    final adTraceId = PlaybackProbe.tracingAds
        ? DateTime.now().microsecondsSinceEpoch.toString()
        : null;
    try {
      PlaybackProbe.log(
        'PLAY',
        'run=${adTraceId ?? '-'} subject=${widget.subject.id} ep=$_epSort '
            'src=${jsonEncode(_rule?.name ?? '')} line=${jsonEncode(_lineName)} '
            'via=${jsonEncode(via)} isHls=${info.isHls} '
            'page=${PlaybackProbe.origin(_pageUrl ?? '')} '
            'media=${PlaybackProbe.origin(info.url)}',
      );
    } catch (_) {}

    // ═══════════════════════════════════════════════════════════════════
    // 【v2.1.16 · 修「7sefun 有声音、画面几十秒出不来」】
    //
    // 实测 7sefun 的直链是：
    //   https://mao6.jxdunrui.top/d/file/<hash>/第01集.mp4
    //   → 302 → https://media-*.ctyunxs.cn/.../xxx.mp4?Signature=...
    // 这个 mp4 **moov 在文件末尾**（非 faststart），必须能「跳到尾部读
    // moov、再跳回开头解首帧」才可能秒开。mpv 直接吃 302 时会把流当成
    // 不可 seek → 从头顺序读到 99% 才拿到 moov：实测 50 秒画面全黑、
    // 音频先出来（用户原话「有声音但画面迟迟没解析成功」）。
    //
    // 修法：**统一交给本地缓存代理**（代理的 HttpClient 自己跟随 302，
    // 且对 mpv 暴露的是一个支持 Range 的本地地址）：
    //   · mpv 看到的是可 seek 的流 → 立刻跳尾部取 moov，首帧从 50s 降到 1~2s；
    //   · 缓存 key 用**原始地址**（签名每次都会变，用签名地址做 key 永远不命中）；
    //   · 历史/续播里存的也是原始地址，不会因为签名过期播不了。
    // ═══════════════════════════════════════════════════════════════════
    final originalUrl = info.url;

    void recordHistory({int? positionMs, int durationMs = 0}) {
      if (widget.offline) return;
      try {
        Store.history.push(HistoryEntry(
          subject: widget.subject,
          epId: _epId,
          epSort: _epSort,
          epName: _epTitle,
          playUrl: info.url,
          sourceName: _rule?.name ?? '本地播放',
          pageUrl: _pageUrl ?? '',
          positionMs: positionMs ?? _initialPositionMs,
          durationMs: durationMs,
          watchedAt: DateTime.now().millisecondsSinceEpoch,
        ));
      } catch (e, st) {
        kLog('[播放] 历史记录写入失败（已忽略）: $e');
        debugPrint('$e\n$st');
      }
    }
    if (!_isMobile && !_episodeAware) recordHistory();

    // ═══════════════════════════════════════════════════════════════════
    // 【v1.9.9 · 防「两条线路同时播」】创建新控制器前，兜底释放可能残留的旧实例。
    //
    // 正常情况下 `_resetForSwitch()` 已经释放过了，但 `_startPlayback` 还有
    // 其它调用路径（自动重试、跨源切换、E2E 自检），任一路径漏掉就会出现
    // **旧线路还在出声、新线路也开始播**。这里做一次原子替换，成本极低。
    // ═══════════════════════════════════════════════════════════════════
    if (_controller != null) {
      kLog('[播放] 创建新控制器前，先释放上一个实例');
      _playbackNotification?.suspend();
      _iosSystemPlayback?.suspend();
      final old = _controller;
      _retireInput();
      _controller = null;
      await _disposePlayer(old!);
    }

    // 【v2.1.16】移动端先过一层「磁盘缓存代理」：
    //   · HLS → 返回 127.0.0.1 的改写地址（分片落盘、可跨实例复用）；
    //   · 其它 → 原样返回。
    // 代理链路**起播失败会自动回退直连**（见下面的 catch），
    // 保证「缓存永远不会把播放搞挂」。
    if (!_isCurrent(gen)) return false;
    AdTracePlaylist? localTrace;
    final cacheHandle = await _preparePlayUrl(
      info,
      onAdTrace: adTraceId == null ? null : (trace) => localTrace = trace,
    );
    if (!_isCurrent(gen)) {
      MediaCache.instance.releasePlayback(cacheHandle);
      return false;
    }
    if (cacheHandle.playlistId == null || _cacheHandle?.playlistId != cacheHandle.playlistId) {
      MediaCache.instance.releasePlayback(_cacheHandle);
    }
    _cacheHandle = cacheHandle;

    var proxyUrl = _cacheHandle?.playUrl ?? info.url;
    // mp4 命中完整磁盘缓存时，缓存层给的是**本地文件路径** → 转成 file:// URI
    if (proxyUrl.startsWith('/') ||
        (_isWindows && RegExp(r'^(?:[A-Za-z]:[\\/]|\\\\)').hasMatch(proxyUrl))) {
      try {
        proxyUrl = Uri.file(proxyUrl).toString();
      } catch (_) {}
    }
    // Always prefer media-kit(libmpv) on iOS (except AirPlay) so progressive
    // MP4 sources (MuteFun / GiriGiriLove / etc.) get libmpv's full demuxer
    // seekable cache and instant seamless Anime4K toggling without reloading.
    const nativeMp4 = false;
    if (!widget.offline && !_isIos &&
        proxyUrl == info.url && Uri.tryParse(proxyUrl)?.scheme.startsWith('http') == true) {
      // 不走代理（如 .flv）：这时才需要自己跟随跳转
      final direct = await _followRedirects(info.url, info.headers);
      if (direct.isNotEmpty && direct != info.url) {
        kLog('[播放] 已跟随跳转：${Uri.parse(info.url).host} → '
            '${Uri.parse(direct).host}');
        proxyUrl = direct;
      }
    }

    if (!_isCurrent(gen)) return false;
    VideoHandle controller;
    var openedUrl = proxyUrl;
    var fellBack = false;
    var filteredFallback = false;
    var diskCachedHls = info.isHls && cacheHandle.proxied;
    final requireFilteredHls = _requiresFilteredHls(info);
    final retryWithNative = _retryWithNative;
    final playlistId = cacheHandle.playlistId;
    final firstVideoSegment = _isAndroid && diskCachedHls && playlistId != null
        ? await MediaCache.instance
            .firstVideoSegmentUrl(playlistId)
            .timeout(const Duration(seconds: 6), onTimeout: () => null)
        : null;
    if (!_isCurrent(gen)) return false;
    try {
      controller = await VideoHandle.network(
        proxyUrl,
        headers: info.headers,
        preferAvPlayer: _iosAirPlay,
        requireNative: retryWithNative == true,
        requireMediaKit: retryWithNative == false,
        preferCopyHwdec: _srMode != SuperResolutionMode.off,
        preferNativeMp4: nativeMp4,
        diskCachedHls: diskCachedHls,
        firstVideoSegment: firstVideoSegment,
      );
    } catch (e) {
      if (!_isCurrent(gen)) return false;
      final canFallback = (proxyUrl != info.url);
      if (!canFallback) rethrow;
      MediaCache.instance.releasePlayback(cacheHandle);
      fellBack = true;
      kLog('[缓存] 代理链路起播失败: $e');
      diskCachedHls = false;
      VideoHandle? filteredController;
      if (playlistId != null && requireFilteredHls) {
        final filteredUrl =
            await MediaCache.instance.filteredFallbackUrl(playlistId);
        if (!_isCurrent(gen)) return false;
        if (filteredUrl != null) {
          try {
            openedUrl = filteredUrl;
            filteredController =
                await VideoHandle.network(openedUrl, headers: info.headers,
                    preferAvPlayer: _iosAirPlay,
                    requireNative: retryWithNative == true,
                    requireMediaKit: retryWithNative == false,
                    preferCopyHwdec: _srMode != SuperResolutionMode.off);
            filteredFallback = true;
            _cacheHandle =
                MediaCacheHandle(playUrl: openedUrl, directUrl: info.url);
          } catch (error) {
            kLog('[缓存] 本地过滤清单起播失败: $error');
          }
        }
      }
      if (filteredController != null) {
        controller = filteredController;
      } else {
        if (!_isCurrent(gen)) return false;
        if (requireFilteredHls) {
          throw const HlsAdFilterException('过滤后的播放清单无法起播，请重试或加载其他线路');
        }
        kLog('[缓存] 回退直连播放');
        _cacheHandle = MediaCacheHandle(playUrl: info.url, directUrl: info.url);
        final direct = _isIos
            ? info.url : await _followRedirects(info.url, info.headers);
        if (!_isCurrent(gen)) return false;
        openedUrl = direct.isEmpty ? info.url : direct;
        controller = await VideoHandle.network(
          openedUrl,
          headers: info.headers,
          preferAvPlayer: _iosAirPlay,
          requireNative: retryWithNative == true,
          requireMediaKit: retryWithNative == false,
          preferCopyHwdec: _srMode != SuperResolutionMode.off,
          preferNativeMp4: nativeMp4,
        );
      }
    }

    if (!_isCurrent(gen) || gen != _switchGen) {
      await _disposePlayer(controller);
      return false;
    }
    _controller = controller;
    _input = PlaybackInput(changeRate: controller.setSpeed, seek: controller.seekTo);
    _srAppliedMode = SuperResolutionMode.off;
    if (_isMobile || _isWindows) {
      _playbackRequested = true;
      _completedHandled = false;
      _errorReported = false;
      _lastSeekAt = null;
    }
    if (adTraceId != null) {
      final playlistId = _cacheHandle?.playlistId;
      final route = filteredFallback
          ? 'filteredHls'
          : playlistId != null
          ? 'proxyHls'
          : _cacheHandle?.proxied == true
              ? 'proxyFile'
              : Uri.tryParse(openedUrl)?.scheme == 'file'
                  ? (info.isHls ? 'localPlaylist' : 'localFile')
                  : (info.isHls ? 'directHls' : 'directMedia');
      _adTracePlaybackId = adTraceId;
      _adTraceLocalPlaylist = route == 'localPlaylist' ? localTrace : null;
      _adTraceRoute = route;
      PlaybackProbe.log(
        'AD_OPEN',
        'run=$adTraceId route=$route id=${playlistId ?? '-'} '
        'fallback=$fellBack opened=${PlaybackProbe.origin(openedUrl)} '
        'filter=${Store.settings.adFilterEnabled} backend=${controller.runtimeType}',
      );
      if (_adTraceLocalPlaylist case final trace?) {
        PlaybackProbe.log('AD_LIST', 'run=$adTraceId id=local ${trace.summary}');
      }
    }
    if (_isMobile || _isWindows) {
      _openedMedia = (url: openedUrl, headers: info.headers, diskCachedHls: diskCachedHls);
    }

    // 【v2.2.0】每建一个新播放器（含看门狗重建、换线路、换集）都要重新下发：
    //   · 超分：mpv 实例是新的，glsl-shaders 不会跨实例保留；
    //   · 亮度：brightness 同样是实例级属性。
    // 两者都只影响渲染，失败绝不影响播放（内部已 try/catch）。
    unawaited(_applyPlaybackEnhancements(controller));

    if (!_isMobile) {
      try {
        await _wvCtrl?.runJavaScript(
            '(function(){try{var m=document.querySelectorAll(\'video,audio\');'
            'for(var i=0;i<m.length;i++){try{m[i].muted=true;m[i].volume=0;'
            'if(!m[i].paused)m[i].pause();}catch(e){}}}catch(e){}})();')
            .timeout(const Duration(milliseconds: 800));
      } catch (_) {}
    }
    if (!mounted || !_isCurrent(gen)) return false;
    if (_isMobile) _uiTimer?.cancel();
    setState(() {
      _stage = _Stage.playing;
      if (_isMobile) _showUi = true;
    });
    if (_isMobile &&
        (_landscape || MediaQuery.orientationOf(context) == Orientation.landscape)) {
      _autoHideUi();
    }
    kLog('[播放] 已切到播放态'
        '${_playStartSw != null ? "，解析→播放器接管共 ${_playStartSw!.elapsedMilliseconds}ms" : ""}');
    // 播放器已经接手，彻底把 WebView 清空
    unawaited(_stopResolverWebView());

    // 记录本次起播的地址 / 类型 / 头 / 广告区间：
    // 看门狗重建播放器、以及自动跳过前贴时都要用
    _currentPlayUrl = originalUrl;
    _currentPlayType = info.type;
    _currentPlayHeaders = info.headers;

    kLog('[播放] 控制器已就绪（初始化完成）');
    // 【v2.0.0 · 黑屏修复之一】播放期间禁止系统息屏/休眠。
    // 全屏看番时长时间无键鼠输入，Windows 到点会关显示器，
    // 表现就是「画面黑了但声音还在」—— 与用户反馈完全一致。
    // 实际进入播放态后由控制器监听器启用防息屏；初始化不等于已在播放。
    try {
      _startOutputWatchdog();
    } catch (e) {
      kLog('[播放] 输出看门狗启动失败（忽略）: $e');
    }
    try {
      // 【v2.1.16】进度条的「已缓存」层：每秒汇总磁盘分片 + mpv 窗口
      _startRangePolling();
    } catch (e) {
      kLog('[播放] 缓存区间轮询启动失败（忽略）: $e');
    }
    try {
      _e2eAutoFullscreen();
    } catch (_) {}


    // ═══════════════════════════════════════════════════════════════════
    // 【v2.0.0 · 弹幕与播放后端解耦】
    //
    // 原来 `_loadDanmaku()` 只在起播成功后调用一次（即 media-kit 成功时）。
    // 但 `VideoHandle.network()` 内部会在 media-kit 起播失败时**自动回落 fvp**，
    // 那条路径不会走到这里 —— 实测「media-kit 打开超时 → 回落 fvp」时
    // **弹幕完全不加载**（日志里一条 [弹幕] 都没有）。
    //
    // 弹幕是独立能力，不该依赖视频内核是否成功。所以改为在 `_boot()` 里
    // 与后端选择无关的位置调用；这里只在尚未开始时兜底一次。
    // ═══════════════════════════════════════════════════════════════════
    try {
      if (!_danmakuLoadStarted) _loadDanmaku();
    } catch (e) {
      kLog('[播放] 弹幕加载异常（忽略，不影响播放）: $e');
    }
    try {
      _e2eDanmakuToggle(); // 自检：验证弹幕开关能关能开
    } catch (_) {}

    _listenToPlayback(controller);

    // （切播放态已在控制器就绪时完成，见上面 v2.1.12 的说明）

    // 续播：只有「有真实历史进度」时才 seek。
    //
    // 【v1.9.1】原先这里还会叠加规则里写死的前贴广告时长（DM84 的 16s），
    // 无条件把起播位置推到 16 秒，导致每集正片开头被吞。现已移除，
    // 仅保留用户自己的续播位置。
    final queued = _queuedSeekMs;
    final resumeMs = queued == null
        ? (_pendingResumeMs > 0 ? _pendingResumeMs : _initialPositionMs)
        : _clampUserSeek(controller, Duration(milliseconds: queued)).inMilliseconds;
    _queuedSeekMs = null;
    _pendingResumeMs = 0;
    if (adTraceId != null) {
      PlaybackProbe.log('AD_START', 'run=$adTraceId resumeMs=$resumeMs');
    }
    if (resumeMs > 0) {
      // 【v2.1.16】起播阶段的 seek 可能被 mpv 丢掉（此时 demuxer 还没就绪，
      // 尤其经过本地缓存代理后首次打开更慢）。实测：日志打了「续播 → 152s」，
      // 实际却从 0 开始播。先等就绪，再校验落点，最多补发一次。
      _resumeController = controller;
      _resumingPositionMs = resumeMs;
      unawaited(_resumeTo(controller, resumeMs).whenComplete(() {
        if (identical(_resumeController, controller)) {
          _resumeController = null;
          if (_isCurrent(gen) && identical(_controller, controller)) _saveProgress();
        }
      }));
    }

    if (_isMobile) {
      if (_isIos) unawaited(_iosSystemPlayback!.prepare(gen));
      unawaited(_applyStartSettings(controller));
      unawaited(_playMobile(controller, gen));
    } else {
      await _applyStartSettings(controller);
      if (!_isCurrent(gen)) return false;
      await controller.play();
    }
    if (!_isCurrent(gen)) return false;
    _showPlaybackNotification(controller, gen);
    _syncIosSystemPlayback(controller);
    if (_isMobile) {
      final duration = controller.duration.inMilliseconds;
      if (duration > 0) _pendingDurationMs = duration;
      // Keep the current episode's resume point while the initial seek is pending.
      final initial = duration > 0 && resumeMs >= duration ? 0 : resumeMs;
      _lastKnownPosMs = controller.position.inMilliseconds;
      recordHistory(positionMs: initial, durationMs: _pendingDurationMs);
    } else if (_isWindows) {
      recordHistory();
    }

    _saveTimer?.cancel();
    _saveTimer = Timer.periodic(const Duration(seconds: 5), (_) => _saveProgress());
    _autoHideUi();
    _maybeShowShortcutTip(); // 桌面端首次起播时提示一次快捷键
    _loadDanmaku(); // 后台加载弹幕，不阻塞播放
    if (_isWindows && Platform.environment.containsKey('KCHAN_E2E_DATA_DIR')) {
      final value = int.tryParse(Platform.environment['KCHAN_E2E_SR_MODE'] ?? '');
      if (value != null) {
        unawaited(Future<void>.delayed(const Duration(seconds: 2), () async {
          if (_isCurrent(gen) && identical(_controller, controller)) {
            await _setSrMode(SuperResolutionMode.fromStorage(value));
          }
        }));
      }
    }
    return true;
  }

  Future<void> _applyStartSettings(VideoHandle c) async {
    try {
      c.setVolume(_volume);
    } catch (_) {}
    final speed = Store.settings.playbackSpeed;
    if (speed != 1.0) {
      try {
        if (identical(_controller, c)) await _input?.setRate(speed);
      } catch (_) {}
    }
  }

  Future<void> _disposePlayer(VideoHandle c) async {
    try {
      await c.dispose().timeout(const Duration(seconds: 6));
    } catch (error) {
      kLog('[播放] 释放播放器失败：$error');
    }
  }

  Future<void> _playMobile(VideoHandle controller, int generation) async {
    if (!_isCurrent(generation) || !identical(_controller, controller) ||
        !_playbackRequested) {
      return;
    }
    if (_inBackground) {
      _resumeOnReturn = true;
      // The app may have been suspended while a native open was in flight.
      try {
        await controller.pause();
      } catch (_) {}
      return;
    }
    try {
      await controller.play();
    } catch (error) {
      await _onPlaybackError('播放器启动失败：$error', controller, generation);
    }
  }

  void _listenToPlayback(VideoHandle controller) {
    final generation = _switchGen;
    final traceRun = _adTracePlaybackId;
    var firstPositionLogged = false;
    final media = Uri.tryParse(_currentPlayUrl ?? '');
    final footprint = _isMobile && media != null && media.path.isNotEmpty
        ? WatchCoverageSampler()
        : null;
    final clock = footprint == null ? null : (Stopwatch()..start());
    final episode = _epSort;
    final timeline = footprint == null ? '' : MediaCache.cacheKeyOf(
      '${_rule?.name ?? ''}|$_lineName|${media!.host}${media.path}|'
      '${_cacheHandle?.proxied ?? false}|${Store.settings.adFilterEnabled}',
    );
    if (_isIos) _iosBuffering.value = controller.isBuffering && !controller.hasError;
    void onUpdate() {
      if (!_isCurrent(generation) || !identical(_controller, controller)) return;
      // 记录位置，供「断流重试」续播
      final lm = controller.position.inMilliseconds;
      _input?.notePosition(lm, playing: controller.isPlaying &&
          !controller.isBuffering && !controller.hasError && !controller.isCompleted);
      if (lm > 0 && !controller.hasError) _lastKnownPosMs = lm;
      final durMs = controller.duration.inMilliseconds;
      if (durMs > 0 && durMs != _pendingDurationMs && !controller.hasError) {
        _pendingDurationMs = durMs;
        if (!identical(_resumeController, controller)) {
          final existingPos =
              Store.history.entryOf(widget.subject.id, _epSort)?.positionMs ?? 0;
          final safePos = lm > 0
              ? lm
              : (_lastKnownPosMs > 0 ? _lastKnownPosMs : existingPos);
          Store.history.touchPosition(
            widget.subject.id,
            _epSort,
            safePos,
            durMs,
            touchTime: false,
          );
        }
      }
      if (traceRun != null &&
          !firstPositionLogged &&
          lm > 0 &&
          controller.isPlaying &&
          controller.width > 0 &&
          controller.height > 0) {
        firstPositionLogged = true;
        PlaybackProbe.log('AD_START', 'run=$traceRun firstVideoPosMs=$lm');
      }
      // 【v2.0.0】播放/暂停切换时同步防息屏状态：
      // 暂停时恢复系统默认（省电），继续播放时重新阻止息屏。
      final playing = controller.isPlaying;
      _sameSourceRetry.observe(
        controller.position,
        active: playing && !controller.isBuffering && !controller.hasError &&
            !controller.isCompleted && !_seekDragging &&
            !identical(_resumeController, controller),
      );
      if (footprint != null && !Store.watchFootprint.hasEpisode(widget.subject.id, episode)) {
        final durationMs = controller.duration.inMilliseconds;
        final span = footprint.observe(
          positionMs: lm,
          durationMs: durationMs,
          elapsedMs: clock!.elapsedMilliseconds,
          rate: controller.speed,
          revision: _footprintRevision,
          eligible: _stage == _Stage.playing &&
              (_lifecycle.state == null || _lifecycle.state == AppLifecycleState.resumed) &&
              playing && controller.initialized &&
              controller.width > 0 && controller.height > 0 &&
              !controller.isBuffering && !controller.hasError && !controller.isCompleted,
        );
        if (span != null) {
          Store.watchFootprint.recordSpan(
            subject: widget.subject,
            episode: episode,
            timeline: timeline,
            durationMs: durationMs,
            span: span,
          );
        }
      }
      _playbackNotification?.syncState(
        playing: playing && !controller.isCompleted,
        buffering: controller.isBuffering,
      );
      _syncIosSystemPlayback(controller);
      if (_isIos) _iosBuffering.value = controller.isBuffering && !controller.hasError;
      final keepAwake = playing && _canProbePlayerUi;
      if (keepAwake != _keepScreenOn) {
        _keepScreenOn = keepAwake;
        _setKeepScreenOn(keepAwake);
      }

      // 仅刷新弹幕子树：整页 setState 会重建视频 Stack、手势、控制栏，
      // 高频 position 回调下尤其容易造成卡顿。播放/暂停也由同一时钟驱动。
      if (_danmakus.isNotEmpty && _danmakuStyle.enabled) {
        _syncDanmakuClock(controller);
      }
      if (controller.hasError) {
        final msg = controller.errorText ?? '未知错误';
        if (!_errorReported) {
          _errorReported = true;
          kLog('[播放] 播放器错误: $msg');
          setState(() => _error = '播放错误：$msg');
          _playbackErrorTimer?.cancel();
          final graceMs = (controller.isBuffering || !controller.initialized) ? 2800 : 1400;
          _playbackErrorTimer = Timer(Duration(milliseconds: graceMs), () {
            if (_isCurrent(generation) && identical(_controller, controller) &&
                controller.hasError) {
              unawaited(_onPlaybackError(msg, controller, generation));
            }
          });
        }
      } else if (_errorReported) {
        // mpv 可能在重试计时器到期前自行恢复。消费这段时间内的最后一次拖动。
        _playbackErrorTimer?.cancel();
        _errorReported = false;
        _error = null;
        final queued = _queuedSeekMs;
        final revision = _userSeekRevision;
        if (queued != null) {
          scheduleMicrotask(() {
            if (_isCurrent(generation) && identical(_controlsPlayer, controller) &&
                _userSeekRevision == revision && _queuedSeekMs == queued &&
                !controller.hasError) {
              _performUserSeek(controller, Duration(milliseconds: queued));
            }
          });
        }
      }
      if (controller.isCompleted && !controller.hasError) _onCompleted(controller, generation);
    }
    controller.addListener(onUpdate);
    // An asynchronous open can fail before this listener is attached.
    if (controller.hasError) onUpdate();
  }

  /// 【v2.1.16】跟随 301/302/303/307/308，返回最终地址（失败则返回原地址）。
  ///
  /// 只发 `Range: bytes=0-1` 的小请求，不下载内容；最多跟 4 跳。
  /// 同时把 URL 做一次规范化（`Uri.parse(...).toString()`）：中文文件名
  /// 会变成 `%E7%AC%AC01%E9%9B%86`，部分 CDN 不接受裸 UTF-8 路径。
  Future<String> _followRedirects(String url, Map<String, String> headers) async {
    var current = _encodeUrl(url);
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6)
      ..idleTimeout = const Duration(seconds: 5);
    Future<void> follow() async {
      for (var hop = 0; hop < 4; hop++) {
        final req = await client.getUrl(Uri.parse(current));
        req.followRedirects = false;
        headers.forEach((k, v) {
          try {
            req.headers.set(k, v);
          } catch (_) {}
        });
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-1');
        final res = await req.close().timeout(const Duration(seconds: 8));
        final code = res.statusCode;
        final loc = res.headers.value(HttpHeaders.locationHeader);
        unawaited(res.drain<void>().catchError((_) {}));
        if (code >= 300 && code < 400 && loc != null && loc.trim().isNotEmpty) {
          current = _encodeUrl(Uri.parse(current).resolve(loc.trim()).toString());
          continue;
        }
        return;
      }
    }
    try {
      if (_isIos) {
        // Let the player continue from the last resolved URL if the probe stalls.
        await follow().timeout(const Duration(seconds: 2));
      } else {
        await follow();
      }
    } catch (e) {
      kLog('[播放] 跟随跳转失败（沿用原地址）: $e');
    } finally {
      client.close(force: true);
    }
    return current;
  }

  /// URI 规范化：中文/空格等一律百分号编码，避免 CDN 400
  static String _encodeUrl(String url) {
    try {
      return Uri.parse(url).toString();
    } catch (_) {
      return url;
    }
  }

  /// 【v2.1.16】续播落位：seek 一次后校验，没到目标就补 seek（最多 3 次）。
  ///
  /// 为什么不能只 seek 一次：mpv 在 demuxer 未就绪时可能忽略 seek，
  /// 表现就是「日志说续播到 152s，实际从 0 开始」。
  Future<void> _resumeTo(VideoHandle c, int resumeMs) async {
    final target = Duration(milliseconds: resumeMs);
    final revision = _userSeekRevision;
    final generation = _switchGen;
    bool stillActive() => _isCurrent(generation) &&
        identical(_controller, c) && !c.hasError &&
        revision == _userSeekRevision;
    final canSeek = await waitForPlaybackSignal(
      c,
      () {
        if (!stillActive() || c.isCompleted) return false;
        final duration = PlaybackInput.durationMs(c.duration.inMilliseconds, _pendingDurationMs);
        if (duration > 0 && resumeMs >= duration) return false;
        if (c.initialized && (c.duration > Duration.zero || c.position > Duration.zero)) {
          return true;
        }
        return null;
      },
      timeout: const Duration(seconds: 12),
    );
    if (!canSeek || !stillActive()) return;
    final from = c.position.inMilliseconds;
    for (var attempt = 0; attempt < 2; attempt++) {
      if (!stillActive()) return;
      if ((c.position.inMilliseconds - resumeMs).abs() <= 500) return;
      try {
        _markSeek();
        await _input?.jump(target);
      } catch (_) {}
      if (!stillActive()) return;
      final landed = await waitForPlaybackSignal(
        c,
        () {
          if (!stillActive()) return false;
          final pos = c.position.inMilliseconds;
          return (pos - resumeMs).abs() <= 1500 ||
              (from < resumeMs && pos >= resumeMs) ? true : null;
        },
        timeout: const Duration(milliseconds: 2400),
      );
      if (landed || !stillActive() || c.isBuffering ||
          (c.position.inMilliseconds - from).abs() > 6000) return;
    }
    kLog('[播放] 续播未落位（当前 ${c.position.inSeconds}s），继续正常播放');
  }

  /// 拉取弹幕（多源：B站 / 弹弹play）。
  ///
  /// 【原则】弹幕是附加功能：任何失败都只记日志 + 给个轻提示，
  /// **绝不影响视频播放**（不抛异常、不阻塞起播、不改播放状态）。
  Future<void> _loadDanmaku({bool force = false}) async {
    if (widget.offline || _disposed || !mounted) return;
    if (!force && !Store.settings.danmakuEnabled && !_danmakuStyle.enabled) return;
    unawaited(_readCommunity(_danmakuGeneration));
    if (_danmakuLoadStarted) return;
    final sourceRevision = ++_sourceRevision;
    _danmakuLoadStarted = true;
    final title = widget.subject.displayName.isNotEmpty
        ? widget.subject.displayName
        : widget.subject.name;
    final episodeSort = _epSort;
    final generation = _danmakuGeneration;
    try {
      _danmakuApi.dispose();
      final api = _makeDanmakuApi();
      _danmakuApi = api;
      final list = await api.fetchAll(
        title,
        episodeSort,
        onNotice: (msg) {
          if (_sameDanmakuEpisode(generation) && sourceRevision == _sourceRevision && !_feed.hasPosts) _showHint(msg);
        },
      );
      if (!_sameDanmakuEpisode(generation) || sourceRevision != _sourceRevision) return;
      // 网络返回时从真实播放位置开始，不从 0 毫秒补发整集弹幕。
      _syncDanmakuClock(_controller);
      setState(() {
        _feed.external = list;
        _danmakus = _feed.timeline();
        _danmakuKey = UniqueKey();
      });
      kLog('[弹幕] 已加载 ${list.length} 条（$title 第${episodeSort.toStringAsFixed(0)}集）'
          '，源=${api.enabledSourceNames.join("/")}');
    } catch (e) {
      // 兜底：无论如何都不能影响播放
      kLog('[弹幕] 加载失败（已忽略，不影响播放）: $e');
    }
  }

  /// 播放中出错：**同一源先快速重试一次**（压测证实部分 CDN 间歇性 502/断流，
  /// 重试即可恢复；Kazumi 的处理也是刷新重试优先于换源），仍失败才换源。
  void _invalidateResolvedMedia(KazumiRule? rule, String? pageUrl) {
    // A manual reload must refresh the manifest just like automatic recovery.
    MediaCache.instance.invalidatePlaylist(_cacheHandle?.playlistId);
    if (rule == null || pageUrl == null) return;
    final key = '${rule.name}|$pageUrl';
    _resolveCache.remove(key);
    _preloaded.remove(_episodeAware ? key : pageUrl);
  }

  Future<void> _releaseMobilePlayer() async {
    _foregroundRecovery.cancel();
    _playbackErrorTimer?.cancel();
    _resumeOnReturn = false;
    final old = _controller;
    _retireInput();
    _controller = null;
    _playbackRequested = false;
    _completedHandled = false;
    _errorReported = false;
    _outWatchdog?.cancel();
    _saveTimer?.cancel();
    _rangeTimer?.cancel();
    _autoNextTimer?.cancel();
    _playbackNotification?.suspend();
    _iosSystemPlayback?.suspend();
    if (_keepScreenOn) {
      _keepScreenOn = false;
      _setKeepScreenOn(false);
    }
    // Unblock an outstanding MP4 read before waiting for native disposal.
    // Keep the handle so the same-source retry still knows to go direct.
    if (_cacheHandle?.proxied == true && _cacheHandle?.playlistId == null) {
      MediaCache.instance.releasePlayback(_cacheHandle);
    }
    if (old != null) await _disposePlayer(old);
  }

  int _recoveryPosition(VideoHandle c) => PlaybackInput.recoveryTarget(
    queued: _queuedSeekMs,
    pending: (_pendingSeekVisualUntil?.isAfter(DateTime.now()) ?? false)
        ? _pendingSeekVisualMs.value : null,
    resuming: identical(_resumeController, c) ? _resumingPositionMs
        : _pendingResumeMs > 0 ? _pendingResumeMs : null,
    reported: c.position.inMilliseconds,
    lastGood: _lastKnownPosMs,
  );

  Future<void> _onPlaybackError(
      String msg, VideoHandle failed, int failedGeneration, {
      bool endedEarly = false,
    }) async {
    if ((_isMobile && (!_playbackRequested || !_canProbePlayerUi)) ||
        !_isCurrent(failedGeneration) || !identical(_controller, failed) ||
        _stage != _Stage.playing || (failed.isCompleted && !failed.hasError && !endedEarly)) {
      return;
    }
    _invalidateResolvedMedia(_rule, _pageUrl);

    final lastPos = failed.position.inMilliseconds;
    final target = _recoveryPosition(failed);
    _pendingResumeMs = target;
    _queuedSeekMs = target;
    _pendingDurationMs = PlaybackInput.durationMs(
        failed.duration.inMilliseconds, _pendingDurationMs);
    if (target > 0) _saveProgress(overridePositionMs: target);
    final generation = ++_switchGen;
    // 只有首次起播完全没有输出才尝试更换内核。断流后保持原来的音频链路。
    if (_isMobile && !_sameSourceRetry.used && !_iosAirPlay &&
        Platform.environment['KCHAN_FORCE_FVP'] != '1' &&
        lastPos <= 0 && _lastKnownPosMs <= 0 && !failed.hasVideoOutput) {
      _retryWithNative = failed is MediaKitHandle ? true : (mediaKitReady ? false : null);
    }
    setState(() {
      _stage = _Stage.resolving;
      _statusText = '播放中断，正在恢复…';
    });
    await _releaseMobilePlayer();
    if (!_isCurrent(generation)) return;
    final rule = _rule;
    final page = _pageUrl;
    final local = widget.offline ||
        ((rule == null || page == null) && mediaUrlIsFresh(_currentInfo?.expiresAtMs))
        ? _currentInfo : null;
    if (((rule != null && page != null) || local != null) &&
        _sameSourceRetry.consume()) {
      kLog('[播放] 重试当前视频：${rule?.name ?? '离线'}');
      setState(() {
        _stage = _Stage.resolving;
        _statusText = '播放中断，正在重试当前线路…';
      });
      if (rule != null && page != null) {
        if (await _resolveAndPlay(rule, page)) return;
      } else if (local != null) {
        try {
          if (await _startPlayback(local, via: '恢复本地视频')) return;
        } catch (error) {
          kLog('[播放] 本地视频重试失败：$error');
        }
      }
    }
    if (!_isCurrent(generation)) return;
    await _failover(reason: _isMobile ? '当前线路播放中断。' : '播放出错（$msg），正在自动切换线路…');
  }

  /// 本次会话是否已对同一源做过播放重试（换源/换集时重置）
  final _sameSourceRetry = SameSourceRetry();
  bool? _retryWithNative;

  bool _errorReported = false;

  // 【v2.2.0】原「注入广告 / 前贴自动跳过」整块实现已删除。
  // 原因见 `_resolveAndPlayInner` 里的说明：广告改在缓存代理层剔除，
  // 播放器侧不再持有任何广告区间，也就不存在「误跳正片」的可能。

  // ═══════════════════════ 视频输出看门狗（v1.9.9）═══════════════════════
  //
  // 治「看久了突然黑屏、有声音没画面、退出全屏恢复」。
  //
  // 判定依据是 mpv 的 `estimated-vf-fps`：输出健康时是实际帧率，
  // **输出掉链时是 0**；后端不支持探测时是 null（跳过判断）。
  // 连续两次为 0 才动手，避免偶发抖动误触。

  Timer? _outWatchdog;
  int _deadStrikes = 0;
  /// 探针调用计数（用于心跳日志）
  int _probeCount = 0;
  bool _recovering = false;
  int _recoverCount = 0;

  /// 同时刻最多重建几次播放器（防止在坏源上无限重建）
  static const int _kMaxRebuilds = 2;

  int? _lastWatchPos;

  void _startOutputWatchdog() {
    _outWatchdog?.cancel();
    if (!_canProbePlayerUi) return;
    _deadStrikes = 0;
    _probeCount = 0;
    _lastWatchPos = null;
    if (_isIos) _resetSrDropSamples();
    final controller = _controller;
    final generation = _switchGen;
    final stall = PlaybackStallCheck();
    const interval = Duration(seconds: 3);
    // 起播后先等一小段，避免把首帧前的正常状态当黑屏
    _outWatchdog = Timer.periodic(interval, (timer) async {
      final c = controller;
      if (c == null || !_isCurrent(generation) || !identical(_controller, c) ||
          !_canProbePlayerUi || _stage != _Stage.playing) return;
      if (_isMobile || _isWindows) {
        final life = _lifecycle.state;
        final seeking = _lastSeekAt != null &&
            DateTime.now().difference(_lastSeekAt!) < const Duration(seconds: 4);
        final active = _playbackRequested && !_recovering && !_seekDragging && !_timelineDragging &&
            !_srSwitching && !identical(_resumeController, c) &&
            !seeking && !c.hasError && !c.isCompleted &&
            (life == null || life == AppLifecycleState.resumed ||
                (_isWindows && life == AppLifecycleState.inactive));
        // A decoder waiting on data may report buffering forever, no FPS,
        // or even playing=false. The user's explicit play intent governs.
        if (stall.observe(c.position, interval * timer.tick, active: active)) {
          kLog('[看门狗] 播放进度长时间未前进，重新解析当前线路');
          await _onPlaybackError('播放进度停止', c, generation);
          return;
        }
        if (!active) return;
        // A new episode can be ready but remain paused without an error.
        // Only retry the initial play intent, never an explicit pause or seek.
        if (timer.tick == 1 && !_iosAirPlay && _epSort != widget.episodeSort &&
            _rule?.name.toLowerCase() == 'girigirilove' &&
            c.initialized && !c.isPlaying && !c.isBuffering &&
            c.position <= interval) {
          kLog('[播放] 新集已就绪但未开始播放，补发播放指令');
          await _playMobile(c, generation);
          return;
        }
      }
      // 只在「正在播且未暂停」时判定；暂停时 fps 本来就可能是 0
      if (!c.isPlaying || c.hasError || c.isCompleted) {
        _deadStrikes = 0;
        if (_isIos) _resetSrDropSamples();
        return;
      }
      if (_recovering) return;

      // 【v2.1.12】seek / 起播缓冲期间 fps 天然为 0，不能据此判死。
      // 之前这里没有豁免，拖一下进度条 6 秒后就被重建播放器 ——
      // 用户看到的就是「点一下就加载一下」。
      final sinceSeek = _lastSeekAt == null
          ? 1 << 30
          : DateTime.now().difference(_lastSeekAt!).inSeconds;
      if (sinceSeek < 8) {
        _deadStrikes = 0;
        if (_isIos) _resetSrDropSamples();
        return;
      }

      if (_isIos && c is MediaKitHandle) {
        await _checkIosSrDrops(c);
        if (!mounted || !_canProbePlayerUi || !identical(_controller, c) || !c.isPlaying) return;
      }
      final fps = await c.videoOutputFps();
      if (!mounted || !_canProbePlayerUi || !identical(_controller, c) || !c.isPlaying) return;
      // 心跳：每 10 次探测（约 30s）记一行，用于确认探针真的在工作。
      // 没有这行就无法区分「一切正常」与「探针失效导致看门狗空转」。
      _probeCount++;
      if (_probeCount % 10 == 0) {
        kLog('[看门狗] 心跳 #$_probeCount: position=${c.position.inSeconds}s '
            'fps=${fps == null ? "不支持探测" : fps.toStringAsFixed(2)}');
      }
      if (fps == null) return; // 不支持探测
      if (fps > 0.001) {
        if (_deadStrikes > 0) {
          kLog('[看门狗] 视频输出恢复正常（fps=$fps）');
        }
        _deadStrikes = 0;
        // 【v2.2.0 · 超分稳定性】质量档在低端机上会掉帧（Anime4K VL 模型太重）。
        // 连续 3 次心跳（约 9 秒）实测帧率 < 15 且片子本身不止 15fps，
        // 就自动回落到效率档 —— 宁可画质略降，也不让用户看幻灯片。
        if (!_isIos) _maybeDowngradeSr(fps);
        return;
      }

      if (_isMobile) return;

      // fps == 0 且在播 → 可疑（但要「位置也没动」才累加，双条件防误判）
      final posKey = c.position.inMilliseconds;
      if (_lastWatchPos == posKey) {
        _deadStrikes++;
      } else {
        _lastWatchPos = posKey;
        _deadStrikes = 0;
        return;
      }
      kLog('[看门狗] 视频输出未出帧（第 $_deadStrikes 次，position=${c.position.inSeconds}s）');
      if (_deadStrikes < 4) return;

      _deadStrikes = 0;
      await _recoverVideoOutput(c);
    });
  }

  /// 【v2.2.0】质量档掉帧自动回落（连续 3 次心跳 < 15fps）
  int _srLowFpsTicks = 0;
  int? _lastSrFrameDrops;

  void _resetSrDropSamples() {
    _lastSrFrameDrops = null;
    _srLowFpsTicks = 0;
  }

  Future<void> _checkIosSrDrops(MediaKitHandle c) async {
    final mode = _srMode;
    if (mode == SuperResolutionMode.off || _srSwitching || c.isBuffering ||
        !Store.settings.superResolutionAutoDowngrade) {
      _resetSrDropSamples();
      return;
    }
    final count = await c.videoDroppedFrames();
    if (!mounted || !_canProbePlayerUi || !identical(_controller, c) || _srMode != mode ||
        !c.isPlaying || c.isBuffering) {
      return;
    }
    final prior = _lastSrFrameDrops;
    _lastSrFrameDrops = count;
    // Decreases indicate a reset, and a single spike may be a transient hiccup.
    if (count == null || prior == null || count - prior < 6) {
      _srLowFpsTicks = 0;
      return;
    }
    if (++_srLowFpsTicks < 2) return;
    kLog('[超分] iOS 持续渲染掉帧，${mode.label} → ${mode.iosFallback.label}');
    await _setSrMode(mode.iosFallback, persist: false);
  }

  void _maybeDowngradeSr(double fps) {
    if (!Store.settings.superResolutionAutoDowngrade ||
        _srMode != SuperResolutionMode.quality) {
      _srLowFpsTicks = 0;
      return;
    }
    // 24/30fps 的片子开质量档掉到 <15 才算「渲染跟不上」；
    // 低帧率动画（如 12fps 手绘）不参与判断，避免误降。
    if (fps >= 15) {
      _srLowFpsTicks = 0;
      return;
    }
    _srLowFpsTicks++;
    if (_srLowFpsTicks < 3) return;
    _srLowFpsTicks = 0;
    kLog('[超分] 质量档实测 fps=${fps.toStringAsFixed(1)} 连续偏低，自动回落效率档');
    unawaited(_setSrMode(SuperResolutionMode.efficiency));
    _showHint('画面掉帧，超分已自动回落效率档');
  }

  /// 两级恢复：先轻刷输出，无效则重建播放器（等价用户手动「重新解析」）
  Future<void> _recoverVideoOutput(VideoHandle c) async {
    // 【v2.1.12】重建前先降级解码模式：若本轮是零拷贝，换 copy 再试
    if (_isAndroid) MediaKitHandle.markZeroCopyFailed();
    if (_recovering || !mounted) return;
    final generation = _switchGen;
    _recovering = true;
    try {
      kLog('[看门狗] 判定为黑屏（有声音无画面），开始恢复');
      // ① 轻刷：重下发 vo + 回退重绘
      final ok = await c.refreshVideoOutput();
      if (!mounted || !identical(_controller, c)) return;
      if (ok) {
        // 给它 4 秒观察期：若恢复正常，看门狗下一轮会把 strikes 清零
        await Future<void>.delayed(const Duration(seconds: 4));
        if (!mounted || !identical(_controller, c) || !c.isPlaying) return;
        final fps = await c.videoOutputFps();
        if (!_isCurrent(generation) || !identical(_controller, c)) return;
        if (fps != null && fps > 0.001) {
          kLog('[看门狗] 轻刷输出后已恢复（fps=$fps）');
          // 【v2.2.0】重下发 vo 会丢掉用户着色器 → 恢复后重新挂一次，
          // 否则用户会看到「恢复黑屏了，但超分悄悄没了」。
          if (_srMode != SuperResolutionMode.off) {
            try {
              final again = await c.setSuperResolution(_srMode);
              kLog('[超分] 输出刷新后重新挂载${again ? "成功" : "失败"}');
            } catch (_) {}
          }
          return;
        }
        kLog('[看门狗] 轻刷无效，升级为重建播放器');
      }
      // ② 重建播放器：复用当前地址与进度
      if (_recoverCount >= _kMaxRebuilds) {
        kLog('[看门狗] 已达重建上限（$_kMaxRebuilds 次），不再重试，提示用户换线路');
        _showHint('画面异常，建议换一条线路');
        return;
      }
      final url = _currentPlayUrl;
      if (url == null || url.isEmpty) {
        kLog('[看门狗] 拿不到当前地址，无法重建');
        return;
      }
      _recoverCount++;
      final resume = Duration(milliseconds: _recoveryPosition(c));
      _queuedSeekMs = resume.inMilliseconds;
      kLog('[看门狗] 重建播放器（第 $_recoverCount 次），从 ${resume.inSeconds}s 继续');
      setState(() => _statusText = '画面异常，正在恢复…');
      final started = await _startPlayback(PlayInfo(
        url: url,
        type: _currentPlayType,
        headers: _currentPlayHeaders,
      ));
      // _startPlayback 已统一续播。再次 seek/play 会打断重载后的音频。
      if (!started || !_isCurrent(generation)) return;
      kLog('[看门狗] 重建完成');
    } catch (e) {
      if (_isCurrent(generation) && _controller == null) {
        _playbackNotification?.clear();
        _iosSystemPlayback?.clear();
      }
      kLog('[看门狗] 恢复过程异常: $e');
    } finally {
      _recovering = false;
    }
  }

  /// 当前起播用的地址 / 类型 / 头（供看门狗重建时复用）
  String? _currentPlayUrl;
  String _currentPlayType = 'application/x-mpegURL';
  Map<String, String> _currentPlayHeaders = const {};

  // ═══════════════ 【v2.1.16】媒体缓存 + 进度条缓存层 ═══════════════
  //
  // `_cacheHandle` 保存本次起播经过缓存代理后的句柄：
  //   · `playUrl`    → 真正交给播放器的地址（127.0.0.1 改写过的 m3u8）
  //   · `playlistId` → 查「哪些分片已经落盘」的 key
  MediaCacheHandle? _cacheHandle;

  /// 进度条要画的「已缓存区间」（毫秒）。由 `_pollCacheRanges()` 每秒刷新。
  final ValueNotifier<List<({int startMs, int endMs})>> _cachedRanges =
      ValueNotifier(const []);

  Timer? _rangeTimer;
  int _rangeTick = 0;

  /// 起播时把地址交给缓存层；失败/非 HLS 原样返回（绝不改变原有行为）。
  /// 投屏：把当前这一集的直连地址交给电视
  ///
  /// 注意用 `_currentInfo.url`（直连），**不能用**缓存代理的 127.0.0.1 地址 ——
  /// 电视访问不到手机回环。中转服务会再起一个局域网端口补 Referer/UA。
  Future<void> _openCast() async {
    final info = _currentInfo;
    if (info == null || info.url.isEmpty) {
      _showHint('还没解析出播放地址，稍等再试');
      return;
    }
    if (info.url.startsWith('/') || info.url.startsWith('file://')) {
      _showHint('本地文件不支持投屏');
      return;
    }
    final castingController = _controller;
    final wasPlaying = castingController?.isPlaying ?? false;
    final casting = await showCastSheet(
      context,
      url: info.url,
      headers: info.headers,
      isHls: info.isHls,
      title: '${widget.subject.displayName} 第 ${_epSort.toStringAsFixed(0)} 集',
    );
    if (!mounted) return;
    if (casting) {
      // 避免手机和电视两路同时出声
      if (castingController != null && (wasPlaying || _playbackRequested)) {
        await _setPlaying(castingController, false);
      }
      _showHint('已投屏到电视；退出播放页不影响电视继续播放');
    }
  }

  Future<void> _openIosCast() async {
    var dlna = false;
    try {
      dlna = await _iosPlayback.invokeMethod<bool>('supportsDLNA') ?? false;
    } on PlatformException {
      // AirPlay is available independently of the multicast entitlement.
    }
    if (!mounted) return;
    final option = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.airplay),
              title: const Text('AirPlay'),
              onTap: () => Navigator.pop(context, 'airplay'),
            ),
            if (dlna)
              ListTile(
                leading: const Icon(Icons.cast),
                title: const Text('局域网投屏（DLNA）'),
                onTap: () => Navigator.pop(context, 'dlna'),
              ),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (option == 'dlna') {
      await _openCast();
    } else if (option == 'airplay') {
      await _showAirPlayPicker();
    }
  }

  Future<void> _showAirPlayPicker() async {
    if (!_iosAirPlay && !await _setAirPlayMode(true)) return;
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text('AirPlay'),
              subtitle: Text('点击右侧按钮选择播放设备'),
              trailing: SizedBox(
                width: 52,
                height: 48,
                child: UiKitView(viewType: 'me.koyome.kchan/airplay'),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.smartphone),
              title: const Text('切回本机播放器'),
              onTap: () async {
                Navigator.pop(context);
                await _setAirPlayMode(false);
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<bool> _setAirPlayMode(bool enable) async {
    final info = _currentInfo;
    if (info == null || _playbackStarting) return false;
    final resume = _controller?.position.inMilliseconds ?? 0;
    final gen = ++_switchGen;
    setState(() => _stage = _Stage.resolving);
    _pendingResumeMs = resume;
    _iosAirPlay = enable;
    try {
      if (await _startPlayback(info)) return true;
    } catch (_) {}
    if (!mounted || _disposed || gen != _switchGen) return false;
    _iosAirPlay = !enable;
    _pendingResumeMs = resume;
    try {
      await _startPlayback(info);
    } catch (_) {
      if (mounted && gen == _switchGen) {
        setState(() {
          _stage = _Stage.failed;
          _error = '切换播放器失败，请重试或更换线路';
        });
      }
    }
    if (mounted && gen == _switchGen) {
      _showHint(enable ? '当前线路无法使用 AirPlay' : '暂时无法切回本机播放器');
    }
    return false;
  }

  String get _adLabel =>
      '${widget.subject.displayName} · 第 ${_epSort.toStringAsFixed(0)} 集${_rule == null ? '' : ' · ${_rule!.name}'}';

  bool _requiresFilteredHls(PlayInfo info) =>
      !widget.offline && _useMediaCache && info.isHls && Store.settings.adFilterEnabled;

  Future<MediaCacheHandle> _preparePlayUrl(
    PlayInfo info, {
    void Function(AdTracePlaylist)? onAdTrace,
  }) async {
    final direct = MediaCacheHandle(playUrl: info.url, directUrl: info.url);
    final requireFilteredHls = _requiresFilteredHls(info);
    if (widget.offline || !_useMediaCache ||
        ((!MediaCache.enabled || _iosAirPlay) && !requireFilteredHls)) {
      return direct;
    }

    // Do not send a stalled progressive stream back through the same
    // range proxy on the single recovery attempt. Keep HLS filtering intact.
    if (_sameSourceRetry.used && info.isProgressiveMp4 && !info.isHls &&
        _cacheHandle?.proxied == true && _cacheHandle?.playlistId == null) {
      return direct;
    }

    final adLabel = _isMobile ? _adLabel : null;
    try {
      final handle = await MediaCache.instance.prepare(
        info.url,
        info.headers,
        isHls: info.isHls,
        isMp4: info.isProgressiveMp4,
        followPlayback: _isMobile && !_iosAirPlay && const {
          'girigirilove', 'lmm', 'milimili', 'ciyuancheng', 'mutefun'
        }.contains(_rule?.name.toLowerCase()),
        adLabel: adLabel,
      );
      if (handle.proxied || !requireFilteredHls) return handle;
    } on HlsAdFilterException {
      rethrow;
    } catch (_) {
      if (!requireFilteredHls) return direct;
    }

    final local = await MediaCache.instance.buildStrippedPlaylistFile(
      info.url,
      info.headers,
      onAdTrace: onAdTrace,
      adLabel: adLabel,
    );
    if (local == null) {
      throw const HlsAdFilterException('此线路的播放清单无法完成广告过滤，请重试或加载其他线路');
    }
    return MediaCacheHandle(playUrl: local, directUrl: info.url);
  }

  /// 每秒汇总一次「已缓存区间」：磁盘分片（跨实例持久）+ mpv 当前窗口。
  void _startRangePolling() {
    if (!_useMediaCache || !_canProbePlayerUi || (_isIos && !_iosRangeVisible)) return;
    _rangeTimer?.cancel();
    final probeClock = Stopwatch()..start();
    ({int wallMs, int positionMs, double speed})? lastSample;
    Future<void> poll() async {
      if (!mounted || !_canProbePlayerUi || (_isIos && !_iosRangeVisible)) return;
      final c = _controller;
      if (c == null) return;
      // 用实际时间和倍速计算预计推进量，正常的 2 倍速不会打成跳进度。
      final wallMs = probeClock.elapsedMilliseconds;
      final sample = (wallMs: wallMs, positionMs: c.position.inMilliseconds, speed: c.speed);
      final previous = lastSample;
      lastSample = c.isPlaying && !c.isBuffering && sample.positionMs > 0 ? sample : null;
      final lastSeek = _lastSeekAt;
      if (previous != null &&
          lastSample != null &&
          previous.speed == sample.speed &&
          (lastSeek == null ||
              DateTime.now().difference(lastSeek) > const Duration(seconds: 3))) {
        final elapsed = sample.wallMs - previous.wallMs;
        final expected = (elapsed * sample.speed).round();
        final delta = sample.positionMs - previous.positionMs;
        if (PlaybackProbe.isPositionJump(delta, elapsed, sample.speed)) {
          PlaybackProbe.log(
            delta < 0 ? 'BACK' : 'JUMP',
            'run=${_adTracePlaybackId ?? '-'} fromMs=${previous.positionMs} '
            'toMs=${sample.positionMs} elapsedMs=$elapsed expectedMs=$expected speed=${sample.speed}',
          );
        }
      }
      final ranges = <({int startMs, int endMs})>[];
      // ① 磁盘缓存（我们自己的分片缓存，跨播放器实例有效）
      final id = _cacheHandle?.playlistId;
      if (id != null) {
        ranges.addAll(MediaCache.instance.cachedRanges(id));
        if (c.duration <= Duration.zero && _pendingDurationMs <= 0) {
          final duration = MediaCache.instance.vodDurationMs(id);
          if (duration > 0 && mounted && !_disposed && identical(c, _controller)) {
            setState(() => _pendingDurationMs = duration);
          }
        }
      }
      // ①-b mp4：按「已缓存字节 / 总字节」折算成时间轴上的前缀区间
      final fk = _cacheHandle?.fileCacheKey;
      if (fk != null) {
        final fp = MediaCache.instance.fileProgress(fk);
        final durMs = c.duration.inMilliseconds;
        if (durMs > 0 && fp.cached > 0 && (fp.total ?? 0) > 0) {
          final ratio = (fp.cached / fp.total!).clamp(0.0, 1.0);
          final endMs = (durMs * ratio).round();
          if (endMs > 1000) ranges.add((startMs: 0, endMs: endMs));
        }
      }
      // ② 播放器窗口（mpv seekable-ranges；fvp 返回空）
      try {
        final win = await c.bufferedRanges();
        for (final r in win) {
          ranges.add((
            startMs: r.start.inMilliseconds,
            endMs: r.end.inMilliseconds,
          ));
        }
      } catch (_) {}
      if (!mounted || !_canProbePlayerUi || (_isIos && !_iosRangeVisible) ||
          !identical(c, _controller)) return;
      final merged = _mergeRanges(ranges);
      if (!_sameRanges(merged, _cachedRanges.value)) {
        _cachedRanges.value = merged;
      }
      // 每 15 秒报一次缓存实况：能直接看出「分片有没有真的落盘」
      _rangeTick++;
      if (_rangeTick % 15 == 0 && id != null) {
        final st = MediaCache.instance.segmentStats(id);
        final bytes = MediaCache.instance.stats.bytes;
        kLog('[缓存] 已缓存 ${st.cached}/${st.total} 段 · '
            '${(bytes / 1024 / 1024).toStringAsFixed(1)}MB · '
            '区间 ${merged.length} 段');
      }
    }
    _rangeTimer = Timer.periodic(const Duration(seconds: 1), (_) => unawaited(poll()));
    if (_isIos) unawaited(poll());
  }

  bool _iosRangeVisible = false;
  final ValueNotifier<bool> _iosBuffering = ValueNotifier(false);
  static const _bufferingIndicator = IgnorePointer(
    child: Center(
      child: SizedBox(
        width: 42,
        height: 42,
        child: KLoadingMark(color: Colors.white70, strokeWidth: 2.5),
      ),
    ),
  );

  void _updateIosRangeVisibility(bool visible) {
    if (!_isIos || visible == _iosRangeVisible) return;
    _iosRangeVisible = visible;
    if (!visible) {
      _rangeTimer?.cancel();
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_disposed) _startRangePolling();
    });
  }

  static List<({int startMs, int endMs})> _mergeRanges(
      List<({int startMs, int endMs})> input) {
    if (input.isEmpty) return const [];
    final list = input.where((r) => r.endMs > r.startMs).toList()
      ..sort((a, b) => a.startMs.compareTo(b.startMs));
    final out = <({int startMs, int endMs})>[];
    for (final r in list) {
      if (out.isEmpty || r.startMs > out.last.endMs + 1500) {
        out.add(r);
      } else if (r.endMs > out.last.endMs) {
        out[out.length - 1] = (startMs: out.last.startMs, endMs: r.endMs);
      }
    }
    return out;
  }

  static bool _sameRanges(
      List<({int startMs, int endMs})> a, List<({int startMs, int endMs})> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].startMs != b[i].startMs || a[i].endMs != b[i].endMs) return false;
    }
    return true;
  }


  ({double episode, int id, int position, int duration})? _lastMobileSavedProgress;

  void _saveProgress({
    int? overridePositionMs,
    int? overrideDurationMs,
    bool force = false,
  }) {
    if (_isMobile) unawaited(Store.watchFootprint.flush());
    final c = _controller;
    if (c == null || !c.initialized || identical(_resumeController, c) ||
        (_isMobile && _stage != _Stage.playing)) {
      return;
    }
    var pos = overridePositionMs;
    if (pos == null) {
      final pendingMs = _pendingSeekVisualMs.value;
      final pendingUntil = _pendingSeekVisualUntil;
      if (pendingMs != null &&
          pendingUntil != null &&
          DateTime.now().isBefore(pendingUntil)) {
        pos = pendingMs;
      } else {
        pos = c.position.inMilliseconds;
        // 播放器报错、EOF 或刚销毁时可能吐出 0，优先回退最近一次健康播放位置。
        if (pos <= 0 && _lastKnownPosMs > 0) {
          pos = _lastKnownPosMs;
        }
      }
    }
    if (_isMobile && pos <= 0 && (c.hasError || _lastKnownPosMs > 0)) return;
    final reportedDur = c.duration.inMilliseconds;
    final dur = overrideDurationMs ?? (reportedDur > 0 ? reportedDur : _pendingDurationMs);
    if (dur > 0 && pos > dur) pos = dur;
    if (_isMobile && !force) {
      final progress = (episode: _epSort, id: _epId, position: pos, duration: dur);
      if (progress == _lastMobileSavedProgress) return;
      _lastMobileSavedProgress = progress;
    } else if (_isMobile) {
      _lastMobileSavedProgress = (episode: _epSort, id: _epId, position: pos, duration: dur);
    }
    // 【v2.1.17】必须写「当前正在播的这一集」，不能写打开页面时那一集
    Store.progress.updatePosition(widget.subject, _epSort, _epId, pos);
    Store.history.touchPosition(widget.subject.id, _epSort, pos, dur);
    if (dur > 0 && pos / dur > .8 &&
        (!_isMobile || !Store.progress.isWatched(widget.subject.id, _epSort))) {
      Store.progress.markWatched(widget.subject, _epSort, epId: _epId);
    }
  }

  bool _completedHandled = false;

  // ── 【v2.1.9】下一集预解析（换集零等待）──────────────────────────
  //
  // 之前：看完一集 → 触发下一集 → 现场解析直链（3~8s，含预检）→ 才开播，
  // 连续追番时每集之间都有一段「卡顿」。
  // 现在：当前集起播成功后，后台**预解析**同线路的下一集直链（含预检与
  // 广告扫描），10 分钟内切集直接命中 → 零等待开播；预载流起播失败
  // （token 过期等）自动回退常规解析，不引入新失败面。
  static const _preloadTtl = Duration(minutes: 10);
  final Map<String, ({PlayInfo info, String via, DateTime at})> _preloaded = {};
  bool _preloading = false;
  ({String page, String player, DateTime at})? _preparedLmmEpisode;

  /// 预解析「当前线路的下一集」直链（后台、静默、失败无感）
  /// 【v2.1.12 · Kazumi 式多集预缓存】
  ///
  /// 起播成功后，后台按「下一集 → 下下集 → 上一集」逐集预解析直链
  /// （含预检与广告扫描），写进 `_preloaded` 与 `_resolveCache`。
  /// 连续跳集时命中即开播，接近零等待；任何一步失败都静默回退常规解析。
  Future<void> _preloadNextEpisode(KazumiRule rule) async {
    if (_preloading || !mounted) return;
    if (_isIos && (isDirectVideoSource(rule.name) ||
        rule.name == '7sefun' ||
        (_pageUrl != null && isXfdmPlayPage(_pageUrl!)))) {
      return;
    }
    final generation = _switchGen;
    final eps = List<PlayerEpisodeOption>.of(_currentEpisodes)
      ..sort((a, b) => a.sort.compareTo(b.sort));
    final idx = eps.indexWhere((e) => e.sort == _epSort);
    if (idx < 0) return;

    // 【v2.1.12】只预下一集，且等播放稳定后再跑。
    // 之前预 3 集会连续发请求（嗅探 + WebView + 预检 + 广告扫描），
    // 把正在播放的视频缓冲抽干 —— 用户看到的就是「播着播着转圈」。
    await Future<void>.delayed(const Duration(seconds: 8));
    if (!_isCurrent(generation)) return;

    final wanted = <PlayerEpisodeOption>[
      for (final i in [idx + 1])
        if (i >= 0 && i < eps.length) eps[i],
    ];
    final targets = wanted.where((e) {
      final pre = _preloaded[_episodeAware ? '${rule.name}|${e.pageUrl}' : e.pageUrl];
      return pre == null ||
          DateTime.now().difference(pre.at) >= _preloadTtl;
    }).toList();
    if (targets.isEmpty) return;

    _preloading = true;
    try {
      for (final next in targets) {
        if (!_isCurrent(generation)) break;
        await _preloadOne(rule, next);
        // 别把前台带宽占满：每集之间留一点间隔
        await Future<void>.delayed(const Duration(milliseconds: 350));
      }
    } finally {
      _preloading = false;
    }
  }

  /// 预解析单集直链（后台、静默、失败无感）
  Future<void> _preloadOne(KazumiRule rule, PlayerEpisodeOption next) async {
    // 【v2.2.0】页面已销毁 / 正在切换：不再发起后台预载（避免切换风暴里堆任务）
    if (!mounted || _disposed) return;
    final generation = _switchGen;
    if (_isMobile && rule.name.toLowerCase() == 'lmm' &&
        isLmmEpisodePage(next.pageUrl)) {
      if (_controller?.isBuffering != false) return;
      // Resolve only the site's published player page. Media is requested on play.
      final player = await _resolver?.prepareLmmPlayer(next.pageUrl, rule);
      if (player != null && _isCurrent(generation)) {
        _preparedLmmEpisode = (page: next.pageUrl, player: player, at: DateTime.now());
      }
      return;
    }
    final sw = Stopwatch()..start();
    try {
      final resolver = _episodeAware || _isIos
          ? PlayResolver(
              webview: const UnsupportedWebViewResolver('后台预解析'),
              iosPlayback: _isIos,
              isCancelled: () => !_isCurrent(generation),
            )
          : _resolver;
      if (resolver == null) return;
      final stream = await resolver.resolveEpisode(
        episodeUrl: next.pageUrl,
        rule: rule,
        background: true,
        webviewTimeout: Duration(seconds: _webviewTimeoutSec(rule)),
      );
      if (stream.isEmpty || !_isCurrent(generation)) return;
      final playUrl = stream.urlForRule(rule);

      // 【v2.2.0】预载只做可播预检；广告已在代理层剔除，不再单独扫描。
      final ok = await _preflightPlayable(stream);
      if (!ok) {
        kLog('[播放] 「${next.title}」预解析被预检拒绝，放弃预载');
        return;
      }
      if (!_isCurrent(generation)) return;
      final info = PlayInfo(
        url: playUrl,
        type: stream.type,
        headers: stream.headers,
        expiresAtMs: stream.expiresAtMs,
        urlIsCanonical: stream.urlIsCanonical,
      );
      _preloaded[_episodeAware ? '${rule.name}|${next.pageUrl}' : next.pageUrl] = (
        info: info,
        via: stream.via,
        at: DateTime.now(),
      );
      // 同步进解析缓存：换线路回来也能直接命中
      _resolveCache['${rule.name}|${next.pageUrl}'] = (
        info: info,
        via: stream.via,
        at: DateTime.now().millisecondsSinceEpoch,
      );
      kLog('[播放] 已预载「${next.title}」直链'
          '（${sw.elapsedMilliseconds}ms），切集零等待');
      // 【v2.1.16】连「数据」一起预热：把下一集前 ~48MB 分片写进磁盘缓存。
      // 切集时 mpv 的第一批请求直接命中本地文件，起播不再等 CDN。
      // 只预热分片、不抢前台：`prefetch` 内部并发 2 且同一时刻只跑一个。
      if (_useMediaCache && MediaCache.enabled && stream.isHls &&
          _controller?.isBuffering == false && !_seekDragging) {
        unawaited(MediaCache.instance.prefetch(
          playUrl,
          stream.headers,
          budgetBytes: 48 * 1024 * 1024,
        ));
      }
    } catch (_) {
      // 预载失败完全静默：切集时走常规解析即可
    }
  }

  /// 【v2.1.3】自动连播定时器（看完一集 → 自动下一集，可跨源）
  Timer? _autoNextTimer;

  void _onCompleted(VideoHandle c, int generation) {
    if (_completedHandled || (_isMobile && (_stage != _Stage.playing || _inBackground))) return;
    final reportedMs = c.position.inMilliseconds;
    final position = Duration(
      milliseconds: reportedMs > _lastKnownPosMs ? reportedMs : _lastKnownPosMs,
    );
    if (_isMobile && playbackEndedEarly(position, c.duration)) {
      unawaited(_onPlaybackError('视频流提前结束', c, generation, endedEarly: true));
      return;
    }
    _completedHandled = true;
    final endDur = c.duration.inMilliseconds > 0
        ? c.duration.inMilliseconds
        : _pendingDurationMs;
    final endPos = endDur > 0 ? endDur : position.inMilliseconds;
    _saveProgress(overridePositionMs: endPos, overrideDurationMs: endDur, force: true);
    unawaited(Store.progress.flush());
    unawaited(Store.history.flush());
    Store.progress.markWatched(widget.subject, _epSort, epId: _epId);
    if (!mounted) return;
    if (!Store.settings.autoNext || !_canSkipForSystem) _iosSystemPlayback?.finish();
    if (Store.settings.autoNext) {
      // 【v2.1.3】以前这里只改了状态文字、**并不会真的切下一集**（设置里
      // 的「自动连播」等于空转）。现在真的切：3 秒缓冲后调用 _jumpEpisode(1)，
      // 它会依次尝试当前线路 → 同源其他线路 → 其他源（新一集只有别的源
      // 有时也能自动接上）。
      setState(() => _statusText = '已看完，即将自动播放下一集…');
      _autoNextTimer?.cancel();
      _autoNextTimer = Timer(const Duration(seconds: 3), () {
        if (_isCurrent(generation) && identical(_controller, c) && c.isCompleted &&
            !_inBackground && (!_isMobile || _playbackRequested)) {
          _jumpEpisode(1);
        }
      });
    }
  }

  void _autoHideUi() {
    _uiTimer?.cancel();
    if (_timelineDragging || _seekDragging || _danmakuPanelOpen) return;
    _uiTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && !_timelineDragging && !_seekDragging) {
        setState(() => _showUi = false);
      }
    });
  }

  void _toggleUi() {
    setState(() => _showUi = !_showUi);
    if (_showUi) _autoHideUi();
  }

  // ── 手势处理（v1.5.0）──

  /// 长按开始：提速到 2×（Kazumi 同款，松手恢复原速）
  Future<void> _onLongPressStart() async {
    final c = _controlsPlayer;
    final input = _input;
    if (c == null || input == null || !c.initialized || c.hasError ||
        c.isCompleted || input.boosting) return;
    final revision = ++_holdRevision;
    bool active() => mounted && !_disposed && revision == _holdRevision &&
        identical(_input, input) && identical(_controlsPlayer, c) && !c.hasError;
    // 重载后的定位与解码器预缓冲结束前，松手即可撤销这次提速。
    final grace = Stopwatch()..start();
    while (active() && (identical(_resumeController, c) || c.isBuffering ||
        (c.isPlaying && !input.hasProgress && grace.elapsedMilliseconds < 700))) {
      await Future<void>.delayed(const Duration(milliseconds: 60));
    }
    if (!active() || c.isCompleted) return;
    _markSeek();
    final job = input.boost(c.speed);
    setState(() {});
    try {
      await job;
    } catch (_) {
      if (active()) _onLongPressEnd();
    }
  }

  void _onLongPressEnd() {
    _holdRevision++;
    if (!_longPressBoost) return;
    _markSeek();
    unawaited(_input!.release().catchError((Object _) {}));
    if (mounted && !_disposed) setState(() {});
  }

  /// 滑屏 seek：开始拖动时记录基准位置
  void _onSeekDragStart() {
    final c = _controller;
    if (c == null || !c.initialized) return;
    _seekBaseMs = c.position.inMilliseconds;
    _seekPreviewMs = _seekBaseMs;
    setState(() => _seekDragging = true);
    // 拖动期间保持 UI 可见，避免进度条消失看不到预览
    _uiTimer?.cancel();
  }

  /// 拖动中：屏幕全宽 ≈ 180 秒（与 Kazumi 一致的换算），只更新预览不 seek
  void _onSeekDragUpdate(double dx, double screenWidth) {
    if (!_seekDragging) return;
    final c = _controller;
    if (c == null || !c.initialized) return;
    final scale = 180000 / screenWidth; // ms per px
    final durMs = c.duration.inMilliseconds;
    var target = _seekPreviewMs + (dx * scale).round();
    if (durMs > 0) target = target.clamp(0, durMs);
    setState(() => _seekPreviewMs = target);
  }

  /// 松手：一次性 seek 到预览位置（比拖动中连续 seek 省流、不卡）
  void _onSeekDragEnd() {
    if (!_seekDragging) return;
    setState(() => _seekDragging = false);
    final c = _controller;
    if (c == null || !c.initialized) return;
    if (_seekPreviewMs != _seekBaseMs) {
      _performUserSeek(c, Duration(milliseconds: _seekPreviewMs));
    }
    _autoHideUi();
  }

  // ── v1.8.0 · 竖向拖动调音量（右侧半屏，Kazumi 同款）──

  void _onVolumeDragStart(double dx, double width) {
    // 【v2.2.0】左半屏 = 亮度（主流播放器习惯：左侧亮度、右侧音量）
    if (dx < width * 0.45) {
      _onBrightnessDragStart();
      return;
    }
    if (dx < width * 0.55) return; // 中间过渡带不响应，避免误触
    _gainChanged = false;
    setState(() => _volumeDragging = true);
    _uiTimer?.cancel();
  }

  void _onVolumeDragUpdate(double dy, double height) {
    if (!_volumeDragging) return;
    final c = _controller;
    if (c == null || !c.initialized) return;
    // 竖向全高拖动 ≈ 整段音量
    final next = (_volume - dy / height).clamp(0.0, 1.0).toDouble();
    if ((next - _volume).abs() < 0.001) return;
    _gainChanged = true;
    _setVolumeLevel(next, hint: false);
  }

  void _onVolumeDragEnd() {
    if (!_volumeDragging) return;
    if (_isMobile && _gainChanged) unawaited(Store.settings.setPlayerVolume(_volume));
    setState(() => _volumeDragging = false);
    _volumeHintTimer?.cancel();
    _volumeHintTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) setState(() {});
    });
    _autoHideUi();
  }

  // ── v2.2.0 · 画面亮度（左半屏竖向拖动）────────────────────────────

  void _onBrightnessDragStart() {
    if (!ScreenBrightness.supported) return;
    setState(() {
      _brightnessDragging = true;
      _brightnessHud = true;
    });
    _uiTimer?.cancel();
    _lightChanged = false;
    if (Store.settings.playerBrightness == null) unawaited(_sampleScreen());
  }

  void _onBrightnessDragUpdate(double dy, double height) {
    if (!_brightnessDragging) return;
    // 竖向全高拖动 ≈ 100 个亮度单位；向上（dy<0）变亮
    final next = (_brightness - dy / height * 100).clamp(1.0, 100.0);
    if (next == _brightness) return;
    _lightChanged = true;
    _previewLight(next);
  }

  void _onBrightnessDragEnd() {
    if (!_brightnessDragging) return;
    if (_lightChanged) unawaited(Store.settings.setPlayerBrightness(_brightness));
    setState(() => _brightnessDragging = false);
    _brightnessHintTimer?.cancel();
    _brightnessHintTimer = Timer(const Duration(milliseconds: 1000), () {
      if (mounted) setState(() => _brightnessHud = false);
    });
    _autoHideUi();
  }

  /// 亮度提示条（与音量提示同款，居中显示）
  Widget _brightnessHint() {
    final pct = _brightness.round();
    return Center(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: .62),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
                _brightness >= 66
                    ? Icons.brightness_high
                    : (_brightness <= 33
                        ? Icons.brightness_low
                        : Icons.brightness_medium),
                size: 18,
                color: Colors.white),
            const SizedBox(width: 8),
            SizedBox(
              width: 90,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: LinearProgressIndicator(
                  value: (_brightness / 100).clamp(0.0, 1.0),
                  backgroundColor: Colors.white24,
                  color: Colors.white,
                  minHeight: 3,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text('$pct',
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12,
                    fontFamily: K.monoFamily,
                    fontFamilyFallback: K.monoFallback)),
          ],
        ),
      ),
    );
  }

  /// 【v2.2.0】超分 / 亮度在「新播放器」上的统一下发
  Future<void> _applyPlaybackEnhancements(VideoHandle c) async {
    final mode = _srMode;
    if (mode == SuperResolutionMode.off || !c.supportsSuperResolution) return;
    final applied = await c.setSuperResolution(mode);
    if (!mounted || !identical(_controller, c) || _srMode != mode) return;
    setState(() => _srAppliedMode = applied ? mode : SuperResolutionMode.off);
    if (!applied) kLog('[超分] 本次未能启用着色器');
  }

  /// 【v2.2.0】切换超分档位：立即生效，不重建播放器、不影响缓存
  Future<void> _setSrMode(SuperResolutionMode m, {bool persist = true}) async {
    if (_srSwitching) return;
    final c = _controlsPlayer;
    if (!_srSupported && m != SuperResolutionMode.off) {
      if (c != null && _canSwitchForSr) {
        await _switchMediaKitForSr(c, m);
      } else {
        _showHint(_srAvailability);
      }
      return;
    }
    if (_srMode == m && _srAppliedMode == m) {
      if (persist && Store.settings.superResolutionMode != m.storageValue) {
        await Store.settings.setSuperResolutionMode(m.storageValue);
      }
      return;
    }
    if (_isIos) _resetSrDropSamples();
    setState(() => _srMode = m);
    if (persist) await Store.settings.setSuperResolutionMode(m.storageValue);
    if (!mounted || c == null || !identical(_controller, c) || _srMode != m) return;
    if (!c.supportsSuperResolution) return;
    final ok = await c.setSuperResolution(m);
    if (!mounted || !identical(_controller, c) || _srMode != m) return;
    if (!ok) {
      // 【v2.2.0】着色器没真正挂上（文件缺失/hwdec 不支持）→ 状态退回关闭，
      // 不让界面继续显示一个「看起来开了、其实没效果」的档位。
      kLog('[超分] 启用失败，状态回退到关闭');
      setState(() {
        _srMode = SuperResolutionMode.off;
        _srAppliedMode = SuperResolutionMode.off;
      });
      if (persist) {
        await Store.settings.setSuperResolutionMode(SuperResolutionMode.off.storageValue);
      }
      _showHint('这条路暂时用不了超分（已自动关闭，不影响播放）');
      return;
    }
    setState(() => _srAppliedMode = m);
    _showHint(persist ? '超分：${m.label}' : '渲染掉帧，超分已自动切至${m.label}');
  }

  Future<void> _switchMediaKitForSr(VideoHandle previous, SuperResolutionMode mode) async {
    final input = _openedMedia;
    if (input == null) return;
    final generation = _switchGen;
    bool current() => _isCurrent(generation) &&
        identical(_controller, previous) && _stage == _Stage.playing &&
        _canProbePlayerUi && !_iosAirPlay;
    _foregroundRecovery.cancel();
    setState(() => _srSwitching = true);
    _showHint('正在准备支持超分的播放内核…');
    VideoHandle? candidate;
    var pausedPrevious = false;
    try {
      final next = candidate = await VideoHandle.network(
        input.url,
        headers: input.headers,
        diskCachedHls: input.diskCachedHls,
        requireMediaKit: true,
        preferCopyHwdec: true,
        startPaused: true,
      );
      if (!current()) return;
      if (!await next.setSuperResolution(mode)) throw StateError('着色器加载失败');
      if (!current()) return;
      next.setVolume(_volume);
      await next.setSpeed(_input?.restoreRate ?? previous.speed);
      if (!current()) return;

      final wasPlaying = !previous.isCompleted &&
          (_isMobile ? _playbackRequested : previous.isPlaying);
      if (wasPlaying || previous.isPlaying) {
        pausedPrevious = true;
        await previous.pause();
      }
      if (!current()) return;
      final position = identical(_resumeController, previous) && _resumingPositionMs > 0
          ? Duration(milliseconds: _resumingPositionMs)
          : previous.position;
      final seekRevision = _userSeekRevision;
      final shouldPlay = _isMobile && !previous.isCompleted ? _playbackRequested : wasPlaying;
      if (!_isAndroid) {
        if (position > Duration.zero && next.duration > Duration.zero) {
          await next.seekTo(position < next.duration ? position : next.duration);
        }
        if (!current() || seekRevision != _userSeekRevision) return;
        if (shouldPlay) await next.play();
        if (!current() || seekRevision != _userSeekRevision ||
            (_isMobile && !previous.isCompleted && _playbackRequested != shouldPlay)) {
          return;
        }
      }
      if (next.hasError) throw StateError(next.errorText ?? 'mpv 播放失败');

      _markSeek();
      if (_isIos) _resetSrDropSamples();
      setState(() {
        _retireInput();
        _controller = next;
        _input = PlaybackInput(changeRate: next.setSpeed, seek: next.seekTo);
        _srMode = mode;
        _srAppliedMode = mode;
        _playbackRequested = shouldPlay;
        _resumeController = null;
        _completedHandled = false;
        _autoNextTimer?.cancel();
        _errorReported = false;
        _error = null;
      });
      candidate = null;
      _listenToPlayback(next);
      _syncDanmakuClock(next);
      _syncIosSystemPlayback(next);
      _startOutputWatchdog();
      if (_isAndroid) {
        if (position > Duration.zero) {
          _resumeController = next;
          _resumingPositionMs = position.inMilliseconds;
          unawaited(_resumeTo(next, position.inMilliseconds).whenComplete(() {
            if (identical(_resumeController, next)) _resumeController = null;
          }));
        }
        if (shouldPlay) unawaited(_playMobile(next, generation));
      }
      unawaited(_disposePlayer(previous));
      await Store.settings.setSuperResolutionMode(mode.storageValue);
      if (_isCurrent(generation) && identical(_controller, next)) {
        _showHint('超分：${mode.label}');
        kLog('[超分] 已切到 mpv，续播位置 ${position.inMilliseconds}ms');
      }
    } catch (error) {
      kLog('[超分] 切换 mpv 失败: $error');
      if (current()) _showHint('这条线路暂时无法开启超分，继续当前播放');
    } finally {
      if (candidate != null) await _disposePlayer(candidate);
      if (pausedPrevious && current() && (!_isMobile || _playbackRequested)) {
        try { await previous.play(); } catch (_) {}
      }
      if (mounted) setState(() => _srSwitching = false);
    }
  }

  /// 【v2.2.0】亮度胶囊：显示当前 0–100，点开滑杆
  Widget _brightnessChip() {
    return Padding(
      padding: const EdgeInsets.only(right: 2),
      child: InkWell(
        borderRadius: BorderRadius.circular(7),
        onTap: _showBrightnessSheet,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                  _brightness >= 66
                      ? Icons.brightness_high
                      : (_brightness <= 33
                          ? Icons.brightness_low
                          : Icons.brightness_medium),
                  size: 17,
                  color: Colors.white),
              const SizedBox(width: 3),
              Text('${_brightness.round()}',
                  style: const TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w600,
                      color: Colors.white70)),
            ],
          ),
        ),
      ),
    );
  }

  void _showBrightnessSheet() {
    if (!_brightnessSupported) return;
    _uiTimer?.cancel();
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * .9),
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: PlaybackLevels(
            currentBrightness: _brightness,
            onBrightness: _previewLight,
            onVolume: (gain) => _setVolumeLevel(gain ?? 1.0, hint: false),
          ),
        ),
      ),
    ).whenComplete(() {
      if (mounted && !_disposed) _autoHideUi();
    });
  }

  /// 顶栏右侧的超分档位胶囊（关闭 / 效率 / 质量）
  Widget _srChip() {
    final mode = _srSupported ? _srAppliedMode : SuperResolutionMode.off;
    final on = mode != SuperResolutionMode.off;
    final modeLabel = switch (mode) {
      SuperResolutionMode.off => '超分',
      SuperResolutionMode.efficiency => '效率',
      SuperResolutionMode.quality => '质量',
      SuperResolutionMode.lightweight => '轻量',
    };
    final label = _srSwitching ? '超分切换中' : (_isWindows && on ? '超分 · $modeLabel' : modeLabel);
    // 【v2.2.0】横屏窄宽（<700 逻辑像素）时只留图标：
    // 顶栏按钮本来就多，带文字会把右侧按钮挤出屏幕。
    final compact = MediaQuery.sizeOf(context).width < 700;
    return Padding(
      padding: const EdgeInsets.only(right: 2),
      child: Tooltip(
        message: '超分',
        child: InkWell(
        borderRadius: BorderRadius.circular(7),
        onTap: _srSwitching ? null : _showSrSheet,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.hd_outlined,
                  size: 18, color: on ? K.accent : Colors.white70),
              if (!compact) ...[
                const SizedBox(width: 3),
                Text(label,
                    style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: on ? K.accent : Colors.white70)),
              ],
            ],
          ),
        ),
        ),
      ),
    );
  }

  /// 超分档位选择面板
  void _showSrSheet() {
    final generation = _switchGen;
    // 【v2.2.0 · 横屏可见性】旧版是 3 个 ListTile 的竖列表：
    // 横屏可用高度只有 ~300 逻辑像素，第三个「质量档」正好被屏幕底边裁掉
    // （用户截图确认）。现在改成**横排胶囊** + 限高 + 可滚动：
    //   · 高度从 ~260 降到 ~150，横竖屏都完整可见；
    //   · 极端小窗下仍可滚动，绝不会再「点不到质量档」。
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.86,
      ),
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        final selected = _srSupported ? _srAppliedMode : SuperResolutionMode.off;
        final canEnable = _srSupported || _canSwitchForSr;
        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.auto_awesome, size: 17, color: cs.primary),
                  const SizedBox(width: 7),
                  const Expanded(
                    child: Text('实时超分辨率 · Anime4K',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 14.5, fontWeight: FontWeight.w700)),
                  ),
                  InkWell(
                    onTap: () => Navigator.of(ctx).pop(),
                    borderRadius: BorderRadius.circular(20),
                    child: const Padding(
                      padding: EdgeInsets.all(4),
                      child: Icon(Icons.close, size: 18),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              if (!_srSupported) ...[
                Text(_srAvailability,
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                const SizedBox(height: 8),
              ],
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final m in SuperResolutionMode.values)
                    if (_isWindows || _isIos || m != SuperResolutionMode.lightweight)
                    ChoiceChip(
                      label: Text(m.label,
                          style: const TextStyle(fontSize: 12.5)),
                      selected: m == selected,
                      showCheckmark: false,
                      avatar: Icon(
                        m == selected
                            ? Icons.check_circle
                            : Icons.circle_outlined,
                        size: 15,
                        color: m == selected ? K.accent : cs.outline,
                      ),
                      onSelected: canEnable || m == SuperResolutionMode.off
                          ? (_) {
                              Navigator.of(ctx).pop();
                              if (_isCurrent(generation)) unawaited(_setSrMode(m));
                            }
                          : null,
                    ),
                ],
              ),
              const SizedBox(height: 10),
              Text(selected.desc,
                  style: TextStyle(fontSize: 12, color: cs.onSurface)),
              const SizedBox(height: 3),
              if (_srSupported)
                Text(
                  '开启自动降档后，持续掉帧时会降低超分档位。',
                  style: TextStyle(fontSize: 10.5, color: cs.onSurfaceVariant),
                ),
            ],
          ),
        );
      },
    );
  }

  /// 切换画面比例（原始 / 16:9 / 4:3 / 铺满）
  void _cycleFitMode() => setState(() => _fitMode = (_fitMode + 1) % 4);

  /// 按倍速档位设置（并记到设置里，下次起播沿用）
  Future<void> _setSpeed(double v) async {
    // 【v2.1.16】倍速切换会让 mpv 短暂重采样/重缓冲，视频输出 fps 可能瞬间掉 0。
    // 打一个 seek 豁免时间戳，避免看门狗把「刚切 2 倍速」误判成黑屏重建。
    _markSeek();
    try {
      _onLongPressEnd();
      await _input?.setRate(v);
    } catch (e) {
      kLog('[播放] 设置倍速失败（忽略）: $e');
    }
    if (mounted && _isMobile && _danmakuStyle.enabled) {
      _syncDanmakuClock(_controller);
    }
    await Store.settings.setPlaybackSpeed(v);
    if (mounted) setState(() {});
  }

  /// 上一集 / 下一集
  ///
  /// 【v2.1.3 · 不让用户思考「源」】三级查找：
  ///   ① 当前线路内的相邻集；
  ///   ② 同源**其他线路**里集号紧邻的集（换线路，自动）；
  ///   ③ **跨源**（详情页注入 [PlayerPage.crossEpisode]）：例如当前源只更到
  ///      第 2 集、别的源已有第 3 集 —— 自动切过去播，用户无感。
  /// 全部找不到才提示「已经最后一集」。
  Future<void> _jumpEpisode(int delta) async {
    if (_episodeJumpPending) return;
    _episodeJumpPending = true;
    _autoNextTimer?.cancel();
    try {
      await _jumpEpisodeInternal(delta);
    } finally {
      _episodeJumpPending = false;
    }
  }

  Future<void> _jumpEpisodeInternal(int delta) async {
    final generation = _switchGen;
    final eps = List<PlayerEpisodeOption>.of(_currentEpisodes)
      ..sort((a, b) => a.sort.compareTo(b.sort));
    final idx = eps.indexWhere((e) => e.sort == _epSort);

    // ① 当前线路内
    if (idx >= 0) {
      final next = idx + delta;
      if (next >= 0 && next < eps.length) {
        await _switchEpisode(eps[next]);
        return;
      }
    } else if (eps.isNotEmpty) {
      // 当前集不在本线路里（切线路后常见）：退化为「跳第一条」
      await _switchEpisode(eps.first);
      return;
    }

    // ② 同源其他线路（按集号找紧邻的一集）
    final adjacent = _epSort + delta;
    for (var i = 0; i < _lines.length; i++) {
      for (final e in _lines[i].episodes) {
        if (e.sort != adjacent) continue;
        if (i != _lineIndex) {
          final lineName = _lines[i].name.isEmpty
              ? '播放线路${i + 1}'
              : _lines[i].name;
          _showHint('切换到 $lineName');
          setState(() => _lineIndex = i);
        }
        await _switchEpisode(e);
        return;
      }
    }

    // ③ 跨源续播（详情页注入）
    // A cross-source jump replaces the player route. Dismiss its discussion
    // and optional episode picker first, or the dialog would be replaced instead.
    if (!mounted || _disposed) return;
    if (_discussionOpen && widget.crossEpisode != null) {
      Navigator.of(context, rootNavigator: true).popUntil((route) => route is! PopupRoute);
    }
    final handled = await (widget.crossEpisode?.call(_epSort, delta) ?? Future.value(false));
    if (handled || !_isCurrent(generation)) return;

    if (_controller?.isCompleted == true) _iosSystemPlayback?.finish();
    _showHint(delta > 0 ? '已经是最后一集' : '已经是第一集');
  }

  /// 切换播放线路（同一源内的「播放线路N」）。
  ///
  /// 行为对齐 Kazumi：切线路后**尽量停在同一个集号**上；如果该线路没有这一集，
  /// 就退到它的第一集（并给出提示，避免用户以为播放器坏了）。
  Future<void> _switchLine(int index, {PlayerEpisodeOption? episode}) async {
    if (index < 0 || index >= _lines.length) return;
    if (index == _lineIndex) return;
    final lines = _lines;
    final target = lines[index];
    if (target.episodes.isEmpty) {
      _showHint('该线路暂无剧集');
      return;
    }

    // 【v2.1.17】集号映射三级兜底：
    //   ① 同 sort（最常见）；
    //   ② 同「序号」——线路 B 可能从第 13 集起编号，sort 对不上但第 3 个就是同一集；
    //   ③ 目标线路第一集（并明确提示，避免用户以为「点错集」）。
    final curSorted = List<PlayerEpisodeOption>.of(_currentEpisodes)
      ..sort((a, b) => a.sort.compareTo(b.sort));
    final tgtSorted = List<PlayerEpisodeOption>.of(target.episodes)
      ..sort((a, b) => a.sort.compareTo(b.sort));
    PlayerEpisodeOption? pick =
        episode ?? tgtSorted.where((e) => e.sort == _epSort).firstOrNull;
    var mappedBy = episode == null ? '同集号' : '手动选集';
    if (pick == null) {
      final idx = curSorted.indexWhere((e) => e.sort == _epSort);
      if (idx >= 0 && idx < tgtSorted.length) {
        pick = tgtSorted[idx];
        mappedBy = '同序号';
      }
    }
    if (pick == null) {
      pick = tgtSorted.first;
      mappedBy = '首集兜底';
    }

    // 【v2.1.17】切线路时保留当前播放位置（同一集才沿用）
    final keepPos = _isMobile
        ? Duration(milliseconds: _switchPositionMs)
        : _controller?.position;
    final sameEpisode = pick.sort == _epSort;
    _showHint('切换到 ${target.name.isEmpty ? "播放线路${index + 1}" : target.name}'
        '（第 ${pick.sort.toStringAsFixed(0)} 集 · $mappedBy）');
    kLog('[播放] 切线路 #$index → ${target.name}：'
        '${_epSort.toStringAsFixed(0)} → ${pick.sort.toStringAsFixed(0)}（$mappedBy）');
    setState(() => _lineIndex = index);
    await _switchEpisode(
      pick,
      carryPosition: sameEpisode ? keepPos : null,
    );
  }

  void _toggleOrientation() {
    _landscape = !_landscape;
    SystemChrome.setPreferredOrientations(_landscape
        ? [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]
        : [DeviceOrientation.portraitUp, DeviceOrientation.portraitDown]);
    SystemChrome.setEnabledSystemUIMode(
        _landscape ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge);
    setState(() {});
  }

  int _episodeIdFor(double sort, List<PlayerLine> lines) {
    if (sort == _epSort && _epId > 0) return _epId;
    if (sort == widget.episodeSort && widget.episodeId > 0) return widget.episodeId;
    final road = lines.where((line) =>
        line.episodes.any((episode) => episode.sort == sort)).firstOrNull;
    if (road == null) return 0;
    final numbers = road.episodes.where((episode) => episode.canMatchBangumi)
        .map((episode) => episode.sort);
    return matchEpisodes(_bangumiEpisodes, numbers)[sort.round()]?.id ?? 0;
  }

  /// 换线路 / 换源重试（手动）
  ///
  /// 用户**明确点了某条线路**时，即使它之前自动切换试过、失败了，
  /// 也要尊重用户选择再试一次（从已试列表里移除）。
  Future<void> _switchTo(KazumiRule rule, String pageUrl, String epTitle, double epSort, {PlayerAlternative? alternative}) async {
    _triedSources.remove(rule.name);
    _triedSources.add(rule.name);
    // 同一个集号才沿用位置
    final keepMs = _isMobile ? _switchPositionMs : _controller?.position.inMilliseconds ?? 0;
    _pendingResumeMs = epSort == _epSort && keepMs > (_isMobile ? 0 : 2000)
        ? keepMs
        : 0;
    final episodeId = _isMobile
        ? _episodeIdFor(epSort, alternative?.lines ?? _lines)
        : (epSort == widget.episodeSort ? widget.episodeId : 0);
    if (!_episodeAware && !_isMobile) _epId = episodeId;
    final reset = _resetForSwitch(rule, pageUrl, epTitle, epSort,
        targetEpisodeId: episodeId, alternative: alternative);
    final generation = _switchGen;
    await reset;
    if (!_isCurrent(generation)) return;
    await _boot(overridePageUrl: pageUrl, overrideRule: rule);
  }

  /// 选集（同一源内的其他分集）：重置尝试记录后按全新会话解析
  ///
  /// 【v2.1.9 · 预载加速】目标集的直链已被 [_preloadNextEpisode] 预解析
  /// 且未过期时，跳过整个解析+预检流程**直接起播**（零等待）；
  /// 预载流起播失败（token 过期等）自动回退常规解析，不引入新失败面。
  Future<void> _switchEpisode(PlayerEpisodeOption ep,
      {Duration? carryPosition}) async {
    // 切集时：同一集号沿用位置；换了集则回到 0（新的一集从头看）
    _pendingResumeMs =
        (carryPosition != null && carryPosition.inMilliseconds > (_isMobile ? 0 : 2000))
            ? carryPosition.inMilliseconds
            : 0;
    // 集 id 只在「同 sort」时才可信，否则置 0（避免把进度写到别的集上）
    final episodeId = _isMobile
        ? _episodeIdFor(ep.sort.toDouble(), _lines)
        : (ep.sort == widget.episodeSort ? widget.episodeId : 0);
    if (!_episodeAware && !_isMobile) _epId = episodeId;
    final rule = _rule;
    if (rule == null) return;
    final pre = _preloaded.remove(_episodeAware ? '${rule.name}|${ep.pageUrl}' : ep.pageUrl);
    final now = DateTime.now();
    final expiry = pre?.info.expiresAtMs;
    final fresh = pre != null &&
        now.difference(pre.at) < _preloadTtl &&
        (expiry == null || now.millisecondsSinceEpoch + 1500 < expiry);
    if (fresh) {
      kLog('[播放] 命中预解析直链，零等待切集');
      _triedSources.clear();
      final reset = _resetForSwitch(rule, ep.pageUrl, ep.title, ep.sort.toDouble(),
          targetEpisodeId: episodeId);
      final generation = _switchGen;
      await reset;
      if (!_isCurrent(generation)) return;
      unawaited(_loadDanmaku());
      try {
        if (await _startPlayback(pre.info, via: '预解析/${pre.via}')) return;
      } catch (error) {
        kLog('[播放] 预载流起播失败：$error');
      }
      if (!_isCurrent(generation)) return;
      _resolveCache.remove('${rule.name}|${ep.pageUrl}');
      await _boot(overridePageUrl: ep.pageUrl, overrideRule: rule, freshAttempt: true);
      return;
    }
    _triedSources.clear();
    final reset = _resetForSwitch(rule, ep.pageUrl, ep.title, ep.sort.toDouble(),
        targetEpisodeId: episodeId);
    final generation = _switchGen;
    await reset;
    if (!_isCurrent(generation)) return;
    await _boot(overridePageUrl: ep.pageUrl, overrideRule: rule, freshAttempt: true);
  }

  /// 在系统浏览器里打开（全部源都失败后的最后手段，Android/Windows 均可用）
  Future<void> _openExternal(String url) async {
    if (url.isEmpty) return;
    final loginSite = loginSiteForEpisode(url);
    if (_isMobile && loginSite != null) {
      final generation = _switchGen;
      final returned = await openSourceAccess(context, loginSite, url);
      if (returned && _isCurrent(generation)) _retryCurrentSource();
      return;
    }
    var opened = false;
    if (!kIsWeb && Platform.isWindows) {
      try {
        // rundll32 url.dll,FileProtocolHandler 是 Windows 上免 url_launcher
        // 的最稳打开方式（不依赖 cmd / 默认浏览器协议注册）。
        await Process.start('rundll32', ['url.dll,FileProtocolHandler', url]);
        opened = true;
      } catch (_) {}
    }
    if (_isIos) {
      try {
        opened = await _iosPlayback.invokeMethod<bool>('openWebPage', url) ?? false;
      } on PlatformException {
        // Keep the existing clipboard fallback.
      }
    }
    if (!opened) {
      // 桌面 Linux/macOS 或启动失败：复制链接 + 提示
      await Clipboard.setData(ClipboardData(text: url));
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Text('播放页链接已复制，可粘贴到浏览器打开'),
          action: SnackBarAction(
            label: '知道了',
            onPressed: () {},
          ),
        ),
      );
    }
  }

  /// 【v2.1.12】页面是否已销毁：起播流程里有多个 await，
  /// 用户可能在「解析中」就按返回 —— 必须让后续流程停手。
  bool _disposed = false;

  @override
  void dispose() {
    // 退出播放页立刻把监测日志落盘（方便用户复现后马上取）
    PlaybackProbe.log('PLAY', 'page dispose ep=${_epSort.toStringAsFixed(0)}');
    PlaybackProbe.flush();
    _disposed = true;
    _foregroundRecovery.cancel();
    _playbackErrorTimer?.cancel();
    // 【v2.1.12】离开播放页时也必须清空解析用 WebView，否则它的声音会继续
    unawaited(_stopResolverWebView());
    // 【v2.1.12】统一走 _teardownAudio（pause → 静音 → await dispose → 关 WebView）
    _saveProgress();
    if (_isMobile) {
      unawaited(Store.progress.flush());
      unawaited(Store.history.flush());
    }
    unawaited(_teardownAudio());
    _outWatchdog?.cancel();
    _outWatchdog = null;
    // 离开播放页必须恢复系统息屏策略，否则会一直阻止息屏
    if (_keepScreenOn) {
      _keepScreenOn = false;
      _setKeepScreenOn(false);
    }
    FocusManager.instance.removeEarlyKeyEventHandler(_onGlobalKey);
    // 必须主动退出全屏：否则用户返回列表页后，窗口仍是无边框全屏状态
    if (_windowFullscreen) {
      windowCtl.exitFullscreen();
      _windowFullscreen = false;
    }
    _uiTimer?.cancel();
    _saveTimer?.cancel();
    _keySeekTimer?.cancel();
    _hintTimer?.cancel();
    _tipTimer?.cancel();
    _autoNextTimer?.cancel();
    _keyFocus.dispose();
    WidgetsBinding.instance.removeObserver(_lifecycle);
    SystemChrome.setPreferredOrientations(
        [DeviceOrientation.portraitUp, DeviceOrientation.portraitDown]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    // 【v2.1.16】mp4 整片缓存改到「离开播放页之后」再跑：
    // 实测在播时预取会把 CDN 带宽抢走，位置 60 秒只前进 11 秒（用户说的「很卡」）。
    // 离开页面后延迟 15 秒再开始（等上一条播放连接彻底释放），限速 1MB/s。

    _controller?.dispose();
    _danmakuGeneration++;
    _sentTimer?.cancel();
    _danmakuApi.dispose();
    if (_isMobile) Store.settings.removeListener(_onDanmakuPreferencesChanged);
    _danmakuClock.dispose();
    _iosBuffering.dispose();
    _input?.close();
    _pendingSeekVisualMs.dispose();
    // 【v2.1.16】缓存区间轮询与通知器
    _rangeTimer?.cancel();
    _rangeTimer = null;
    _brightnessHintTimer?.cancel();
    // 【v2.2.0】离开播放页把屏幕亮度交还系统（否则整机会一直按你的值显示）
    _volumeHintTimer?.cancel();
    MediaCache.instance.releasePlayback(_cacheHandle);
    if (_isMobile) unawaited(ScreenBrightness.reset());
    _epGridCtrl?.dispose();
    _discussionRevision.dispose();
    _cachedRanges.dispose();
    super.dispose();
  }

  // ───────────────────── UI ─────────────────────

  @override
  Widget build(BuildContext context) {
    // 【v1.9.2】快捷键通过 `FocusManager.addEarlyKeyEventHandler` 全局接管
    // （见 `_keyFocus` 处的说明），所以这里不需要再包一层 Focus。
    // 【v2.1.12】Android 竖屏改成「顶部视频 + 下方选集」的布局。
    // 原来视频占满全屏，解析时整屏都是「解析中」，用户既看不到选集也没法换集。
    final portrait = MediaQuery.orientationOf(context) == Orientation.portrait;
    // 【v2.1.12】全屏（横屏）时不使用「视频+选集」布局，避免选集和线路碍事
    final stacked = useMobilePresentation && portrait && !_landscape;
    final pending = useMobilePresentation && (_stage == _Stage.resolving || _stage == _Stage.failed);
    final playing = _stage == _Stage.playing;
    final showControls = pending || (_showUi && !_locked && playing);
    _updateIosRangeVisibility(playing && !_locked && (stacked || _showUi));

    if (stacked) {
      return Scaffold(
        resizeToAvoidBottomInset: false,
        backgroundColor: Theme.of(context).colorScheme.surface,
        body: SafeArea(
          top: false,
          child: Column(
            children: [
              // ── 顶部视频区（16:9，解析/播放都在这里）──
              AspectRatio(
                aspectRatio: 16 / 9,
                child: Container(
                  color: Colors.black,
                  child: Stack(
                    children: [
                      Positioned.fill(child: pending ? _playbackStatus(compact: true) : _body()),
                      if (_stage == _Stage.resolving && _isAndroid && _wvCtrl != null)
                        Positioned(right: 0, bottom: 0, child: _miniWebView()),
                      if (pending || playing) _miniControls(),
                      if (_locked && !pending) _lockBadge(),
                      if (_hint != null) _hintOverlay(_hint!),
                    ],
                  ),
                ),
              ),
              // ── 下方：选集区**撑满剩余高度**（项5）──
              Expanded(child: _episodeStrip(context)),
            ],
          ),
        ),
      );
    }

    final video = Stack(
      children: [
        Positioned.fill(child: pending ? _playbackStatus() : _body()),
        // 阴影只衬托上下工具栏。背景铺到安全区外，中央画面和两侧手势不变。
        if (playing && showControls) ...[
          _barShadow(top: true),
          _barShadow(top: false),
        ],
        Positioned.fill(
          child: SafeArea(
            key: const ValueKey('player-control-layer'),
            top: false,
            minimum: const EdgeInsets.only(bottom: 4),
            child: Stack(children: [
              if (showControls) _bottomBar(),
              if (_stage == _Stage.resolving && _isAndroid && _wvCtrl != null)
                Positioned(right: 10, bottom: 10, child: _miniWebView()),
              if (showControls) _topBar(),
              if (_locked && !pending) _lockBadge(),
              if (_volumeDragging) _volumeHint(),
              if (_brightnessDragging || _brightnessHud) _brightnessHint(),
              if (_stage == _Stage.manualFallback) _manualBar(),
              if (_hint != null) _hintOverlay(_hint!),
              if (_showShortcutTip) _shortcutTip(),
            ]),
          ),
        ),
      ],
    );
    final showEpisodes = _isWindows &&
        !_windowFullscreen &&
        MediaQuery.sizeOf(context).width >= 1000 &&
        (_lines.isNotEmpty || _currentEpisodes.isNotEmpty || _alternatives.isNotEmpty);
    return PopScope(
      // 全屏时不允许直接退出页面，先退回选集界面
      canPop: !_landscape || pending,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _landscape) _toggleOrientation();
      },
      child: Scaffold(
      resizeToAvoidBottomInset: false,
      backgroundColor: Colors.black,
      body: _isWindows
            ? Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: MouseRegion(
                      onHover: (_) {
                        if (_locked || _stage != _Stage.playing) return;
                        if (!_showUi) setState(() => _showUi = true);
                        _autoHideUi();
                      },
                      child: video,
                    ),
                  ),
                  if (showEpisodes)
                    SizedBox(width: 284, child: _episodeStrip(context)),
                ],
              )
            : video,
      ),
    );
  }

  VideoHandle? get _controlsPlayer => _stage == _Stage.playing ? _controller : null;

  bool get _canReparse =>
      !widget.offline && _rule != null && (_pageUrl?.isNotEmpty ?? false) &&
      (_stage == _Stage.playing || _stage == _Stage.failed);

  void _reparseEpisode() {
    if (!_canReparse) return;
    unawaited(_boot(overridePageUrl: _pageUrl, overrideRule: _rule,
        freshAttempt: true, forceResolve: true));
  }

  Widget _miniControls() {
    final c = _controlsPlayer;
    return Stack(
      children: [
        Positioned(
          top: MediaQuery.paddingOf(context).top + 6,
          left: 4,
          child: _miniBtn(Icons.arrow_back_rounded, _closePlayer, label: '返回'),
        ),
        // 【v2.2.0】右上角超分入口：竖屏（非全屏）时顶部控制栏不显示，
        // 所以这里单独放一个，保证任何播放形态都能一键切换档位。
        if (_showSrControl || _brightnessSupported || !widget.offline)
          Positioned(
            // 避开状态栏：竖屏视频区从 y=0 开始，直接 top:6 会被状态栏盖住
            top: MediaQuery.of(context).padding.top + 6,
            right: 6,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_brightnessSupported)
                  Material(
                    color: Colors.black.withValues(alpha: .42),
                    borderRadius: BorderRadius.circular(8),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 2),
                      child: _brightnessChip(),
                    ),
                  ),
                if (_showSrControl) ...[
                  const SizedBox(width: 6),
                  Material(
                    color: Colors.black.withValues(alpha: .42),
                    borderRadius: BorderRadius.circular(8),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 2),
                      child: _srChip(),
                    ),
                  ),
                ],
                if (!widget.offline)
                  _miniBtn(Icons.refresh, _canReparse ? _reparseEpisode : null,
                      solar: 'refresh', label: '重新解析本集'),
                if (widget.subject.id > 0)
                  _miniBtn(Icons.chat_bubble_outline_rounded, _openDiscussion, label: '分集评论'),
              ],
            ),
          ),
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.bottomCenter,
                end: Alignment.topCenter,
                colors: [Colors.black.withValues(alpha: .76), Colors.transparent],
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 4),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _playerTimeline(),
                  ListenableBuilder(
                    listenable: Listenable.merge([c]),
                    builder: (context, _) {
                      final playing = c != null && c.isPlaying && !c.isCompleted;
                      return Row(
                        children: [
                          _miniBtn(
                            playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                            c == null ? null : _togglePlayPause,
                            label: playing ? '暂停' : '播放',
                          ),
                          _miniBtn(
                            _danmakuStyle.enabled
                                ? Icons.subtitles_rounded
                                : Icons.subtitles_off_rounded,
                            _toggleDanmaku,
                            label: '弹幕',
                          ),
                          _miniBtn(Icons.tune_rounded, _openDanmaku, label: '弹幕设置'),
                          if (!widget.offline)
                            Expanded(
                              child: DanmakuPrompt(
                                onTap: c == null ? null : () => _openDanmaku(DanmakuPanelTab.send),
                              ),
                            )
                          else
                            const Spacer(),
                          if (_isIos)
                            _miniBtn(
                              Icons.cast,
                              c == null ? null : _openIosCast,
                              solar: 'screencast',
                              label: '投屏',
                            ),
                          _miniBtn(
                            Icons.fullscreen_rounded,
                            _toggleFullscreen,
                            solar: 'full-screen',
                            label: '全屏',
                          ),
                        ],
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _miniBtn(
    IconData icon,
    VoidCallback? onTap, {
    String? solar,
    required String label,
  }) {
    final color = onTap == null ? Colors.white38 : Colors.white;
    return Padding(
      padding: const EdgeInsets.all(4),
      child: Tooltip(
        message: label,
        child: Material(
          color: Colors.black.withValues(alpha: .42),
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.all(7),
              child: solar == null
                  ? Icon(icon, size: 20, color: color)
                  : SolarIcon(solar, fallback: icon, size: 20, color: color),
            ),
          ),
        ),
      ),
    );
  }

  /// 【v2.1.12】竖屏选集：4 列网格，整齐排列；右侧显示当前线路
  /// 【项5】选集区滚动控制器：集数多时自动把「当前集」滚到可见位置
  ScrollController _ensureEpGridController(
      List<PlayerEpisodeOption> episodes, int columns, double rowExtent) {
    _epGridCtrl ??= ScrollController();
    final sig = '$_lineIndex|${episodes.length}|$_epSort|$columns|$rowExtent';
    if (sig != _epGridSig) {
      _epGridSig = sig;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final c = _epGridCtrl;
        if (c == null || !c.hasClients || _epGridSig != sig) return;
        final idx = episodes.indexWhere((e) => e.sort == _epSort);
        if (idx < 0) return;
        final row = idx ~/ columns;
        final target = (row * rowExtent).clamp(0.0, c.position.maxScrollExtent);
        if ((c.offset - target).abs() > 4) {
          c.animateTo(target,
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOut);
        }
      });
    }
    return _epGridCtrl!;
  }

  /// 【v2.1.18】解析超时按源分档（秒）。
  ///
  /// 实测依据：
  ///   · 普通源（纯 HTTP / 轻量播放页）：12s 足够，太长会让坏线路拖慢换源；
  ///   · 7sefun：.top → .xyz → `?ch=1&js=<JWT>` 两跳 JS 挑战，12s 常卡在最后一跳；
  ///   · sorani：API 取集 + SPA 首屏渲染，实测首字节就要 14~16s。
  int _webviewTimeoutSec(KazumiRule rule) {
    final mobile = _isAndroid || (!kIsWeb && Platform.isIOS);
    if (!mobile) return 22;
    if (_isIos && isDirectVideoSource(rule.name)) {
      return const {'moonci', 'moonic'}.contains(rule.name.toLowerCase()) ? 28 : 22;
    }
    if (rule.name.toLowerCase().contains('sorani')) return 20;
    if (rule.name == '7sefun') return _isIos ? 26 : 15;
    if (rule.searchMode == 'api' && rule.chapterMode == 'api') return 16;
    return 12;
  }

  /// 解析开始 → 6 秒还没结果就把 WebView 露出来（等用户点一下）

  bool _inlineDiscussion = false;
  bool _discussionOpen = false;
  final _discussionRevision = ValueNotifier<int>(0);

  Widget _discussion({bool panel = false}) {
    final line = _currentEpisodes;
    final options = line.where((e) => e.canMatchBangumi).map((e) => e.sort).toList();
    final current = line.where((e) => e.pageUrl == _pageUrl && e.sort == _epSort).firstOrNull;
    final matchable = current?.canMatchBangumi ?? true;
    if (!matchable) options.removeWhere((n) => n == _epSort);
    return EpisodeComments(
      key: ValueKey((_epSort, _epId, _pageUrl)),
      subjectId: widget.subject.id,
      current: _epSort,
      knownId: matchable ? _epId : 0,
      eligible: options,
      hasSourceList: line.isNotEmpty,
      episodes: widget.bangumiEpisodes,
      inPanel: panel,
    );
  }

  Future<void> _openDiscussion() async {
    if (_discussionOpen || _disposed || _danmakuPanelOpen) return;
    _discussionOpen = true;
    _uiTimer?.cancel();
    _onLongPressEnd();
    try {
      await showGeneralDialog<void>(
        context: context,
        barrierDismissible: true,
        barrierLabel: '关闭分集评论',
        barrierColor: Colors.black26,
        transitionDuration: const Duration(milliseconds: 210),
        transitionBuilder: (_, animation, _, child) => SlideTransition(
          position: Tween(begin: const Offset(1, 0), end: Offset.zero)
              .chain(CurveTween(curve: Curves.easeOutCubic)).animate(animation),
          child: child,
        ),
        pageBuilder: (ctx, _, _) {
          final width = MediaQuery.sizeOf(ctx).width;
          return Align(
            alignment: Alignment.centerRight,
            child: SizedBox(
              width: (width - 26).clamp(0.0, 412.0),
              height: double.infinity,
              child: Material(
                color: Theme.of(ctx).colorScheme.surface,
                borderRadius: const BorderRadius.horizontal(left: Radius.circular(20)),
                clipBehavior: Clip.antiAlias,
                child: SafeArea(
                  left: false,
                  child: ValueListenableBuilder(
                    valueListenable: _discussionRevision,
                    builder: (_, _, _) => _discussion(panel: true),
                  ),
                ),
              ),
            ),
          );
        },
      );
    } finally {
      _discussionOpen = false;
      if (mounted && !_disposed && _showUi) _autoHideUi();
    }
  }

  Widget _sectionTabs(int count) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Align(
      alignment: Alignment.centerLeft,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final comments in [false, true])
              Padding(
                padding: const EdgeInsets.only(right: 3),
                child: Semantics(
                  selected: _inlineDiscussion == comments,
                  child: TextButton(
                    onPressed: () => setState(() => _inlineDiscussion = comments),
                    style: TextButton.styleFrom(
                      backgroundColor: _inlineDiscussion == comments
                          ? cs.primaryContainer.withValues(alpha: .65) : null,
                      foregroundColor: _inlineDiscussion == comments
                          ? cs.onPrimaryContainer : cs.onSurfaceVariant,
                      minimumSize: const Size(48, 38),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Text(comments ? '分集评论' : '选集',
                          style: const TextStyle(fontWeight: FontWeight.w600)),
                      if (!comments && count > 0) ...[
                        const SizedBox(width: 5),
                        Text('$count', style: const TextStyle(fontSize: 11)),
                      ],
                    ]),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _episodeStrip(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final eps = _currentEpisodes;
    final titles = _episodeTitles(eps);
    final hasTitles = eps.any((episode) => episode.caption(titles).isNotEmpty);
    final lineLabel = _lineIndex >= 0 && _lineIndex < _lines.length
        ? '线路${_lineIndex + 1}'
        : '线路';

    return Container(
      color: cs.surface,
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (widget.subject.id > 0)
                Expanded(child: _sectionTabs(eps.length))
              else
                Expanded(child: Text('选集 · ${eps.length} 集', style: theme.textTheme.titleSmall)),
              if (!_inlineDiscussion) ...[
                if (_canDownloadEpisodes)
                  IosGlassIconButton(
                    tooltip: '下载当前线路',
                    symbol: 'arrow.down.to.line',
                    onPressed: () => _showLineDownloads(
                      context, _rule, _lines, _lineIndex, eps,
                    ),
                    icon: const SolarIcon('download-minimalistic', fallback: Icons.download_outlined),
                  ),
                if (_canDownloadEpisodes) const SizedBox(width: 6),
                IosGlassIconButton(
                  caption: lineLabel,
                  tooltip: '切换线路 · $lineLabel',
                  symbol: 'arrow.left.arrow.right',
                  onPressed: _showEpisodeSheet,
                  icon: const Icon(Icons.swap_horiz_rounded, size: 18),
                ),
              ],
            ],
          ),
          const SizedBox(height: 10),
          if (_inlineDiscussion)
            Expanded(child: _discussion())
          else if (eps.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Text('暂无剧集',
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: cs.onSurfaceVariant)),
            )
          else
            Expanded(
              child: LayoutBuilder(
                builder: (ctx, box) {
                  const gap = 8.0;
                  final tileWidth = hasTitles ? 144 : 86;
                  final cols = ((box.maxWidth + gap) / (tileWidth + gap))
                      .floor()
                      .clamp(hasTitles ? 1 : 3, 8);
                  final cellHeight = _episodeTileHeight(context, hasTitles);
                  return GridView.builder(
                    padding: EdgeInsets.zero,
                    controller: _ensureEpGridController(eps, cols, cellHeight + gap),
                    gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: cols,
                      mainAxisExtent: cellHeight,
                      mainAxisSpacing: gap,
                      crossAxisSpacing: gap,
                    ),
                    itemCount: eps.length,
                    itemBuilder: (_, index) {
                      final episode = eps[index];
                      final selected = episode.sort == _epSort;
                      return _EpisodeTile(
                        episode: episode,
                        caption: episode.caption(titles),
                        selected: selected,
                        onTap: selected ? null : () => _switchEpisode(episode),
                      );
                    },
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  /// 桌面端快捷键提示条：进播放页后显示几秒，让用户知道有哪些键可用
  bool _showShortcutTip = false;
  Timer? _tipTimer;

  void _maybeShowShortcutTip() {
    if (_isMobile || kIsWeb) return;
    if (Store.settings.shortcutTipShown) return;
    setState(() => _showShortcutTip = true);
    _tipTimer = Timer(const Duration(seconds: 7), () {
      if (mounted) setState(() => _showShortcutTip = false);
    });
    Store.settings.setShortcutTipShown(true);
  }

  Widget _shortcutTip() {
    return Positioned(
      left: 12,
      right: 12,
      bottom: MediaQuery.of(context).padding.bottom + 86,
      child: IgnorePointer(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: .7),
            borderRadius: BorderRadius.circular(10),
          ),
          child: const Text(
            '快捷键：空格 播放/暂停 · ←→ 快退/快进 · ↑↓ 音量 · M 静音\n'
            'N/P 下一集/上一集 · X/Z 倍速加减 · 1/2/3 设为 1x/2x/3x · D 弹幕 · L 锁定',
            textAlign: TextAlign.center,
            style: TextStyle(
                color: Colors.white70, fontSize: 11, height: 1.7,
                decoration: TextDecoration.none),
          ),
        ),
      ),
    );
  }

  /// 快捷键/操作反馈：屏幕中央的短暂提示
  Widget _hintOverlay(String text) {
    return Positioned.fill(
      child: IgnorePointer(
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: .68),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              text,
              style: const TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  decoration: TextDecoration.none),
            ),
          ),
        ),
      ),
    );
  }

  void _retryCurrentSource() {
    if (_stage == _Stage.failed) {
      unawaited(_boot(freshAttempt: true, forceResolve: true));
    }
  }

  Widget _playbackStatus({bool compact = false}) {
    final failed = _stage == _Stage.failed;
    final safe = MediaQuery.paddingOf(context);
    return LayoutBuilder(
      builder: (context, bounds) {
        final top = safe.top + (compact ? 42.0 : 60.0);
        final bottom = compact ? 76.0 : safe.bottom + 86.0;
        final scale = ((bounds.maxHeight - 78) / (top + bottom)).clamp(0.0, 1.0);
        return Padding(
          padding: EdgeInsets.fromLTRB(
            safe.left + 16, top * scale, safe.right + 16, bottom * scale,
          ),
          child: Center(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (!failed) ...[
                    const KLoadingMark(size: 24, color: Colors.white70, strokeWidth: 2),
                    const SizedBox(height: 8),
                  ],
                  Text(
                    failed ? (_error ?? '解析失败') : _statusText,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Colors.white70, fontSize: 13),
                  ),
                  if (failed)
                    OverflowBar(
                      alignment: MainAxisAlignment.center,
                      children: [
                        TextButton(
                          onPressed: _retryCurrentSource,
                          child: const Text('重试', style: TextStyle(color: Colors.white)),
                        ),
                        TextButton(
                          onPressed: _showEpisodeSheet,
                          child: const Text('加载其他线路', style: TextStyle(color: Colors.white)),
                        ),
                      ],
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _body() {
    switch (_stage) {
      case _Stage.resolving:
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              KLoadingMark(size: 34, color: _isAndroid ? Colors.white70 : K.accent, strokeWidth: 2),
              const SizedBox(height: 16),
              Text(_statusText,
                  style: const TextStyle(color: Colors.white70, fontSize: 13)),
              const SizedBox(height: 8),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 48),
                child: Text(
                  '首次解析可能需要几秒，请稍候',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white38, fontSize: 11, height: 1.6),
                ),
              ),
            ],
          ),
        );

      case _Stage.manualFallback:
        return _failureView(
          title: '需要在浏览器里播放',
          message: '当前平台无法内置解析，播放页链接已复制到剪贴板。\n$_manualUrl',
        );

      case _Stage.failed:
        return _failureView(
          title: '解析失败',
          message: _error ?? '未知原因',
        );

      case _Stage.playing:
        final c = _controller;
        // 【v2.1.12】不再用 `!c.initialized` 挡住整棵子树：
        // 视频控件必须先挂上去，mpv 才有 surface 可用（Android 尤其如此）。
        // 未就绪时的「转圈」改成叠在视频上的一个小指示器。
        // 【仅 Android】视频控件必须先挂（mpv 需要 surface）；
        // 桌面保持原判断，未就绪直接转圈。
        if (c == null || (!_isMobile && !c.initialized)) {
          return Center(
            child: KLoadingMark(size: 34, color: _isAndroid ? Colors.white70 : K.accent, strokeWidth: 2),
          );
        }
        final raw = c.aspectRatio;
        // 画面比例：0 原始 / 1 16:9 / 2 4:3 / 3 铺满（按屏幕比例填充，可裁切）
        final ar = _fitMode == 1 ? 16 / 9 : (_fitMode == 2 ? 4 / 3 : raw);
        Widget fitVideo(Widget video) => _fitMode == 3
            ? SizedBox.expand(child: video)
            : Center(child: AspectRatio(aspectRatio: ar, child: video));
        return LayoutBuilder(builder: (context, viewport) {
          final screenW = viewport.maxWidth;
          return GestureDetector(
          key: const ValueKey('player-gesture-area'),
          behavior: HitTestBehavior.opaque,
          onTap: _locked ? null : _toggleUi,
          // 双击：桌面端 = 全屏（PotPlayer / VLC / Kazumi 的一致习惯）；
          //       移动端 = 播放/暂停（手机播放器的通用习惯）。
          // 【v1.9.5】之前两端都是播放/暂停，桌面端用户按习惯双击却没反应，
          // 这也是「不会全屏」的一部分原因。
          onDoubleTap: _locked
              ? null
              : () {
                  if (_isAndroid || (!kIsWeb && Platform.isIOS)) {
                    unawaited(_setPlaying(c, !c.isPlaying || c.isCompleted));
                  } else {
                    _toggleFullscreen();
                  }
                },
          // 长按 2 倍速（松手恢复）
          onLongPressStart: _locked ? null : (_) => _onLongPressStart(),
          onLongPressEnd: _locked ? null : (_) => _onLongPressEnd(),
          onLongPressCancel: _locked ? null : _onLongPressEnd,
          // 滑屏快进/快退（拖动预览，松手 seek）
          onHorizontalDragStart: _locked ? null : (_) => _onSeekDragStart(),
          onHorizontalDragUpdate:
              _locked ? null : (d) => _onSeekDragUpdate(d.delta.dx, screenW),
          onHorizontalDragEnd: _locked ? null : (_) => _onSeekDragEnd(),
          onHorizontalDragCancel: _locked ? null : () {
            if (!_seekDragging) return;
            setState(() => _seekDragging = false);
            _autoHideUi();
          },
          // 右侧竖向拖动调音量
          onVerticalDragStart: _locked
              ? null
              : (d) => _onVolumeDragStart(d.localPosition.dx, screenW),
          onVerticalDragUpdate: _locked
              ? null
              : (d) {
                  final h = viewport.maxHeight;
                  // 【v2.2.0】左半屏竖向拖动 = 亮度；右侧 = 音量
                  if (_brightnessDragging) {
                    _onBrightnessDragUpdate(d.delta.dy, h);
                  } else {
                    _onVolumeDragUpdate(d.delta.dy, h);
                  }
                },
          onVerticalDragEnd: _locked
              ? null
              : (_) {
                  if (_brightnessDragging) {
                    _onBrightnessDragEnd();
                  } else {
                    _onVolumeDragEnd();
                  }
                },
          onVerticalDragCancel: _locked
              ? null
              : () {
                  if (_brightnessDragging) {
                    _onBrightnessDragEnd();
                  } else {
                    _onVolumeDragEnd();
                  }
                },
          child: Stack(
                fit: StackFit.expand,
                children: [
                  fitVideo(
                    KeyedSubtree(
                      key: ObjectKey(c),
                      child: c.videoWidget(fit: _fitMode == 3 ? BoxFit.cover : BoxFit.contain),
                    ),
                  ),
                  // 弹幕时间轴只更新这棵子树，保留视频纹理和控制栏的稳定性。
                  if (_danmakus.isNotEmpty)
                    Positioned.fill(
                      child: ValueListenableBuilder<({int positionMs, bool playing, double speed})>(
                        valueListenable: _danmakuClock,
                        builder: (_, clock, __) => DanmakuLayer(
                          key: _danmakuKey,
                          entries: _danmakus,
                          justSent: _justSent,
                          positionMs: clock.positionMs,
                          style: _danmakuStyle,
                          playing: clock.playing,
                          playbackSpeed: clock.speed,
                        ),
                      ),
                    ),
                  if (_justSent != null && _danmakuStyle.enabled)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: Align(
                          alignment: const Alignment(0, -.38),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: Colors.black54,
                                border: Border.all(color: Colors.white),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                child: Text(_justSent!.text, maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(color: Colors.white,
                                    fontSize: _danmakuStyle.fontSize.clamp(12, 24))),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  // 缓冲指示（v1.5.0：播放中卡顿转圈可见）
                  if (_isIos)
                    ValueListenableBuilder<bool>(
                      valueListenable: _iosBuffering,
                      builder: (_, buffering, child) =>
                          buffering ? child! : const SizedBox.shrink(),
                      child: _bufferingIndicator,
                    )
                  else ListenableBuilder(
                    listenable: c,
                    builder: (_, child) => c.isBuffering && !c.hasError
                        ? child! : const SizedBox.shrink(),
                    child: _bufferingIndicator,
                  ),
                  // 长按 2× 徽标
                  if (_longPressBoost)
                    Positioned(
                      top: 46,
                      left: 0, right: 0,
                      child: IgnorePointer(
                        child: Center(
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: .6),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: const Text('2× 播放中',
                                style: TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.w600)),
                          ),
                        ),
                      ),
                    ),
                  // 滑屏 seek 预览浮层
                  if (_seekDragging)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: Center(
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: .66),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  _seekPreviewMs >= _seekBaseMs
                                      ? Icons.fast_forward
                                      : Icons.fast_rewind,
                                  color: Colors.white, size: 26),
                                const SizedBox(height: 4),
                                Text(
                                  '${_fmt(Duration(milliseconds: _seekPreviewMs))} / ${_fmt(c.duration)}',
                                  style: const TextStyle(
                                      color: Colors.white, fontSize: 13,
                                      fontFamily: K.monoFamily, fontFamilyFallback: K.monoFallback),
                                ),
                                Text(
                                  '${_seekPreviewMs >= _seekBaseMs ? '+' : '-'}${_fmt(Duration(milliseconds: (_seekPreviewMs - _seekBaseMs).abs()))}',
                                  style: const TextStyle(color: Colors.white70, fontSize: 11.5),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
          ),
        );
        });
    }
  }

  /// 失败/兜底页。
  ///
  /// 【v1.9.3 · 修「解析失败只能关窗口重开」】
  /// 旧版这里**只有「重试 / 换线路 / 在浏览器打开」三个按钮，没有返回**。
  /// Windows 上用户碰上解析失败就只能关掉整个应用再开（Android 还能用手势返回，
  /// 桌面端没有这个手势）—— 用户明确反馈过这一点。
  ///
  /// 现在补齐：
  ///   - 顶部固定一条返回栏（← 返回），任何失败形态都有出口；
  ///   - 底部「关闭」按钮；
  ///   - `Esc` / `Backspace` 直接返回（见 `_onKey`）。
  Widget _failureView({required String title, required String message}) {
    final cs = Theme.of(context).colorScheme;
    return SafeArea(
      child: Column(
        children: [
          // ── 返回栏（始终存在，保证「有路可退」）──
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 6, 12, 0),
            child: Row(
              children: [
                IconButton(
                  onPressed: _closePlayer,
                  icon: const Icon(Icons.arrow_back, color: Colors.white, size: 22),
                  tooltip: '返回（Esc）',
                ),
                const Text('返回',
                    style: TextStyle(color: Colors.white70, fontSize: 13)),
                const Spacer(),
                if (_rule != null)
                  Text(_rule!.name,
                      style: TextStyle(
                          color: Colors.white38, fontSize: 11.5, letterSpacing: .5)),
              ],
            ),
          ),
          Expanded(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(28, 8, 28, 24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.error_outline, color: Colors.white54, size: 36),
                    const SizedBox(height: 14),
                    Text(title,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 15,
                            fontWeight: FontWeight.w600)),
                    const SizedBox(height: 8),
                    Text(message,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                            color: Colors.white60, fontSize: 12, height: 1.7)),
                    const SizedBox(height: 20),
                    // 主操作：换一条线路（最可能解决问题）
                    if ((_isIos && _canChooseEpisodes) || _alternatives.isNotEmpty)
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                          onPressed: _isIos ? _showEpisodeSheet : _showAlternatives,
                          icon: const Icon(Icons.swap_horiz, size: 18),
                          label: Text(_isIos ? '选集 / 切换线路'
                              : '换线路（还有 ${_alternatives.length} 条）',
                              style: const TextStyle(fontSize: 13.5)),
                          style: FilledButton.styleFrom(
                            backgroundColor: K.accent,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(K.radiusSm)),
                          ),
                        ),
                      ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () => _boot(
                                overridePageUrl: _pageUrl,
                                overrideRule: _rule,
                                freshAttempt: true,
                                forceResolve: true),
                            icon: const Icon(Icons.refresh, size: 17),
                            label: const Text('重试', style: TextStyle(fontSize: 13)),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.white,
                              side: BorderSide(color: cs.outline.withValues(alpha: .5)),
                              padding: const EdgeInsets.symmetric(vertical: 11),
                            ),
                          ),
                        ),
                        if ((_manualUrl ?? '').isNotEmpty) ...[
                          const SizedBox(width: 10),
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: () => _openExternal(_manualUrl!),
                              icon: const Icon(Icons.open_in_browser, size: 17),
                              label: Text(loginSiteForEpisode(_manualUrl!) != null ? '站点登录' : '浏览器打开',
                                  style: TextStyle(fontSize: 13)),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: Colors.white,
                                side: BorderSide(color: cs.outline.withValues(alpha: .5)),
                                padding: const EdgeInsets.symmetric(vertical: 11),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 18),
                    TextButton.icon(
                      onPressed: _closePlayer,
                      icon: const Icon(Icons.close, size: 16, color: Colors.white54),
                      label: const Text('关闭播放页',
                          style: TextStyle(color: Colors.white54, fontSize: 12.5)),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 关闭播放页并确保窗口状态被还原。
  ///
  /// 必须在这里主动退出全屏：直接 pop 的话窗口会留在无边框全屏状态，
  /// 用户回到列表页看到的是一个没有标题栏、关不掉的窗口（很难受）。
  bool _closing = false;

  Future<void> _closePlayer() async {
    if (_closing) return;
    if (_windowFullscreen) {
      windowCtl.exitFullscreen();
      _windowFullscreen = false;
    }
    // 【v2.1.12】全屏时点返回 = 退出全屏，回到选集界面（不是回详情页）
    if (_isMobile && _stage != _Stage.playing) {
      _closing = true;
      _switchGen++;
      Navigator.of(context).pop();
      return;
    }
    if (_landscape) {
      _toggleOrientation();
      return;
    }
    _closing = true;
    _cancelKeySeek();
    _saveProgress();
    if (_isMobile) {
      unawaited(Store.progress.flush());
      unawaited(Store.history.flush());
    }
    // 先彻底停掉声音，再关页面
    await _teardownAudio();
    if (mounted) Navigator.of(context).maybePop();
  }

  /// 【v2.1.12】彻底释放：暂停 → 静音 → dispose(await) → 清空 WebView/嗅探
  ///
  /// 之前 dispose() 里是 fire-and-forget，media-kit 的 dispose 还没走完
  /// 页面就没了，mpv 的音频线程会继续吐声音 —— 这就是「取消了还有声音」。
  Future<void> _teardownAudio() async {
    _playbackNotification?.clear();
    _iosSystemPlayback?.clear();
    final c = _controller;
    _controller = null;
    if (c != null) {
      try {
        await c.pause();
      } catch (_) {}
      try {
        c.setVolume(0);
      } catch (_) {}
      try {
        await c.dispose();
      } catch (_) {}
    }
    try {
      await _stopResolverWebView();
    } catch (_) {}
    try {
      await AndroidSniffer.close();
    } catch (_) {}
    kLog('[播放] 已彻底释放播放器 / 解析 WebView / 原生嗅探');
  }

  /// 解析时的小窗 WebView：真实加载页面，用户能看到「确实在跑」
  Widget _miniWebView() {
    if (_wvCtrl == null) return const SizedBox.shrink();
    return IgnorePointer(
      child: Opacity(
        opacity: 0.001,
        child: SizedBox(
          width: 1,
          height: 1,
          child: wv.WebViewWidget(key: ObjectKey(_wvCtrl), controller: _wvCtrl!),
        ),
      ),
    );
  }

  Widget _manualBar() {
    return Positioned(
      left: 12,
      right: 12,
      bottom: MediaQuery.of(context).padding.bottom + 14,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: .78),
          borderRadius: BorderRadius.circular(K.radiusSm),
          border: Border.all(color: Colors.white24, width: .8),
        ),
        child: Row(
          children: [
            const Icon(Icons.info_outline, color: Colors.white70, size: 16),
            const SizedBox(width: 8),
            const Expanded(
              child: Text(
                '已切换为网页播放；如未自动播放，请点页面上的播放按钮',
                style: TextStyle(color: Colors.white70, fontSize: 11.5),
              ),
            ),
            if (_alternatives.isNotEmpty)
              TextButton(
                onPressed: _showAlternatives,
                child: const Text('换线路', style: TextStyle(fontSize: 12)),
              ),
            IconButton(
              onPressed: _closePlayer,
              icon: const Icon(Icons.close, color: Colors.white70, size: 18),
            ),
          ],
        ),
      ),
    );
  }

  /// 锁定提示（锁屏后只留一个解锁入口）
  Widget _lockBadge() {
    return Positioned(
      right: 14,
      top: MediaQuery.of(context).padding.top + 14,
      child: GestureDetector(
        onTap: () => setState(() => _locked = false),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: .55),
            borderRadius: BorderRadius.circular(14),
          ),
          child: const Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.lock_outline, size: 16, color: Colors.white70),
              SizedBox(width: 4),
              Text('已锁定 · 点击解锁',
                  style: TextStyle(color: Colors.white70, fontSize: 12)),
            ],
          ),
        ),
      ),
    );
  }

  /// 音量拖动提示层（居中显示）
  Widget _volumeHint() {
    return Center(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: .62),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(_volume > 0 ? Icons.volume_up : Icons.volume_off,
                size: 18, color: Colors.white),
            const SizedBox(width: 8),
            SizedBox(
              width: 90,
              child: LinearProgressIndicator(
                value: _volume,
                backgroundColor: Colors.white24,
                color: Colors.white,
                minHeight: 3,
              ),
            ),
            const SizedBox(width: 8),
            Text('${(_volume * 100).round()}%',
                style: const TextStyle(
                    color: Colors.white, fontSize: 12,
                    fontFamily: K.monoFamily, fontFamilyFallback: K.monoFallback)),
          ],
        ),
      ),
    );
  }

  Widget _barShadow({required bool top}) {
    final safe = MediaQuery.paddingOf(context);
    final height = top ? 76.0 + safe.top : 110.0 + safe.bottom;
    return Positioned(
      left: 0,
      right: 0,
      top: top ? 0 : null,
      bottom: top ? null : 0,
      height: height.clamp(0.0, MediaQuery.sizeOf(context).height * .34),
      child: IgnorePointer(
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: top ? Alignment.topCenter : Alignment.bottomCenter,
              end: top ? Alignment.bottomCenter : Alignment.topCenter,
              colors: const [
                Color(0x92000000),
                Color(0x69000000),
                Color(0x00000000),
              ],
              stops: const [0, .42, 1],
            ),
          ),
        ),
      ),
    );
  }

  Widget _topBar() {
    final title = _currentEpisodeTitle;
    return Positioned(
      left: 0,
      right: 0,
      top: 0,
      child: Padding(
        padding: EdgeInsets.fromLTRB(6, MediaQuery.paddingOf(context).top + 6, 6, 14),
        child: Row(
          children: [
            IconButton(
              onPressed: _closePlayer,
              icon: const Icon(Icons.arrow_back, color: Colors.white, size: 22),
              tooltip: '返回',
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(widget.subject.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          color: Colors.white, fontSize: _isWindows ? 17 : 13.5, fontWeight: FontWeight.w600)),
                  Text(
                    '第 ${_epSort.toStringAsFixed(0)} 集${title.isEmpty ? "" : " · $title"}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: Colors.white60, fontSize: _isWindows ? 13 : 11.5),
                  ),
                  // 【v1.9.2】当前播放线路（Kazumi 也会把线路名显示出来）
                  if (_lines.length > 1 || _rule != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Text(
                        '${_rule?.name ?? ""}'
                        '${_lines.length > 1 ? " · ${_lineName}" : ""}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            color: K.accent.withValues(alpha: .85),
                            fontSize: 10.5),
                      ),
                    ),
                ],
              ),
            ),
            // 【v2.2.0】右上角：亮度 + 超分档位入口
            if (_brightnessSupported) _brightnessChip(),
            if (_showSrControl) _srChip(),
            if (_isAndroid && _stage == _Stage.playing && _adTracePlaybackId != null)
              IconButton(
                onPressed: _markPlaybackAd,
                icon: const Icon(Icons.flag_outlined, color: Colors.white, size: 20),
                tooltip: '标记广告',
              ),
            // 【v2.2.0】投屏到电视（DLNA）
            if (_isIos)
              IconButton(
                onPressed: _controlsPlayer == null ? null : _openIosCast,
                icon: const IosSolarIcon('screencast', fallback: Icons.cast, size: 21),
                tooltip: '投屏',
              ),
            if (_episodeAware && (_isMobile || _stage == _Stage.playing))
              IconButton(
                onPressed: _controlsPlayer == null ? null : _openCast,
                icon: SolarIcon(
                    'screencast',
                    fallback:
                    CastService.instance.isCasting ? Icons.cast_connected : Icons.cast,
                    color: CastService.instance.isCasting
                        ? Colors.white70
                        : Colors.white,
                    size: 20),
                tooltip: '投屏到电视',
              ),
            if (!widget.offline)
              IconButton(
                onPressed: _canReparse ? _reparseEpisode : null,
                icon: SolarIcon('refresh', fallback: Icons.refresh, size: 22,
                    color: _canReparse ? Colors.white : Colors.white38),
                tooltip: '重新解析本集',
              ),
            IconButton(
              onPressed: () => Store.progress.markWatched(
                  widget.subject, _episodeAware ? _epSort : widget.episodeSort,
                  epId: _episodeAware ? _epId : widget.episodeId),
              icon: const Icon(Icons.check_circle_outline, color: Colors.white, size: 21),
              tooltip: '标记已看',
            ),
            if (widget.subject.id > 0)
              IconButton(
                onPressed: _openDiscussion,
                icon: const Icon(Icons.chat_bubble_outline_rounded, color: Colors.white, size: 21),
                tooltip: '分集评论',
              ),
          ],
        ),
      ),
    );
  }

  /// 选集 + 切线路：Kazumi 播放页同款面板。
  ///
  /// 结构（对齐 Kazumi `EpisodeSelectionPanel`）：
  ///   ┌ 番剧名（大标题）
  ///   ├ 「播放线路」下拉按钮 —— 点开列出所有线路，每条显示「N 集」
  ///   ├ 「全部剧集 · N 集」工具条
  ///   └ 剧集列表（逐行，当前集高亮）
  bool get _canDownloadEpisodes =>
      useMobilePresentation && !widget.offline && _rule != null;

  void _showLineDownloads(
    BuildContext context,
    KazumiRule? rule,
    List<PlayerLine> lines,
    int index,
    List<PlayerEpisodeOption> episodes,
  ) {
    if (rule == null) return;
    final line = index >= 0 && index < lines.length ? lines[index] : null;
    final available = line?.episodes ?? episodes;
    final titles = _episodeTitles(available);
    final matches = matchEpisodes(_bangumiEpisodes,
      available.where((ep) => ep.canMatchBangumi).map((ep) => ep.sort));
    final requests = [
      for (final episode in available)
        if (episode.pageUrl.isNotEmpty)
          OfflineRequest(
            subject: widget.subject,
            rule: rule,
            line: line == null ? '默认线路' :
                (line.offlineLabel ?? PlayerLine.downloadLabel(index, line.name)),
            page: episode.pageUrl,
            title: episode.caption(titles).isEmpty
                ? episode.title : episode.caption(titles),
            sort: episode.sort.toDouble(),
            danmakuSort: (matches[episode.sort]?.ep ?? 0) > 0
                ? matches[episode.sort]!.ep.toDouble() : null,
          ),
    ];
    final info = _currentInfo;
    final page = _pageUrl;
    final prepared = <String, ResolvedStream>{
      if (_stage == _Stage.playing && info != null && page != null &&
          rule.name == _rule?.name && index == _lineIndex &&
          requests.any((request) => request.page == page && request.sort == _epSort))
        page: ResolvedStream(
          url: info.url,
          type: info.type,
          headers: info.headers,
          expiresAtMs: info.expiresAtMs,
        ),
    };
    unawaited(showOfflineEpisodePicker(context, requests, prepared: prepared));
  }

  void _showEpisodeSheet() {
    final eps = _currentEpisodes;
    if (eps.isEmpty && _lines.isEmpty && _alternatives.isEmpty && widget.sourceUpdates == null) {
      final browse = widget.browseSources;
      if (browse != null) {
        browse();
        return;
      }
      _showHint('没有可切换的剧集');
      return;
    }
    final sourceRule = _rule;
    final lines = _lines;
    final selectedLine = _lineIndex;
    final currentSort = _epSort;
    final allowDownload = _canDownloadEpisodes;
    showModalBottomSheet(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surface,
      isScrollControlled: true,
      showDragHandle: true,
      constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.85),
      builder: (ctx) => FutureBuilder<List<Episode>>(
        future: widget.bangumiEpisodes,
        builder: (ctx, _) => AnimatedBuilder(
          animation: Listenable.merge([widget.sourceUpdates]),
          builder: (ctx, _) => _EpisodePanel(
            title: widget.subject.displayName,
            sourceName: sourceRule?.name ?? '',
            lines: lines,
            lineIndex: selectedLine,
            alternatives: _alternatives,
            failedSource: _stage == _Stage.failed ? _rule?.name : null,
            episodes: List<PlayerEpisodeOption>.of(eps)
              ..sort((a, b) => a.sort.compareTo(b.sort)),
            titles: _episodeTitles,
            currentSort: currentSort,
            onDownload: !allowDownload ? null : (context, index, alternative, episodes) {
              _showLineDownloads(context, alternative?.rule ?? sourceRule,
                  alternative?.availableLines ?? lines, index, episodes);
            },
            onPickEpisode: (ep, index, alternative) {
              Navigator.pop(ctx);
              final pickedRule = alternative?.rule ?? sourceRule;
              if (pickedRule == null) return;
              if (alternative != null || pickedRule.name != _rule?.name) {
                _switchTo(pickedRule, ep.pageUrl, ep.title, ep.sort.toDouble(),
                  alternative: PlayerAlternative(
                    rule: pickedRule,
                    sourceName: pickedRule.name,
                    lines: alternative?.availableLines ?? lines,
                    lineIndex: index,
                    pageUrl: ep.pageUrl,
                    episodeTitle: ep.title,
                    episodeSort: ep.sort.toDouble(),
                  ),
                );
              } else if (index != _lineIndex) {
                _switchLine(index, episode: ep);
              } else if (ep.pageUrl != _pageUrl || ep.sort != _epSort) {
                _switchEpisode(ep);
              } else if (_stage == _Stage.failed) {
                _retryCurrentSource();
              }
            },
            onPickLine: (i) {
              Navigator.pop(ctx);
              _switchLine(i);
            },
            onPickAlternative: (a) {
              Navigator.pop(ctx);
              _switchTo(a.rule, a.pageUrl, a.episodeTitle, a.episodeSort, alternative: a);
            },
          ),
        ),
      ),
    );
  }

  void _showAlternatives() {
    final alternatives = useMobilePresentation
        ? orderPlaybackSources(
            _alternatives,
            (item) => item.sourceName,
            ready: (item) => !_triedSources.contains(item.sourceName),
            episodeCount: (item) => PlayerLine.episodeCount(item.availableLines),
            mp4: (item) => isMp4PlaybackSource(item.sourceName, [item.pageUrl]),
          )
        : _alternatives;
    showModalBottomSheet(
      context: context,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 14),
              child: Text('切换线路', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final a in alternatives)
                    ListTile(
                      leading: Icon(
                        a.sourceName == _rule?.name
                            ? Icons.radio_button_checked
                            : Icons.radio_button_unchecked,
                        size: 18,
                        color: a.sourceName == _rule?.name ? K.accent : null,
                      ),
                      title: Text(a.sourceName, style: const TextStyle(fontSize: 13.5)),
                      subtitle: Text(
                          '${a.episodeTitle} · ${a.rule.isDirectPlay ? '直链' : '网页解析'}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 11)),
                      onTap: () {
                        Navigator.pop(ctx);
                        _switchTo(a.rule, a.pageUrl, a.episodeTitle, a.episodeSort, alternative: a);
                      },
                    ),
                ],
              ),
            ),
            const SizedBox(height: 6),
          ],
        ),
      ),
    );
  }

  Widget _playerIcon(String name, IconData fallback, double size) =>
      SolarIcon(name, fallback: fallback, size: size, color: Colors.white);

  Widget _playerTimeline() {
    final c = _controlsPlayer;
    final generation = _switchGen;
    return ListenableBuilder(
      listenable: Listenable.merge([c, _cachedRanges, _pendingSeekVisualMs]),
      builder: (context, _) {
        final mediaDuration = c?.duration ?? Duration.zero;
        final hasMediaDuration = mediaDuration > Duration.zero;
        final position = _queuedSeekMs != null || c == null
            ? Duration(milliseconds: _switchPositionMs)
            : _displayPositionForTimeline(c);
        return Listener(
          onPointerDown: (_) => _uiTimer?.cancel(),
          onPointerCancel: (_) => _autoHideUi(),
          onPointerUp: (_) => _autoHideUi(),
          child: PlayerTimeline(
            key: ValueKey(generation),
            position: position,
            duration: Duration(milliseconds: PlaybackInput.durationMs(
                mediaDuration.inMilliseconds, _pendingDurationMs)),
            ranges: hasMediaDuration ? _cachedRanges.value : const [],
            onDragStart: () {
              if (!_isCurrent(generation)) return;
              _timelineDragging = true;
              _clearPendingUserSeek();
              _uiTimer?.cancel();
            },
            onDragEnd: () {
              if (!_isCurrent(generation)) return;
              _timelineDragging = false;
              _autoHideUi();
            },
            onSeek: (target) {
              if (!_isCurrent(generation)) return;
              final current = _controlsPlayer;
              if (current != null) {
                _performUserSeek(current, target);
              } else {
                setState(() => _queuedSeekMs = target.inMilliseconds);
              }
            },
          ),
        );
      },
    );
  }

  Widget _bottomBar() {
    final c = _controlsPlayer;
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: Padding(
        padding: EdgeInsets.fromLTRB(12, 18, 12, useIosPresentation ? 0 : 12),
        child: ListenableBuilder(
          listenable: Listenable.merge([c]),
          builder: (context, _) {
            final playing = c != null && c.isPlaying && !c.isCompleted;
            final speed = c?.speed ?? Store.settings.playbackSpeed;
            final canStep = _currentEpisodes.isNotEmpty || widget.crossEpisode != null;
            Widget action(String label, Widget icon, VoidCallback? invoke, {double width = 44}) =>
                SizedBox(
                  width: width, height: 44,
                  child: IconButton(
                    tooltip: label,
                    onPressed: invoke,
                    padding: EdgeInsets.zero,
                    icon: Opacity(opacity: invoke == null ? .45 : 1, child: icon),
                  ),
                );
            final transport = <Widget>[
              if (canStep)
                action('上一集 (P)', const Icon(Icons.skip_previous_rounded,
                    color: Colors.white, size: 28), () => _jumpEpisode(-1)),
              action(playing ? '暂停' : '播放', _playerIcon(
                  playing ? 'pause-circle' : 'play-circle',
                  playing ? Icons.pause_circle_filled : Icons.play_circle_filled, 36),
                  c == null ? null : () => _setPlaying(c, !playing), width: 48),
              if (canStep)
                action('下一集 (N)', const Icon(Icons.skip_next_rounded,
                    color: Colors.white, size: 28), () => _jumpEpisode(1)),
              const SizedBox(width: 6),
              action(_danmakuStyle.enabled ? '关闭弹幕' : '打开弹幕',
                  Icon(_danmakuStyle.enabled ? Icons.subtitles : Icons.subtitles_off_outlined,
                    color: Colors.white, size: 22), _toggleDanmaku),
              action('弹幕设置', const Icon(Icons.tune_rounded,
                  color: Colors.white, size: 22), _openDanmaku),
            ];
            final options = <Widget>[
              action('快退 10 秒 (←)', _playerIcon('rewind-10-seconds-back', Icons.replay_10, 23),
                  c == null ? null : () => _performUserSeek(c, c.position - const Duration(seconds: 10))),
              action('快进 10 秒 (→)', _playerIcon('rewind-10-seconds-forward', Icons.forward_10, 23),
                  c == null ? null : () => _performUserSeek(c, c.position + const Duration(seconds: 10))),
              const SizedBox(width: 4),
              if (_canChooseEpisodes || widget.browseSources != null)
                IconButton(
                  onPressed: _showEpisodeSheet,
                  icon: _playerIcon('playlist', Icons.view_list, 22),
                  tooltip: '选集 / 切换线路',
                ),
              PopupMenuButton<double>(
                initialValue: speed,
                color: const Color(0xFF1B1B1E),
                iconSize: 18,
                padding: EdgeInsets.zero,
                onSelected: _setSpeed,
                itemBuilder: (_) => _speedPresets
                    .map((s) => PopupMenuItem<double>(
                          value: s,
                          height: 34,
                          child: Text('${s.toStringAsFixed(2).replaceAll(RegExp(r'0+$|\\.$'), '')}×',
                              style: TextStyle(
                                  color: s == speed
                                      ? K.accent
                                      : Colors.white,
                                  fontSize: 13)),
                        ))
                    .toList(),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                  child: Text('${speed.toStringAsFixed(1)}×',
                      style: const TextStyle(
                          color: Colors.white, fontFamily: K.monoFamily, fontFamilyFallback: K.monoFallback, fontSize: 13)),
                ),
              ),
              // 画面比例（原始 / 16:9 / 4:3 / 铺满）
              IconButton(
                onPressed: _cycleFitMode,
                icon: const Icon(Icons.aspect_ratio, color: Colors.white, size: 20),
                tooltip: ['原始', '16:9', '4:3', '铺满'][_fitMode],
              ),
              // 锁屏（防误触）
              // 【v1.9.5 · 关键交互补齐】全屏按钮
              //
              // 之前全屏**只能用 F 键**，界面上没有按钮 —— 用户不知道，
              // 于是反馈「依旧不是全屏观看的 / 不会做就去照搬 Kazumi」。
              // Kazumi 桌面端一直有全屏按钮，这属于基本交互。
              IconButton(
                onPressed: _toggleFullscreen,
                icon: _playerIcon(
                  (_windowFullscreen || _landscape || _webviewFullscreen)
                      ? 'quit-full-screen' : 'full-screen',
                  _windowFullscreen || _landscape || _webviewFullscreen
                      ? Icons.fullscreen_exit
                      : Icons.fullscreen,
                  22,
                ),
                tooltip: (_windowFullscreen || _landscape || _webviewFullscreen)
                    ? '退出全屏 (F/Esc)'
                    : '全屏 (F)',
              ),
              IconButton(
                onPressed: c == null ? null : () => setState(() => _locked = true),
                icon: const Icon(Icons.lock_open_outlined, color: Colors.white, size: 20),
                tooltip: '锁定',
              ),
            ];
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _playerTimeline(),
                LayoutBuilder(
                  builder: (context, bounds) {
                    final available = bounds.maxWidth;
                    final editorWidth = (available * .24).clamp(148.0, 292.0);
                    return SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: ConstrainedBox(
                        constraints: BoxConstraints(minWidth: available),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Row(mainAxisSize: MainAxisSize.min, children: transport),
                            if (!widget.offline)
                              Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 8),
                                child: SizedBox(
                                  width: editorWidth,
                                  child: DanmakuPrompt(
                                    onTap: c == null ? null : () => _openDanmaku(DanmakuPanelTab.send),
                                  ),
                                ),
                              ),
                            IconButtonTheme(
                              data: const IconButtonThemeData(style: ButtonStyle(
                                minimumSize: WidgetStatePropertyAll(Size(42, 44)),
                                padding: WidgetStatePropertyAll(EdgeInsets.all(6)),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              )),
                              child: Row(mainAxisSize: MainAxisSize.min, children: options),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  static String _fmt(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? '$h:$m:$s' : '$m:$s';
  }
}

/// 生命周期：退到后台时保存进度
class _LifecycleListener with WidgetsBindingObserver {
  VoidCallback? onPause;
  VoidCallback? onResume;
  AppLifecycleState? state;
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    this.state = state;
    if (state == AppLifecycleState.paused || state == AppLifecycleState.inactive) {
      onPause?.call();
    } else if (state == AppLifecycleState.resumed) {
      onResume?.call();
    }
  }
}

// ═══════════════════ 选集 + 切线路面板（对齐 Kazumi `EpisodeSelectionPanel`） ═══════════════════

/// Kazumi 的播放页选集面板结构：
///   番剧名（大标题）
///   「播放线路」下拉按钮（显示当前线路名 + 集数，点开列出全部线路）
///   「全部剧集 · N 集」工具条
///   剧集列表（逐行，当前集高亮，可滚动）
///
/// 本实现保持同样信息层级，但用 K酱 的纸墨主题样式。
/// 选集面板（v1.9.3 完全重设计）
///
/// ## 设计目标（用户要求：简洁明了、符合逻辑、方便使用、排版重做）
///
/// 旧设计的问题（都被用户点出来了）：
///   1. **线路切换藏在「下拉按钮」里** —— 要先点一下展开、再点一次选择，两步；
///      而且展开后线路列表**和剧集列表抢同一块空间**，滚动位置会跳。
///   2. **剧集是一条一行** —— 24 集就要滚 24 行，长篇（60+ 集）根本翻不完。
///   3. 信息重复：番剧名 + 「播放线路」+ 「全部剧集 · N 集」三层标题堆在一起。
///
/// 新设计（一次做对，层次只有三层）：
///
/// ```
/// ┌──────────────────────────────────────────────┐
/// │ 番剧名                              DM84     │ ← 标题行（右侧标来源）
/// │ 播放线路   [线路1 · 28集] [线路2 · 28集]      │ ← 芯片横滑，一步切换
/// ├──────────────────────────────────────────────┤
/// │ 第 1 集                                  ▶   │ ← 当前集：整行高亮，最醒目
/// ├──────────────────────────────────────────────┤
/// │ [2] [3] [4] [5] [6] [7] [8] [9]              │ ← 其余集：网格，一屏看几十集
/// │ [10] [11] ...                                 │
/// └──────────────────────────────────────────────┘
/// ```
///
/// 关键改动：
///   - **线路用横向芯片**（不是下拉）：一眼看到有几条、当前是哪条、点一下就切；
///   - **当前集单独一整行**突出显示（它是最需要看清的信息）；
///   - 其余集用网格，标题与集号在同一张卡片上；
///   - 去掉重复的「全部剧集」标题条。
class _EpisodePanel extends StatefulWidget {
  final String title;
  final String sourceName;
  final List<PlayerLine> lines;
  final int lineIndex;
  final List<PlayerEpisodeOption> episodes;
  final Map<int, String> Function(List<PlayerEpisodeOption>) titles;
  final double currentSort;
  final List<PlayerAlternative> alternatives;
  final void Function(PlayerEpisodeOption, int, PlayerAlternative?) onPickEpisode;
  final void Function(BuildContext, int, PlayerAlternative?, List<PlayerEpisodeOption>)? onDownload;
  final void Function(int) onPickLine;
  final void Function(PlayerAlternative) onPickAlternative;
  final String? failedSource;

  const _EpisodePanel({
    required this.title,
    required this.lines,
    required this.lineIndex,
    required this.episodes,
    required this.titles,
    required this.currentSort,
    required this.onPickEpisode,
    required this.onPickLine,
    this.onDownload,
    this.sourceName = '',
    this.alternatives = const [],
    this.onPickAlternative = _noopAlt,
    this.failedSource,
  });

  static void _noopAlt(PlayerAlternative a) {}

  @override
  State<_EpisodePanel> createState() => _EpisodePanelState();
}

class _EpisodePanelState extends State<_EpisodePanel> {
  PlayerAlternative? _source;
  int? _line;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final lines = _source?.availableLines ?? widget.lines;
    final sourceName = _source?.sourceName ?? widget.sourceName;
    final cur = (_line ?? widget.lineIndex).clamp(0, lines.isEmpty ? 0 : lines.length - 1);
    final eps = lines.isNotEmpty ? lines[cur].episodes : widget.episodes;
    final titles = widget.titles(eps);
    final hasTitles = eps.any((episode) => episode.caption(titles).isNotEmpty);
    final choices = <(String, PlayerAlternative?)>[
      if (widget.sourceName.isNotEmpty) (widget.sourceName, null),
      for (final alternative in widget.alternatives)
        if (alternative.sourceName != widget.sourceName)
          (alternative.sourceName, alternative),
    ];
    final sources = useMobilePresentation
        ? orderPlaybackSources(
            choices,
            (choice) => choice.$1,
            ready: (choice) => choice.$1 != widget.failedSource,
            episodeCount: (choice) => choice.$2 == null
                ? PlayerLine.episodeCount(widget.lines, widget.episodes)
                : PlayerLine.episodeCount(choice.$2!.availableLines),
            mp4: (choice) => isMp4PlaybackSource(choice.$1, [
              if (choice.$2 case final alternative?) alternative.pageUrl,
              if (choice.$2 == null)
                for (final episode in widget.episodes) episode.pageUrl,
            ]),
          )
        : choices;

    return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // ══════ 标题 + 来源 + 下载入口 ══════
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 10, 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(
                    widget.title.isEmpty ? '选集' : widget.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium
                        ?.copyWith(fontWeight: FontWeight.w700, height: 1.3),
                  ),
                ),
                if (sourceName.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: K.accent.withValues(alpha: .12),
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Text(sourceName,
                        style: TextStyle(
                            fontSize: 10.5,
                            color: K.accent,
                            fontWeight: FontWeight.w600)),
                  ),
                ],
                if (widget.onDownload != null && eps.any((ep) => ep.pageUrl.isNotEmpty))
                  IosGlassIconButton(
                    tooltip: '下载当前线路',
                    symbol: 'arrow.down.to.line',
                    onPressed: () => widget.onDownload!(context, cur, _source, eps),
                    icon: const SolarIcon('download-minimalistic', fallback: Icons.download_outlined),
                  ),
              ],
            ),
          ),

          // ══════ 播放源（跨源切换） ══════
          if (sources.length > 1) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
              child: Text('播放源',
                  style: theme.textTheme.labelSmall?.copyWith(
                      fontSize: 11,
                      letterSpacing: .8,
                      color: cs.onSurfaceVariant)),
            ),
            SizedBox(
              height: 34,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                itemCount: sources.length,
                separatorBuilder: (_, __) => const SizedBox(width: 8),
                itemBuilder: (_, i) {
                  final (name, alternative) = sources[i];
                  final on = name == sourceName;
                  return GestureDetector(
                    onTap: () {
                      if (on) return;
                      if (widget.onDownload == null && alternative != null) {
                        widget.onPickAlternative(alternative);
                      } else {
                        setState(() {
                          _source = alternative;
                          _line = _source?.lineIndex ?? widget.lineIndex;
                        });
                      }
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: on
                            ? K.accent.withValues(alpha: .14)
                            : cs.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(17),
                        border: Border.all(
                            color: on ? K.accent : cs.outlineVariant, width: .9),
                      ),
                      child: Text(
                        name,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: on ? FontWeight.w700 : FontWeight.w500,
                          color: on ? K.accent : cs.onSurface,
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 6),
          ],

          // ══════ 播放线路 ══════
          if (lines.length > 1)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
                    child: Text('播放线路',
                        style: theme.textTheme.labelSmall?.copyWith(
                            fontSize: 11,
                            letterSpacing: .8,
                            color: cs.onSurfaceVariant)),
                  ),
                  SizedBox(
                    height: 36,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      itemCount: lines.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 8),
                      itemBuilder: (_, i) {
                        final on = i == cur;
                        final cnt = lines[i].episodes.length;
                        final name = lines[i].name.trim();
                        return GestureDetector(
                          onTap: () {
                            if (on) return;
                            if (widget.onDownload == null) {
                              widget.onPickLine(i);
                            } else {
                              setState(() => _line = i);
                            }
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: on ? K.accent : cs.surfaceContainerHigh,
                              borderRadius: BorderRadius.circular(18),
                              border: Border.all(
                                  color: on ? K.accent : cs.outlineVariant,
                                  width: .9),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (on) ...[
                                  const Icon(Icons.play_arrow_rounded,
                                      size: 15, color: Colors.white),
                                  const SizedBox(width: 3),
                                ],
                                Text(
                                  name.isEmpty ? '播放线路${i + 1}' : name,
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight:
                                        on ? FontWeight.w700 : FontWeight.w500,
                                    color: on ? Colors.white : cs.onSurface,
                                  ),
                                ),
                                const SizedBox(width: 5),
                                Text('$cnt',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontFamily: K.monoFamily,
                                      fontFamilyFallback: K.monoFallback,
                                      color: on
                                          ? Colors.white70
                                          : cs.onSurfaceVariant,
                                    )),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),

          if (eps.isNotEmpty) ...[
            const Divider(height: 1),
            Flexible(
              child: GridView.builder(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: hasTitles ? 205 : 84,
                  mainAxisExtent: _episodeTileHeight(context, hasTitles),
                  mainAxisSpacing: 8,
                  crossAxisSpacing: 8,
                ),
                itemCount: eps.length,
                itemBuilder: (_, i) {
                  final ep = eps[i];
                  return _EpisodeTile(
                    episode: ep,
                    caption: ep.caption(titles),
                    selected: _source == null && cur == widget.lineIndex &&
                        ep.sort == widget.currentSort.round(),
                    onTap: () => widget.onPickEpisode(ep, cur, _source),
                  );
                },
              ),
            ),
          ] else
            const SizedBox(height: 12),
        ],
      );
  }
}

double _episodeTileHeight(BuildContext context, bool hasTitle) {
  final scaler = MediaQuery.textScalerOf(context);
  final numberHeight = scaler.scale(13.5) * 1.2;
  final titleHeight = hasTitle ? scaler.scale(12) * 2.4 + 3 : 0;
  final height = numberHeight + titleHeight + 12;
  return height < 44 ? 44 : height;
}

class _EpisodeTile extends StatelessWidget {
  const _EpisodeTile({
    required this.episode,
    required this.caption,
    required this.selected,
    required this.onTap,
  });

  final PlayerEpisodeOption episode;
  final String caption;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final number = '第 ${episode.sort} 集';
    final cs = Theme.of(context).colorScheme;
    final color = selected ? cs.onPrimaryContainer : cs.onSurface;
    return Semantics(
      selected: selected,
      button: true,
      child: Tooltip(
        message: caption.isEmpty ? number : '$number · $caption',
        excludeFromSemantics: true,
        child: Material(
          color: selected ? cs.primaryContainer : cs.surfaceContainerLow,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
            side: BorderSide(
              color: selected ? cs.primary : cs.outlineVariant,
              width: selected ? 1.5 : 1,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: caption.isEmpty
                    ? CrossAxisAlignment.center
                    : CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: caption.isEmpty
                        ? MainAxisAlignment.center
                        : MainAxisAlignment.start,
                    children: [
                      if (selected) ...[
                        Icon(Icons.play_arrow_rounded, size: 14, color: color),
                        const SizedBox(width: 3),
                      ],
                      Flexible(
                        child: Text(
                          number,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: color,
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            height: 1.2,
                          ),
                        ),
                      ),
                    ],
                  ),
                  if (caption.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(
                      caption,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: selected ? color : cs.onSurfaceVariant,
                        fontSize: 12,
                        height: 1.2,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
