/// 本地存储层：收藏 / 观看进度 / 历史 / 设置
/// 全部保存在本机（SharedPreferences + 文档目录 JSON），无登录、无云同步
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models.dart';
import '../api/ad_removal.dart';
import '../api/bangumi_api.dart';
import '../api/source_groups.dart';
import '../api/video_sources.dart';
import '../api/system_proxy.dart';

part 'watch_footprint.dart';

/// 收藏状态（与 Bangumi 编号一致）
enum FavStatus {
  none(0, '未收藏'),
  wish(1, '想看'),
  collect(2, '看过'),
  doing(3, '在看'),
  onHold(4, '搁置'),
  dropped(5, '抛弃');

  final int code;
  final String label;
  const FavStatus(this.code, this.label);
  static FavStatus fromCode(int c) => FavStatus.values.firstWhere((e) => e.code == c, orElse: () => FavStatus.none);
}

class FavEntry {
  final Subject subject;
  FavStatus status;
  final int updatedAt;
  FavEntry({required this.subject, required this.status, required this.updatedAt});

  Map<String, dynamic> toJson() => {'subject': subject.toSnapshot(), 'status': status.code, 'updated_at': updatedAt};
  factory FavEntry.fromJson(Map<String, dynamic> j) => FavEntry(
        subject: Subject.fromSnapshot((j['subject'] as Map?)?.cast<String, dynamic>() ?? {}),
        status: FavStatus.fromCode((j['status'] as num?)?.toInt() ?? 0),
        updatedAt: (j['updated_at'] as num?)?.toInt() ?? 0,
      );
}

class ProgressEntry {
  final Subject subject;
  final Set<double> watchedSorts; // 已看集数（sort 值）
  double lastEpSort; // 最近一次观看的集
  int lastEpId;
  int lastPositionMs; // 该集观看到的位置
  int updatedAt;

  ProgressEntry({
    required this.subject,
    Set<double>? watched,
    this.lastEpSort = 0,
    this.lastEpId = 0,
    this.lastPositionMs = 0,
    this.updatedAt = 0,
  }) : watchedSorts = watched ?? <double>{};

  int get watchedCount => watchedSorts.length;

  Map<String, dynamic> toJson() => {
        'subject': subject.toSnapshot(),
        'watched': watchedSorts.toList(),
        'last_ep_sort': lastEpSort,
        'last_ep_id': lastEpId,
        'last_pos': lastPositionMs,
        'updated_at': updatedAt,
      };

  factory ProgressEntry.fromJson(Map<String, dynamic> j) => ProgressEntry(
        subject: Subject.fromSnapshot((j['subject'] as Map?)?.cast<String, dynamic>() ?? {}),
        watched: ((j['watched'] as List?) ?? const []).map((e) => (e as num).toDouble()).toSet(),
        lastEpSort: (j['last_ep_sort'] as num?)?.toDouble() ?? 0,
        lastEpId: (j['last_ep_id'] as num?)?.toInt() ?? 0,
        lastPositionMs: (j['last_pos'] as num?)?.toInt() ?? 0,
        updatedAt: (j['updated_at'] as num?)?.toInt() ?? 0,
      );
}

class HistoryEntry {
  final Subject subject;
  final int epId;
  final double epSort;
  final String epName;
  final String playUrl; // 上次解析出的播放地址（可能过期）
  final String sourceName;
  final String pageUrl; // 源站播放页（重新解析用）
  int positionMs;
  int durationMs;
  int watchedAt;

  HistoryEntry({
    required this.subject,
    required this.epId,
    required this.epSort,
    this.epName = '',
    this.playUrl = '',
    this.sourceName = '',
    this.pageUrl = '',
    this.positionMs = 0,
    this.durationMs = 0,
    required this.watchedAt,
  });

  Map<String, dynamic> toJson() => {
        'subject': subject.toSnapshot(),
        'ep_id': epId,
        'ep_sort': epSort,
        'ep_name': epName,
        'play_url': playUrl,
        'source': sourceName,
        'page_url': pageUrl,
        'pos': positionMs,
        'dur': durationMs,
        'at': watchedAt,
      };

  factory HistoryEntry.fromJson(Map<String, dynamic> j) => HistoryEntry(
        subject: Subject.fromSnapshot((j['subject'] as Map?)?.cast<String, dynamic>() ?? {}),
        epId: (j['ep_id'] as num?)?.toInt() ?? 0,
        epSort: (j['ep_sort'] as num?)?.toDouble() ?? 0,
        epName: j['ep_name']?.toString() ?? '',
        playUrl: j['play_url']?.toString() ?? '',
        sourceName: j['source']?.toString() ?? '',
        pageUrl: j['page_url']?.toString() ?? '',
        positionMs: (j['pos'] as num?)?.toInt() ?? 0,
        durationMs: (j['dur'] as num?)?.toInt() ?? 0,
        watchedAt: (j['at'] as num?)?.toInt() ?? 0,
      );
}

/// 全局设置
class SettingsStore extends ChangeNotifier {
  static const _kApiBases = 'api_bases';
  static const _kCustomBase = 'custom_base';

  /// 首次启动时的默认反代地址（**用户开箱即用，不用自己填**）
  ///
  /// ## 这个 bug 是怎么被发现的
  ///
  /// 站长在自己电脑上跑得很好、有 6 条数据源且都很快；但发给别人之后，
  /// 别人只有 4 条、还特别卡。原因是**配置差异**而不是代码差异：
  ///
  /// | | 自建反代 | 内置源 | 合计 |
  /// | --- | --- | --- | --- |
  /// | 站长机器 | 2 条（手动填过） | 4 条 | **6 条** |
  /// | 新用户 | **0 条（空）** | 4 条 | **4 条** |
  ///
  /// 内核只认用户设置里那一项，默认空值等于「一个反代都不用」，于是新用户
  /// 全部流量打到 `api.bgm.tv`（国内直连实测 21 秒超时）和几个死镜像上。
  ///
  /// 所以这里给一个**非空的默认值**，让任何一台新机器第一次打开就有反代。
  ///
  /// ## 为什么是两条
  ///
  /// 这两条是实测都可用的（各 4 次 `/v0/subjects/400602`）：
  ///
  ///     https://bgm.kchan.top   759ms   4/4
  ///     https://api.kchan.top   722ms   4/4
  ///
  /// 但 Cloudflare 到国内的链路会抖（同一域名有时 700ms、有时 9s），
  /// 单条一出问题整轮就慢。填两条后它们都进 `bases` 池，配合竞速 + 冷却表，
  /// 一条被限速另一条顶上 —— 这正是站长自己机器上「6 条都很快」的配置。
  ///
  /// 注意：**不要**默认用 `https://kchan.top`。那是官网 Worker（包体 1.1MB，
  /// 还把 /calendar 再转一跳给 api.kchan.top），实测 8.8s / 0~1 成功，
  /// 明显不适合当 API 基址。用设置页填／清空仍可自行改。
  ///
  /// 多条用换行分隔（`_apply()` 支持换行 / `|` / `,` / `;`）。
  /// 【v2.1.12】只留一条：`api.kchan.top` 实测中位 3810ms（同一 Worker
  /// 的另一个入口，路由更差），留着会拖慢整轮竞速。
  static const _kDefaultCustomBase = 'https://bgm.kchan.top';

  static const _kIpPinCache = 'ip_pin_cache';

  static const _kImageProxyMode = 'img_proxy_mode';
  static const _kImageProxyPrefix = 'img_proxy_prefix';
  static const _kThemeMode = 'theme_mode'; // 0 系统 1 浅色 2 深色

  /// 界面主题选择：
  ///   'auto'    = 自动（远程节日主题在生效期内自动启用，默认）
  ///   'default' = 强制原主题（纸墨朱红）
  ///   <themeId> = 指定某个远程主题（如 'test-teal-20261104'）
  static const _kThemeChoice = 'theme_choice';
  static const _kSnowfallEnabled = 'snowfall_enabled';

  /// 广告过滤开关（默认开）
  static const _kAdFilter = 'ad_filter';
  static const _kSearchHistory = 'search_history';
  static const _kAutoNext = 'auto_next';
  static const _kPlayerBrightness = 'player_brightness_percent';
  static const _kPlayerVolume = 'player_volume_gain';
  static const _kPlaybackSpeed = 'playback_speed'; // v1.8.0 倍速记忆
  static const _kSuperResolution = 'super_resolution'; // v2.2.0 超分档位（0关/1效率/2质量）
  static const _kWindowsSuperResolution = 'super_resolution_windows';
  static const _kSuperResolutionAutoDowngrade = 'super_resolution_auto_downgrade';
  static const _kSplashOverride = 'splash_override'; // v2.2.0 开屏公告本地自定义（JSON）
  static const _kSplashSeenId = 'splash_seen_id'; // v2.2.0 已读过的开屏公告 id
  static const _kShortcutTipShown = 'shortcut_tip_shown'; // v1.9.2 快捷键提示只显示一次
  static const _kSourceGroups = 'source_groups'; // v1.9.3 线路大类偏好
  static const _kSourceOverrides = 'source_overrides'; // v1.9.3 单源开关覆盖
  static const _kDanmakuEnabled = 'danmaku_enabled';
  static const _kDanmakuAppId = 'danmaku_app_id';
  static const _kDanmakuAppSecret = 'danmaku_app_secret';
  static const _kDanmakuOpacity = 'danmaku_opacity';
  static const _kDanmakuFontSize = 'danmaku_font_size';
  static const _kDanmakuFollowSpeed = 'danmaku_follow_speed';
  static const _kDanmakuShowTop = 'danmaku_show_top';
  static const _kDanmakuShowBottom = 'danmaku_show_bottom';
  static const _kDanmakuBlockedWords = 'danmaku_blocked_words';
  static const _kDanmakuApiBaseUrl = 'danmaku_api_base_url';
  // v1.4.0：网络出口（代理）设置
  static const _kProxyFollowSystem = 'proxy_follow_system';
  static const _kProxyManualEnabled = 'proxy_manual_enabled';
  static const _kProxyManualUrl = 'proxy_manual_url';
  // v2.1.0：规则库自动更新
  static const _kRulesAutoUpdate = 'rules_auto_update';
  static const _kRulesLastCheckMs = 'rules_last_check_ms';

  /// 【v2.1.12】启动公告：上次点「我知道了」的时间（14 天内不再显示）
  static const _kAnnouncementAtMs = 'announcement_closed_at_ms';

  /// 上次「自动更新弹窗」的时间戳与对应版本号（按版本区分，新版本发布立即提示）
  static const _kUpdatePromptAtMs = 'update_prompt_at_ms';
  static const _kUpdatePromptVersion = 'update_prompt_version';
  static const _kFollowAutoScan = 'follow_auto_scan';

  late SharedPreferences _sp;
  /// SharedPreferences 不可用时的降级标志：此时所有写入只留在内存，
  /// 应用仍能正常使用（只是重启后设置不保留），不会崩溃。
  bool _spReady = false;

  List<String> apiBases = List.of(BangumiApi.presetBases);
  // 默认就给反代（不是空串）。SharedPreferences 读不到时也能带着默认值跑，
  // 否则「prefs 不可用」的机器会退化成 0 条反代 —— 正是本次 bug 的形态。
  String customBase = _kDefaultCustomBase;

  /// 上次优选出的 Cloudflare 边缘 IP（用于启动即用，避免首屏重探）
  String ipPinCache = '';
  int imageProxyMode = 0;
  String imageProxyPrefix = '';
  int themeMode = 0;

  /// 界面主题选择（见 [_kThemeChoice]）
  ///
  /// 安卓默认配色。其他平台保持自动，远程节日主题在生效期内自动套用。
  /// 用户如果想换回原主题，可在「设置 → 外观 → 界面主题」里切到「原主题」，
  /// 选择会持久化，之后推送的新主题也不会覆盖他的选择。
  String themeChoice = Platform.isAndroid ? 'default' : 'auto';
  /// 页面飘雪与导航栏积雪/冰封开关（可在「设置 → 外观」关闭）
  bool snowfallEnabled = true;

  /// 广告过滤：从播放列表里物理剔除广告分片（默认开）
  bool adFilterEnabled = true;

  bool autoNext = true;
  /// v1.8.0：倍速记忆（默认 1.0）
  double playbackSpeed = 1.0;

  // No stored override means system backlight and unattenuated media volume.
  double? playerBrightness;
  double? playerVolume;

  /// 实时超分档位：0=关闭，1=效率档，2=质量档，3=Windows 轻量档。
  int superResolutionMode = 0;
  bool superResolutionAutoDowngrade = true;

  /// 【v2.2.0】开屏公告的本地自定义内容（JSON 文本）。
  ///
  /// 空 = 用内置默认公告。非空 = 用这里的内容（可来自「设置 → 公告」里的编辑，
  /// 也可来自远程下发的 splash 字段），这样**不用重装 APK** 就能改公告。
  String splashOverrideJson = '';

  /// 【v2.2.0】已读过的开屏公告 id（换了 id 就再弹一次，即使还没到 14 天）
  String splashSeenId = '';
  List<String> searchHistory = [];

  /// 弹幕（弹弹play开放平台）：默认开启；凭证由用户自填
  bool danmakuEnabled = true;
  String danmakuAppId = '';
  String danmakuAppSecret = '';
  /// 弹幕不透明度 0.1~1.0
  double danmakuOpacity = 1.0;
  /// 弹幕字号
  double danmakuFontSize = 20;
  bool danmakuFollowSpeed = true;
  bool danmakuShowTop = true;
  bool danmakuShowBottom = false;
  List<String> danmakuBlockedWords = const [];
  /// 自建 danmu_api 聚合实例地址（空 = 未配置）
  String danmakuApiBaseUrl = '';

  /// 网络出口：是否跟随系统代理（Windows 读注册表）
  bool proxyFollowSystem = true;
  /// 手动代理开关
  bool proxyManualEnabled = false;
  /// 手动代理地址，如 `127.0.0.1:7890`
  String proxyManualUrl = '';

  /// 【v2.1.0】规则库自动更新：启动时在后台检查 KazumiRules 远程更新
  /// （失败不影响现有规则；关掉后仍可在设置页手动刷新）
  bool rulesAutoUpdate = true;

  /// 【v2.1.0】上次检查远程规则目录的时间戳（毫秒）。
  ///
  /// 落盘是为了让 [RuleUpdater.autoInterval] 的节流跨重启生效 ——
  /// 否则每次冷启动都会打一次远程仓库。
  int rulesLastCheckMs = 0;

  /// 【v2.1.0】追番更新检测：启动时在后台扫描「在看/想看」的番出新集没有
  /// （失败只是没提示，不影响追番列表与播放）
  bool followAutoScan = true;

  Future<void> init() async {
    // SharedPreferences 依赖原生插件。若插件未注册（例如 APK 打包时
    // GeneratedPluginRegistrant 缺失）会抛 MissingPluginException，
    // 这里必须吞掉并降级，否则后续所有 _sp.xxx 都会抛
    // LateInitializationError 导致界面崩溃。
    try {
      _sp = await SharedPreferences.getInstance();
      _spReady = true;
    } catch (e) {
      debugPrint('SharedPreferences unavailable, fallback to memory: $e');
      _spReady = false;
    }
    if (_spReady) {
      // 【v2.1.10】空字符串也回落到默认反代。
      //
      // 只判 `?? 默认值` 是不够的：老版本可能已经把空串存进了
      // shared_preferences（用户从没进过设置页，但某处写了 `''`），
      // 那样 `getString` 返回 ''（不是 null），默认值就不会生效 ——
      // 这正是「有的机器 6 条源、有的机器 4 条源」的另一半原因。
      // 现在 empty 与 null 一视同仁，升级上来也会自动补上反代。
      final savedCustomBase = _sp.getString(_kCustomBase);
      customBase = (savedCustomBase == null || savedCustomBase.trim().isEmpty)
          ? _kDefaultCustomBase
          : savedCustomBase;
      apiBases = _sp.getStringList(_kApiBases) ?? List.of(BangumiApi.presetBases);
      ipPinCache = _sp.getString(_kIpPinCache) ?? '';
      imageProxyMode = _sp.getInt(_kImageProxyMode) ?? 0;
      imageProxyPrefix = _sp.getString(_kImageProxyPrefix) ?? '';
      themeMode = _sp.getInt(_kThemeMode) ?? 0;
    themeChoice = _sp.getString(_kThemeChoice) ??
        (Platform.isAndroid ? 'default' : 'auto');
    snowfallEnabled = _sp.getBool(_kSnowfallEnabled) ?? true;
    adFilterEnabled = _sp.getBool(_kAdFilter) ?? true;
      autoNext = _sp.getBool(_kAutoNext) ?? true;
      playbackSpeed = _sp.getDouble(_kPlaybackSpeed) ?? 1.0;
      playerBrightness = _sp.getDouble(_kPlayerBrightness)?.clamp(1.0, 100.0);
      playerVolume = _sp.getDouble(_kPlayerVolume)?.clamp(0.0, 1.0);
      final legacySuperResolution = _sp.getInt(_kSuperResolution) ?? 0;
      superResolutionMode = Platform.isWindows
          ? _sp.getInt(_kWindowsSuperResolution) ??
              (legacySuperResolution == 2 ? 3 : legacySuperResolution)
          : legacySuperResolution;
      superResolutionAutoDowngrade =
          _sp.getBool(_kSuperResolutionAutoDowngrade) ?? true;
      splashOverrideJson = _sp.getString(_kSplashOverride) ?? '';
      splashSeenId = _sp.getString(_kSplashSeenId) ?? '';
      shortcutTipShown = _sp.getBool(_kShortcutTipShown) ?? false;
      // 线路大类偏好 / 单源覆盖（解析失败时保持默认）
      try {
        final sg = _sp.getString(_kSourceGroups);
        if (sg != null && sg.isNotEmpty) {
          sourceGroupsJson = jsonDecode(sg) as Map<String, dynamic>;
        }
      } catch (_) {
        sourceGroupsJson = const {};
      }
      try {
        final so = _sp.getString(_kSourceOverrides);
        if (so != null && so.isNotEmpty) {
          final m = jsonDecode(so) as Map<String, dynamic>;
          sourceOverrides = {
            for (final e in m.entries) e.key: e.value == true
          };
        }
      } catch (_) {
        sourceOverrides = const {};
      }
      searchHistory = _sp.getStringList(_kSearchHistory) ?? [];
      danmakuEnabled = _sp.getBool(_kDanmakuEnabled) ?? true;
      danmakuAppId = _sp.getString(_kDanmakuAppId) ?? '';
      danmakuAppSecret = _sp.getString(_kDanmakuAppSecret) ?? '';
    danmakuOpacity = (_sp.getDouble(_kDanmakuOpacity) ?? 1.0).clamp(0.1, 1.0);
    danmakuFontSize = (_sp.getDouble(_kDanmakuFontSize) ?? 20).clamp(10.0, 40.0);
    danmakuFollowSpeed = _sp.getBool(_kDanmakuFollowSpeed) ?? true;
    danmakuShowTop = _sp.getBool(_kDanmakuShowTop) ?? true;
    danmakuShowBottom = _sp.getBool(_kDanmakuShowBottom) ?? false;
    danmakuBlockedWords = List.unmodifiable(
      (_sp.getStringList(_kDanmakuBlockedWords) ?? const <String>[])
          .map((word) => word.trim())
          .where((word) => word.isNotEmpty),
    );
    danmakuApiBaseUrl = _sp.getString(_kDanmakuApiBaseUrl) ?? '';
      proxyFollowSystem = _sp.getBool(_kProxyFollowSystem) ?? true;
      proxyManualEnabled = _sp.getBool(_kProxyManualEnabled) ?? false;
      proxyManualUrl = _sp.getString(_kProxyManualUrl) ?? '';
      rulesAutoUpdate = _sp.getBool(_kRulesAutoUpdate) ?? true;
      rulesLastCheckMs = _sp.getInt(_kRulesLastCheckMs) ?? 0;
    announcementClosedAtMs = _sp.getInt(_kAnnouncementAtMs) ?? 0;
    updatePromptAtMs = _sp.getInt(_kUpdatePromptAtMs) ?? 0;
    updatePromptVersion = _sp.getString(_kUpdatePromptVersion) ?? '';
    lastInstalledVersion = _sp.getString('last_installed_version') ?? '';
    seenReleaseNotes = _sp.getString('seen_release_notes') ?? '';
      followAutoScan = _sp.getBool(_kFollowAutoScan) ?? true;
    }
    _apply();
  }

  /// 安全写入：SharedPreferences 不可用时静默跳过（仅内存态）。
  Future<void> _w(Future<void> Function() f) async {
    if (!_spReady) return;
    try {
      await f();
    } catch (e) {
      debugPrint('settings write failed: $e');
    }
  }

  void _apply() {
    // 【v2.1.10 · 多反代冗余】
    //
    // 用户反馈「一下卡一下流畅，必须要稳定」。单个反代地址即使优选过 IP，
    // 被限速时也会整轮拖慢 —— 这里让「自建反代」也支持**填多个**，
    // 与图片反代共用同一套分隔语法（换行 / `|` / `,` / `;`）。
    //
    // 多个地址都会进 `bases` 池，配合竞速 + 冷却表，
    // 某个被限速时另一个顶上 —— 这就是「保险」。
    final customs = <String>[];
    for (final part in customBase.split(RegExp(r'[\n\r|,;]+'))) {
      final t = part.trim();
      if (t.isEmpty || !t.startsWith('http')) continue;
      if (!customs.contains(t)) customs.add(t);
    }

    final list = <String>[
      ...customs,
      ...apiBases,
    ];
    // 去重保序
    final seen = <String>{};
    final bases = list
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty && seen.add(e))
        .toList();
    BangumiApiHolder.api.bases = bases;
    // 【v1.9.1】把自定义图片反代同时接到新的候选链上。
    //
    // 背景：老代码只设了 `ImageProxy.customPrefix`（mode=2 用的「前缀拼接」写法），
    // 而 v1.9.1 的候选链走的是 `customImageBase` —— 结果是**设置页填了图片反代
    // 也完全不起作用**（用户看到「填了还是慢/还是不显示图」的直接原因）。
    // 这里两个字段一起设，两种写法都能生效。
    ImageProxy.mode = imageProxyMode;
    ImageProxy.customPrefix = imageProxyPrefix;
    // 【v2.1.9 · 一处填、两处用】封面图片反代未单独配置时，自动复用
    // 「自建反代」地址——自建的 Worker 同时反代 API 与 /pic/ 图片
    // （见桌面《K酱-反代Worker-最优版.js》），一份地址两处生效。
    // 单独填过图片反代的用户不受影响（各自独立，优先级照旧）。
    ImageProxy.customImageBase = imageProxyPrefix.trim().isNotEmpty
        ? imageProxyPrefix
        : (customBase.trim().startsWith('http') ? customBase.trim() : '');
    proxySettings.followSystem = proxyFollowSystem;
    proxySettings.manualEnabled = proxyManualEnabled;
    proxySettings.manualUrl = proxyManualUrl;

    // 【v1.9.3】把「线路大类」与「单源开关」同步到 SourceRegistry，
    // 这样详情页的 active 列表会同时尊重这两类设置。
    SourceRegistry.invalidate(); // 规则/设置变了 → 重建源列表
    SourceRegistry.groupPrefs = SourceGroupPrefs.fromJson(sourceGroupsJson);

    // 【v1.9.4 · 修「手机端线路和电脑端不同步」的关键一步】
    //
    // `sourceOverrides` 是「用户开关过哪些源」的**全量快照**。
    // 老版本（v1.9.0）默认只开 AGE + DM84；用户哪怕从没动过设置，
    // 升级后也会带着这份旧快照，于是新的默认线路（7sefun/FQDM/…）永远不生效
    // —— 表现就是「手机端线路和电脑端不一样、像落后一个版本」。
    //
    // 修法：若快照里的「启用集合」恰好等于**历史某个默认集合**
    // （说明用户从没自定义过），就丢掉它、改用当前默认。
    // 只认已知的旧默认，用户真正自定义过的组合不会被误删。
    var overrides = sourceOverrides;
    if (overrides.isNotEmpty && _looksLikeLegacyDefaults(overrides)) {
      debugPrint('[设置] 检测到旧版默认线路快照 → 升级为当前默认线路');
      overrides = const {};
      sourceOverrides = const {};
      unawaited(_w(() => _sp.remove(_kSourceOverrides)));
    }
    // 【v2.2.2】新接入 anime7 / akianime：老用户的开关快照里没有这两条，
    // 一次性打开（只做一次，之后用户自己关掉不会被覆盖）。
    if (_spReady && _sp.getBool('sources_v222_seeded') != true) {
      for (final name in const ['anime7', 'akianime']) {
        if (overrides[name] != true) {
          overrides = {...overrides, name: true};
        }
      }
      sourceOverrides = overrides;
      unawaited(_w(() => _sp.setString(
          _kSourceOverrides, jsonEncode(overrides))));
      unawaited(_w(() => _sp.setBool('sources_v222_seeded', true)));
      debugPrint('[设置] 已启用新线路 anime7 / akianime');
    }

    // 【v2.2.2】anime7 / baimao 撤线（用户要求）：老用户里已开启的强制关掉
    if (_spReady && _sp.getBool('sources_drop_anime7_baimao') != true) {
      var changed = false;
      for (final name in const ['anime7', 'baimao']) {
        if (overrides[name] != false) {
          overrides = {...overrides, name: false};
          changed = true;
        }
      }
      if (changed) {
        sourceOverrides = overrides;
        unawaited(_w(() => _sp.setString(
            _kSourceOverrides, jsonEncode(overrides))));
      }
      unawaited(_w(() => _sp.setBool('sources_drop_anime7_baimao', true)));
      debugPrint('[设置] 已撤掉 anime7 / baimao');
    }

    // 【v2.2.0】xigua 撤线：CDN 有 429 限流（分片全被拒）+ 解析 23 秒
    // + 主列表分片在子列表上 → 播不出来。不管用户之前开没开，直接关掉。
    if (overrides.isNotEmpty && overrides['xigua'] == true) {
      debugPrint('[设置] xigua 已撤线（429 限流），自动关闭');
      overrides = {...overrides, 'xigua': false};
      sourceOverrides = overrides;
      unawaited(_w(() => _sp.setString(
          _kSourceOverrides, jsonEncode(overrides))));
    }
    // 【v2.3.5】mutefun 默认启用（支持应用内验证码）：对老用户只补开一次，
    // 之后用户手动关闭不会被再次覆盖。
    if (_spReady && _sp.getBool('sources_v235_mutefun_seeded') != true) {
      if (overrides['mutefun'] != true) {
        overrides = {...overrides, 'mutefun': true};
        sourceOverrides = overrides;
        unawaited(_w(() => _sp.setString(
            _kSourceOverrides, jsonEncode(overrides))));
      }
      unawaited(_w(() => _sp.setBool('sources_v235_mutefun_seeded', true)));
      debugPrint('[设置] 已默认启用线路 mutefun');
    }
    // 【v2.3.5】giriGiriLove / milimili / LMM 默认启用：对老用户只补开一次，
    // 之后用户手动关闭不会被再次覆盖。
    if (_spReady && _sp.getBool('sources_v235_extra_seeded') != true) {
      var changed = false;
      for (final name in const ['giriGiriLove', 'milimili', 'LMM']) {
        if (overrides[name] != true) {
          overrides = {...overrides, name: true};
          changed = true;
        }
      }
      if (changed) {
        sourceOverrides = overrides;
        unawaited(_w(() => _sp.setString(
            _kSourceOverrides, jsonEncode(overrides))));
      }
      unawaited(_w(() => _sp.setBool('sources_v235_extra_seeded', true)));
      debugPrint('[设置] 已默认启用线路 giriGiriLove / milimili / LMM');
    }
    for (final e in overrides.entries) {
      SourceRegistry.setEnabled(e.key, e.value);
    }
  }

  /// 这份开关快照是不是「历史版本的默认值」（说明用户没自定义过）
  ///
  /// 已知历史默认：
  ///   v1.9.0 / v1.9.1 → 只开 {AGE, DM84}（AGE 后来实测已失效）
  ///   更早内测        → 只开 {AGE}
  static bool _looksLikeLegacyDefaults(Map<String, bool> o) {
    final on = o.entries.where((e) => e.value).map((e) => e.key).toSet();
    if (on.isEmpty) return false;
    const legacyV190 = {'AGE', 'DM84'};
    if (on.length == legacyV190.length && on.containsAll(legacyV190)) {
      return true;
    }
    if (on.length == 1 && on.contains('AGE')) return true;
    // 【v2.2.0】升级到 2.2.0 的默认线路（新增 9ciyuan/brovod/ant）时，
    // 老用户手里的快照正是 v2.1.x 的默认集合 —— 同样视为「没自定义过」，
    // 直接换成新默认，否则新增线路对他们永远不生效（用户反馈「没看到 9ciyuan」）。
    const legacyV21 = {'MXdm', 'moonci', 'sorani', 'FQDM', 'ezdmw', 'gpjda'};
    if (on.length == legacyV21.length && on.containsAll(legacyV21)) return true;
    // 【v2.2.2】上一版默认（DM84 第一、没有 anime7/akianime）
    const legacyV221 = {
      'DM84', 'MXdm', 'moonci', 'sorani', 'FQDM', 'ezdmw', 'gpjda',
    };
    if (on.length == legacyV221.length && on.containsAll(legacyV221)) {
      return true;
    }
    const legacyV2112 = {'MXdm', 'aafun', 'FQDM', 'ezdmw', 'gpjda'};
    if (on.length == legacyV2112.length && on.containsAll(legacyV2112)) {
      return true;
    }
    return false;
  }

  /// 页面飘雪与导航栏冰封开关
  Future<void> setSnowfallEnabled(bool v) async {
    if (snowfallEnabled == v) return;
    snowfallEnabled = v;
    await _w(() => _sp.setBool(_kSnowfallEnabled, v));
    notifyListeners();
  }

  /// 【v2.1.0】规则库自动更新开关
  Future<void> setRulesAutoUpdate(bool v) async {
    rulesAutoUpdate = v;
    await _w(() => _sp.setBool(_kRulesAutoUpdate, v));
    notifyListeners();
  }

  /// 【v2.1.0】记录上次检查远程规则目录的时间
  /// 上次关闭启动公告的时间戳（毫秒），0 = 从未看过
  int announcementClosedAtMs = 0;

  /// 上次自动更新弹窗的时间戳（毫秒）与版本号
  int updatePromptAtMs = 0;
  String updatePromptVersion = '';
  String lastInstalledVersion = '';
  String seenReleaseNotes = '';

  Future<void> rememberReleaseNotes(String version) async {
    seenReleaseNotes = version;
    await _w(() => _sp.setString('seen_release_notes', version));
  }

  Future<void> rememberInstalledVersion(String value) async {
    lastInstalledVersion = value;
    await _w(() => _sp.setString('last_installed_version', value));
  }

  Future<void> setUpdatePromptAtMs(int ms) async {
    updatePromptAtMs = ms;
    await _w(() => _sp.setInt(_kUpdatePromptAtMs, ms));
  }

  Future<void> setUpdatePromptVersion(String version) async {
    updatePromptVersion = version;
    await _w(() => _sp.setString(_kUpdatePromptVersion, version));
  }

  Future<void> setAnnouncementClosedAtMs(int ms) async {
    announcementClosedAtMs = ms;
    await _w(() => _sp.setInt(_kAnnouncementAtMs, ms));
  }

  Future<void> setRulesLastCheckMs(int ms) async {
    rulesLastCheckMs = ms;
    await _w(() => _sp.setInt(_kRulesLastCheckMs, ms));
  }

  /// 【v2.1.0】追番更新检测开关
  Future<void> setFollowAutoScan(bool v) async {
    followAutoScan = v;
    await _w(() => _sp.setBool(_kFollowAutoScan, v));
    notifyListeners();
  }

  /// 设置网络出口（代理）
  Future<void> setProxy({
    required bool followSystem,
    required bool manualEnabled,
    required String manualUrl,
  }) async {
    proxyFollowSystem = followSystem;
    proxyManualEnabled = manualEnabled;
    proxyManualUrl = manualUrl;
    await _w(() async {
      await _sp.setBool(_kProxyFollowSystem, followSystem);
      await _sp.setBool(_kProxyManualEnabled, manualEnabled);
      await _sp.setString(_kProxyManualUrl, manualUrl);
    });
    _apply();
    notifyListeners();
  }

  Future<void> setApiBases(List<String> bases, {String? custom}) async {
    apiBases = bases;
    if (custom != null) customBase = custom;
    await _w(() async {
      await _sp.setStringList(_kApiBases, apiBases);
      await _sp.setString(_kCustomBase, customBase);
    });
    _apply();
    notifyListeners();
  }

  Future<void> setImageProxy(int mode, String prefix) async {
    imageProxyMode = mode;
    imageProxyPrefix = prefix;
    await _w(() async {
      await _sp.setInt(_kImageProxyMode, mode);
      await _sp.setString(_kImageProxyPrefix, prefix);
    });
    _apply();
    notifyListeners();
  }

  Future<void> setAdFilterEnabled(bool on) async {
    adFilterEnabled = on;
    notifyListeners();
    await _w(() => _sp.setBool(_kAdFilter, on));
  }

  Future<void> setThemeChoice(String choice) async {
    themeChoice = choice;
    notifyListeners();
    await _w(() => _sp.setString(_kThemeChoice, choice));
  }

  Future<void> setThemeMode(int mode) async {
    themeMode = mode;
    await _w(() => _sp.setInt(_kThemeMode, mode));
    notifyListeners();
  }

  Future<void> setAutoNext(bool v) async {
    autoNext = v;
    await _w(() => _sp.setBool(_kAutoNext, v));
  }

  Future<void> setPlayerBrightness(double? value) async {
    final level = value?.clamp(1.0, 100.0);
    if (playerBrightness == level) return;
    playerBrightness = level;
    await _w(() => level == null
        ? _sp.remove(_kPlayerBrightness)
        : _sp.setDouble(_kPlayerBrightness, level));
    notifyListeners();
  }

  Future<void> setPlayerVolume(double? value) async {
    final gain = value?.clamp(0.0, 1.0);
    if (playerVolume == gain) return;
    playerVolume = gain;
    await _w(() => gain == null
        ? _sp.remove(_kPlayerVolume)
        : _sp.setDouble(_kPlayerVolume, gain));
    notifyListeners();
  }

  Future<void> setPlaybackSpeed(double v) async {
    playbackSpeed = v;
    await _w(() => _sp.setDouble(_kPlaybackSpeed, v));
    notifyListeners();
  }

  Future<void> setSuperResolutionMode(int v) async {
    superResolutionMode = v;
    await _w(() => _sp.setInt(
      Platform.isWindows ? _kWindowsSuperResolution : _kSuperResolution, v,
    ));
    notifyListeners();
  }

  Future<void> setSuperResolutionAutoDowngrade(bool v) async {
    superResolutionAutoDowngrade = v;
    await _w(() => _sp.setBool(_kSuperResolutionAutoDowngrade, v));
    notifyListeners();
  }

  /// 【v2.2.0】写入/清空开屏公告的本地内容
  /// 【v2.2.0】记录已读的开屏公告 id
  Future<void> setSplashSeenId(String id) async {
    splashSeenId = id;
    await _w(() => _sp.setString(_kSplashSeenId, id));
    notifyListeners();
  }

  Future<void> setSplashOverrideJson(String json) async {
    splashOverrideJson = json;
    await _w(() => _sp.setString(_kSplashOverride, json));
    notifyListeners();
  }

  /// 【v1.9.2】桌面端快捷键提示是否已经展示过（只提示一次，不反复打扰）
  bool shortcutTipShown = false;

  /// 【v1.9.3】播放源「线路大类」开关（按解析方式 × 地区）
  Map<String, dynamic> sourceGroupsJson = const {};

  /// 【v1.9.3】用户对单条源的开关覆盖（源名 → 是否启用）
  Map<String, bool> sourceOverrides = const {};

  Future<void> setShortcutTipShown(bool v) async {
    if (shortcutTipShown == v) return;
    shortcutTipShown = v;
    await _w(() => _sp.setBool(_kShortcutTipShown, v));
  }

  /// 保存线路大类偏好
  Future<void> setSourceGroups(Map<String, dynamic> json) async {
    sourceGroupsJson = json;
    await _w(() => _sp.setString(_kSourceGroups, jsonEncode(json)));
  }

  /// 保存单条源的开关覆盖
  Future<void> setSourceOverrides(Map<String, bool> map) async {
    sourceOverrides = map;
    await _w(() => _sp.setString(_kSourceOverrides, jsonEncode(map)));
  }

  /// 记住优选 IP（下次启动直接复用，首屏不必重探）
  Future<void> setIpPinCache(String v) async {
    if (v == ipPinCache) return;
    ipPinCache = v;
    try {
      if (_spReady) await _sp.setString(_kIpPinCache, v);
    } catch (_) {}
  }

  Future<void> setDanmakuEnabled(bool v) async {
    danmakuEnabled = v;
    await _w(() => _sp.setBool(_kDanmakuEnabled, v));
    notifyListeners();
  }

  Future<void> setDanmakuCredentials(String appId, String appSecret) async {
    danmakuAppId = appId.trim();
    danmakuAppSecret = appSecret.trim();
    await _w(() async {
      await _sp.setString(_kDanmakuAppId, danmakuAppId);
      await _sp.setString(_kDanmakuAppSecret, danmakuAppSecret);
    });
    notifyListeners();
  }

  /// 设置弹幕不透明度（0.1~1.0）
  Future<void> setDanmakuOpacity(double v) async {
    danmakuOpacity = v.clamp(0.1, 1.0);
    notifyListeners();
    await _w(() => _sp.setDouble(_kDanmakuOpacity, danmakuOpacity));
  }

  /// 设置自建 danmu_api 聚合实例地址
  Future<void> setDanmakuApiBaseUrl(String v) async {
    danmakuApiBaseUrl = v.trim();
    notifyListeners();
    await _w(() => _sp.setString(_kDanmakuApiBaseUrl, danmakuApiBaseUrl));
  }

  /// 设置弹幕字号（10~40）
  Future<void> setDanmakuFontSize(double v) async {
    danmakuFontSize = v.clamp(10.0, 40.0);
    notifyListeners();
    await _w(() => _sp.setDouble(_kDanmakuFontSize, danmakuFontSize));
  }

  Future<void> setDanmakuPlaybackOptions({
    required bool followSpeed,
    required bool showTop,
    required bool showBottom,
  }) async {
    danmakuFollowSpeed = followSpeed;
    danmakuShowTop = showTop;
    danmakuShowBottom = showBottom;
    notifyListeners();
    await _w(() async {
      await Future.wait([
        _sp.setBool(_kDanmakuFollowSpeed, followSpeed),
        _sp.setBool(_kDanmakuShowTop, showTop),
        _sp.setBool(_kDanmakuShowBottom, showBottom),
      ]);
    });
  }

  Future<bool> setDanmakuBlockedWords(List<String> words) async {
    if (!_spReady) return false;
    final next = List<String>.unmodifiable(words);
    try {
      if (!await _sp.setStringList(_kDanmakuBlockedWords, next)) return false;
      danmakuBlockedWords = next;
      notifyListeners();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> addSearchHistory(String kw) async {
    if (kw.trim().isEmpty) return;
    searchHistory.remove(kw);
    searchHistory.insert(0, kw);
    if (searchHistory.length > 20) searchHistory = searchHistory.sublist(0, 20);
    await _w(() => _sp.setStringList(_kSearchHistory, searchHistory));
    notifyListeners();
  }

  Future<void> clearSearchHistory() async {
    searchHistory = [];
    await _w(() => _sp.setStringList(_kSearchHistory, []));
    notifyListeners();
  }
}

/// JSON 文件型存储的基类
abstract class _JsonFileStore extends ChangeNotifier {
  late File _file;
  Timer? _saveTimer;
  bool _loaded = false;
  bool _suppressNotify = false;
  Future<void> _pendingWrite = Future.value();

  String get fileName;

  Future<void> init(Directory dir) async {
    _file = File('${dir.path}${Platform.pathSeparator}$fileName');
    try {
      if (await _file.exists()) {
        final text = await _file.readAsString();
        if (text.trim().isNotEmpty) load(jsonDecode(text));
      }
    } catch (_) {/* 文件损坏则从空开始 */}
    _loaded = true;
  }

  void load(dynamic json);

  dynamic dump();

  /// 批量应用远端数据时用：期间不逐条 notify，结束后统一落盘 + 通知一次
  void batch(void Function() fn) {
    _suppressNotify = true;
    try {
      fn();
    } finally {
      _suppressNotify = false;
    }
    scheduleSave();
    notifyListeners();
  }

  @override
  void notifyListeners() {
    if (_suppressNotify) return;
    super.notifyListeners();
  }

  void scheduleSave() {
    if (!_loaded) return;
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 400), () => unawaited(flush()));
  }

  Future<void> flush() {
    _saveTimer?.cancel();
    _saveTimer = null;
    if (!_loaded) return Future.value();
    _pendingWrite = _pendingWrite.then((_) async {
      try {
        final temporary = File('${_file.path}.tmp');
        await temporary.writeAsString(jsonEncode(dump()), flush: true);
        await temporary.rename(_file.path);
      } catch (_) {}
    });
    return _pendingWrite;
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    super.dispose();
  }
}

class FavoritesStore extends _JsonFileStore {
  @override
  String get fileName => 'favorites.json';
  // Bangumi 收藏只参与本机展示，不能被 K酱云同步当作本机新增记录上传。
  final Map<int, FavEntry> localMap = {};
  Map<int, FavEntry>? _linked;
  Map<int, FavEntry>? _merged;
  void Function(int, FavEntry?)? _onEdit;
  Map<int, FavEntry> get map => _linked == null
      ? localMap
      : (_merged ??= {...localMap, ..._linked!});

  void bindCollection(Map<int, FavEntry>? entries, void Function(int, FavEntry?)? onEdit) {
    _linked = entries;
    _onEdit = onEdit;
    _merged = null;
    notifyListeners();
  }

  @override
  void load(dynamic json) {
    if (json is Map) {
      for (final e in json.entries) {
        final id = int.tryParse(e.key.toString());
        if (id == null || e.value is! Map) continue;
        localMap[id] = FavEntry.fromJson((e.value as Map).cast<String, dynamic>());
      }
    }
  }

  @override
  dynamic dump() => localMap.map((k, v) => MapEntry('$k', v.toJson()));

  FavStatus statusOf(int subjectId) => map[subjectId]?.status ?? FavStatus.none;

  void setStatus(Subject s, FavStatus st) {
    if (st == FavStatus.none) {
      localMap.remove(s.id);
    } else {
      final merged = s is SubjectDetail ? Subject.fromSnapshot(s.toSnapshot()) : s;
      localMap[s.id] = FavEntry(subject: merged, status: st, updatedAt: DateTime.now().millisecondsSinceEpoch);
    }
    _onEdit?.call(s.id, localMap[s.id]);
    _merged = null;
    scheduleSave();
    notifyListeners();
  }

  /// 需要检测更新的番剧：只看「在看」和「想看」
  ///
  /// 「看过 / 搁置 / 抛弃」不扫——省请求，也避免给已完结的老番刷红点。
  /// 取消收藏后自动从这里消失，无需手动清理快照。
  List<Subject> trackedSubjects() {
    final list = <FavEntry>[
      for (final e in map.values)
        if (e.status == FavStatus.doing || e.status == FavStatus.wish) e,
    ]..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return [for (final e in list) e.subject];
  }

  List<FavEntry> byStatus(FavStatus st) {
    final list = map.values.where((e) => e.status == st).toList();
    list.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return list;
  }

  void clear() {
    localMap.clear();
    _merged = null;
    scheduleSave();
    notifyListeners();
  }

  /* ── 云同步：应用远端数据（不参与「谁更新」的判定，判定在 SyncMerge 里做）── */

  void applyRemote(int id, FavEntry entry) {
    localMap[id] = entry;
    _merged = null;
    scheduleSave();
    notifyListeners();
  }

  void removeRemote(int id) {
    if (localMap.remove(id) == null) return;
    _merged = null;
    scheduleSave();
    notifyListeners();
  }
}

class ProgressStore extends _JsonFileStore {
  @override
  String get fileName => 'progress.json';
  final Map<int, ProgressEntry> map = {};

  @override
  void load(dynamic json) {
    if (json is Map) {
      for (final e in json.entries) {
        final id = int.tryParse(e.key.toString());
        if (id == null || e.value is! Map) continue;
        map[id] = ProgressEntry.fromJson((e.value as Map).cast<String, dynamic>());
      }
    }
  }

  @override
  dynamic dump() => map.map((k, v) => MapEntry('$k', v.toJson()));

  ProgressEntry of(Subject s) => map[s.id] ?? ProgressEntry(subject: s is SubjectDetail ? Subject.fromSnapshot(s.toSnapshot()) : s);

  bool isWatched(int subjectId, double sort) => map[subjectId]?.watchedSorts.contains(sort) ?? false;

  void markWatched(Subject s, double sort, {int epId = 0}) {
    final e = of(s);
    e.watchedSorts.add(sort);
    if (epId != 0) {
      e.lastEpId = epId;
      e.lastEpSort = sort;
    }
    e.updatedAt = DateTime.now().millisecondsSinceEpoch;
    map[s.id] = e;
    scheduleSave();
    notifyListeners();
  }

  void unmarkWatched(Subject s, double sort) {
    final e = of(s);
    e.watchedSorts.remove(sort);
    map[s.id] = e;
    scheduleSave();
    notifyListeners();
  }

  void updatePosition(Subject s, double sort, int epId, int positionMs) {
    final e = of(s);
    e.lastEpSort = sort;
    e.lastEpId = epId;
    e.lastPositionMs = positionMs;
    e.updatedAt = DateTime.now().millisecondsSinceEpoch;
    map[s.id] = e;
    scheduleSave();
    // 位置更新太频繁，不 notify 全页面
  }

  void clear() {
    map.clear();
    scheduleSave();
    notifyListeners();
  }

  /* ── 云同步 ── */

  void applyRemote(int id, ProgressEntry entry) {
    map[id] = entry;
    scheduleSave();
    // 进度变化不触发整页刷新（与 updatePosition 一致），由同步器自己 notify
  }

  void removeRemote(int id) {
    if (map.remove(id) == null) return;
    scheduleSave();
  }
}

/// 【v2.2.0】观看历史的「按番剧汇总」视图。
///
/// 存储仍然是一集一条（续播需要每集的位置），但**展示**改成一部番一行：
///   · 同一 subject（= 同一季，Bangumi 每季是独立条目）聚成一组；
///   · 组内按集号排序，`latest` 是最近看的那一集（点进去就续播它）；
///   · 不同季天然分属不同 subject → **自动独立计数**，不会串。
class HistoryGroup {
  final Subject subject;
  final HistoryEntry latest;
  final List<HistoryEntry> episodes;
  final int lastWatchedAt;

  HistoryGroup({
    required this.subject,
    required this.latest,
    required this.episodes,
  }) : lastWatchedAt = episodes.fold<int>(
            0, (m, e) => e.watchedAt > m ? e.watchedAt : m);

  /// 共看过多少集（去重后的集号数量）
  int get episodeCount =>
      episodes.map((e) => e.epSort.toStringAsFixed(1)).toSet().length;

  /// 最近一集的进度百分比（0~100，未知为 0）
  int get progressPct {
    if (latest.durationMs <= 0) return 0;
    final p = latest.positionMs / latest.durationMs * 100;
    return p.clamp(0, 100).round();
  }

  /// 最远看到第几集（用于「看到第 N 集」摘要）
  double get furthestSort =>
      episodes.map((e) => e.epSort).fold<double>(0, (m, s) => s > m ? s : m);
}

typedef AdRemovalEvent = ({
  DateTime at,
  String label,
  bool offline,
  AdRemoval removal,
});

class AdRemovalStore extends _JsonFileStore {
  @override
  String get fileName => 'ad_removals.json';
  static const _maxEvents = 100;
  final _events = <AdRemovalEvent>[];

  List<AdRemovalEvent> get events => List.unmodifiable(_events);

  void record(String? label, AdRemoval? removal, {bool offline = false}) {
    if (label == null || removal == null) return;
    final at = DateTime.now();
    final recent = at.subtract(const Duration(minutes: 10));
    final signature = jsonEncode(removal.toJson());
    if (_events.any((event) => event.at.isAfter(recent) &&
        event.label == label && event.offline == offline &&
        jsonEncode(event.removal.toJson()) == signature)) {
      return;
    }
    _events.insert(0, (at: at, label: label, offline: offline, removal: removal));
    if (_events.length > _maxEvents) _events.removeLast();
    scheduleSave();
    notifyListeners();
  }

  @override
  void load(dynamic json) {
    _events.clear();
    if (json is! List) return;
    for (final item in json.take(_maxEvents).whereType<Map>()) {
      try {
        _events.add((
          at: DateTime.fromMillisecondsSinceEpoch(item['at'] as int),
          label: item['label'] as String,
          offline: item['offline'] == true,
          removal: AdRemoval.fromJson((item['removal'] as Map).cast<String, dynamic>()),
        ));
      } on TypeError {
        continue;
      } on RangeError {
        continue;
      }
    }
  }

  @override
  dynamic dump() => [
    for (final event in _events)
      {
        'at': event.at.millisecondsSinceEpoch,
        'label': event.label,
        'offline': event.offline,
        'removal': event.removal.toJson(),
      },
  ];

  void clear() {
    _events.clear();
    scheduleSave();
    notifyListeners();
  }
}

class HistoryStore extends _JsonFileStore {
  @override
  String get fileName => 'history.json';
  static const maxItems = 300;
  final List<HistoryEntry> items = [];

  @override
  void load(dynamic json) {
    if (json is List) {
      items.addAll(json.whereType<Map>().map((e) => HistoryEntry.fromJson(e.cast<String, dynamic>())));
    }
  }

  @override
  dynamic dump() => items.map((e) => e.toJson()).toList();

  HistoryEntry? get latestEntry {
    if (items.isEmpty) return null;
    HistoryEntry latest = items.first;
    for (var i = 1; i < items.length; i++) {
      final e = items[i];
      if (e.watchedAt > latest.watchedAt) latest = e;
    }
    return latest;
  }

  HistoryEntry? entryOf(int subjectId, double epSort) {
    final idx = items.indexWhere((e) => e.subject.id == subjectId && e.epSort == epSort);
    return idx >= 0 ? items[idx] : null;
  }

  static Subject _mergeSubject(Subject next, Subject prev) {
    final mergedName = next.name.isNotEmpty ? next.name : prev.name;
    final mergedNameCn = next.nameCn.isNotEmpty ? next.nameCn : prev.nameCn;
    final mergedImages = next.images.cover.isNotEmpty ? next.images : prev.images;
    if (mergedName == next.name &&
        mergedNameCn == next.nameCn &&
        identical(mergedImages, next.images)) {
      return next;
    }
    return Subject(
      id: next.id,
      name: mergedName,
      nameCn: mergedNameCn,
      images: mergedImages,
      airDate: next.airDate.isNotEmpty ? next.airDate : prev.airDate,
      airWeekday: next.airWeekday != 0 ? next.airWeekday : prev.airWeekday,
      score: next.score != 0 ? next.score : prev.score,
      rank: next.rank != 0 ? next.rank : prev.rank,
      total: next.total != 0 ? next.total : prev.total,
      eps: next.eps != 0 ? next.eps : prev.eps,
      totalEpisodes: next.totalEpisodes != 0 ? next.totalEpisodes : prev.totalEpisodes,
      tags: next.tags.isNotEmpty ? next.tags : prev.tags,
    );
  }

  void push(HistoryEntry entry) {
    // 同番同集去重，移到最前；保留已有的时长/封面/剧集元信息，避免重开瞬间被 0 覆盖。
    final idx = items.indexWhere((e) => e.subject.id == entry.subject.id && e.epSort == entry.epSort);
    final existing = idx >= 0 ? items.removeAt(idx) : null;
    final merged = existing == null
        ? entry
        : HistoryEntry(
            subject: _mergeSubject(entry.subject, existing.subject),
            epId: entry.epId > 0 ? entry.epId : existing.epId,
            epSort: entry.epSort,
            epName: entry.epName.isNotEmpty ? entry.epName : existing.epName,
            playUrl: entry.playUrl.isNotEmpty ? entry.playUrl : existing.playUrl,
            sourceName: entry.sourceName.isNotEmpty ? entry.sourceName : existing.sourceName,
            pageUrl: entry.pageUrl.isNotEmpty ? entry.pageUrl : existing.pageUrl,
            positionMs: entry.positionMs,
            durationMs: entry.durationMs > 0 ? entry.durationMs : existing.durationMs,
            watchedAt: entry.watchedAt >= existing.watchedAt
                ? entry.watchedAt
                : DateTime.now().millisecondsSinceEpoch,
          );
    items.insert(0, merged);
    if (items.length > maxItems) items.removeRange(maxItems, items.length);
    scheduleSave();
    notifyListeners();
  }

  /// 【v2.2.0】按番剧汇总（一部番一行，不同季因 subject.id 不同而各自独立）。
  ///
  /// 排序按「组内最近观看时间」倒序，与用户的记忆顺序一致。
  List<HistoryGroup> groups({int limit = 200}) {
    final bySubject = <int, List<HistoryEntry>>{};
    for (final e in items) {
      bySubject.putIfAbsent(e.subject.id, () => []).add(e);
    }
    final out = <HistoryGroup>[];
    for (final entry in bySubject.entries) {
      final eps = entry.value
        ..sort((a, b) => a.epSort.compareTo(b.epSort));
      // latest = 最近一次观看的那一集（不是集号最大的那集）
      HistoryEntry latest = eps.first;
      for (final e in eps) {
        if (e.watchedAt > latest.watchedAt) latest = e;
      }
      out.add(HistoryGroup(
        subject: latest.subject,
        latest: latest,
        episodes: List<HistoryEntry>.unmodifiable(eps),
      ));
    }
    out.sort((a, b) => b.lastWatchedAt.compareTo(a.lastWatchedAt));
    if (out.length > limit) return out.sublist(0, limit);
    return out;
  }

  /// 删除某部番的全部历史（汇总视图里的「删除记录」）
  void removeSubject(int subjectId) {
    final before = items.length;
    items.removeWhere((e) => e.subject.id == subjectId);
    if (items.length == before) return;
    scheduleSave();
    notifyListeners();
  }

  void touchPosition(
    int subjectId,
    double epSort,
    int positionMs,
    int durationMs, {
    bool touchTime = true,
  }) {
    final idx = items.indexWhere((e) => e.subject.id == subjectId && e.epSort == epSort);
    if (idx < 0) return;
    final entry = items[idx];
    final duration = durationMs > 0 ? durationMs : entry.durationMs;
    final clampedPos = positionMs < 0
        ? 0
        : (duration > 0 && positionMs > duration ? duration : positionMs);
    final changed = entry.positionMs != clampedPos || entry.durationMs != duration;
    if (!changed) return;
    entry.positionMs = clampedPos;
    entry.durationMs = duration;
    if (touchTime) {
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now > entry.watchedAt) entry.watchedAt = now;
      if (idx != 0) {
        items.removeAt(idx);
        items.insert(0, entry);
      }
    }
    scheduleSave();
    notifyListeners();
  }

  void clear() {
    items.clear();
    scheduleSave();
    notifyListeners();
  }

  /* ── 云同步 ── */

  /// 应用远端的一集历史（同番同集覆盖，按 watchedAt 决定位置）
  void applyRemote(HistoryEntry entry) {
    final idx = items.indexWhere(
      (e) => e.subject.id == entry.subject.id && e.epSort == entry.epSort,
    );
    if (idx >= 0) {
      final existing = items[idx];
      if (entry.watchedAt < existing.watchedAt) return;
      items[idx] = HistoryEntry(
        subject: _mergeSubject(entry.subject, existing.subject),
        epId: entry.epId > 0 ? entry.epId : existing.epId,
        epSort: entry.epSort,
        epName: entry.epName.isNotEmpty ? entry.epName : existing.epName,
        playUrl: entry.playUrl.isNotEmpty ? entry.playUrl : existing.playUrl,
        sourceName: entry.sourceName.isNotEmpty ? entry.sourceName : existing.sourceName,
        pageUrl: entry.pageUrl.isNotEmpty ? entry.pageUrl : existing.pageUrl,
        positionMs: entry.positionMs,
        durationMs: entry.durationMs > 0 ? entry.durationMs : existing.durationMs,
        watchedAt: entry.watchedAt,
      );
    } else {
      items.add(entry);
    }
    items.sort((a, b) => b.watchedAt.compareTo(a.watchedAt));
    if (items.length > maxItems) items.removeRange(maxItems, items.length);
    scheduleSave();
    notifyListeners();
  }

  void removeRemote(int subjectId, double epSort) {
    final before = items.length;
    items.removeWhere((e) => e.subject.id == subjectId && e.epSort == epSort);
    if (items.length == before) return;
    scheduleSave();
    notifyListeners();
  }
}

/// 追番更新快照表
///
/// 只存「每部番上次扫到的最新集数」，不存剧集列表（列表每次进详情页都会实时拉）。
/// 由 `FollowUpdateService` 读写，UI 只读。
class FollowUpdatesStore extends _JsonFileStore {
  @override
  String get fileName => 'follow_updates.json';

  static const _kMaxTracked = 500;

  final Map<int, FollowUpdateEntry> map = {};

  @override
  void load(dynamic json) {
    if (json is Map) {
      for (final e in json.entries) {
        final id = int.tryParse(e.key.toString());
        if (id == null || e.value is! Map) continue;
        map[id] = FollowUpdateEntry.fromJson((e.value as Map).cast<String, dynamic>());
      }
    }
  }

  @override
  dynamic dump() => map.map((k, v) => MapEntry('$k', v.toJson()));

  FollowUpdateEntry? of(int subjectId) => map[subjectId];

  bool hasUpdate(int subjectId) => (map[subjectId]?.newSince ?? 0) > 0;

  /// 待看更新的番数（红点数）
  int get pendingCount => map.values.where((e) => e.hasUpdate).length;

  /// 写入/更新快照。
  ///
  /// 直接存 [e]：`newSince`（新集发现时间）由 `FollowUpdateService.scan`
  /// 统一判定后写进 entry，这里不再重算——两处各算一遍必然不一致。
  void put(FollowUpdateEntry e) {
    map[e.subjectId] = e;
    _trim();
    scheduleSave();
    notifyListeners();
  }

  /// 用户已看过最新集 → 清掉红点
  void markSeen(int subjectId) {
    final e = map[subjectId];
    if (e == null || e.newSince == 0) return;
    map[subjectId] = FollowUpdateEntry(
      subjectId: e.subjectId,
      latestSort: e.latestSort,
      scannedAt: e.scannedAt,
      newSince: 0,
      sourceName: e.sourceName,
    );
    scheduleSave();
    notifyListeners();
  }

  void remove(int subjectId) {
    if (map.remove(subjectId) == null) return;
    scheduleSave();
    notifyListeners();
  }

  void clear() {
    map.clear();
    scheduleSave();
    notifyListeners();
  }

  /// 防止收藏过多导致文件无限膨胀：丢掉最久没扫的
  void _trim() {
    if (map.length <= _kMaxTracked) return;
    final sorted = map.values.toList()..sort((a, b) => a.scannedAt.compareTo(b.scannedAt));
    for (final e in sorted.take(map.length - _kMaxTracked)) {
      map.remove(e.subjectId);
    }
  }
}

/// 聚合根：所有本地存储
class Store {
  static final settings = SettingsStore();
  static final favorites = FavoritesStore();
  static final progress = ProgressStore();
  static final history = HistoryStore();
  static final adRemovals = AdRemovalStore();
  static final followUpdates = FollowUpdatesStore();
  static final watchFootprint = WatchFootprintStore();

  /// 应用数据目录（账号头像缓存等也放这里）
  static Directory? dir;

  static Future<void> init({Directory? directory}) async {
    await settings.init();
    Directory? dir_ = directory;
    try {
      dir_ ??= await getApplicationDocumentsDirectory();
    } catch (_) {
      dir_ = null;
    }
    dir_ = dir_ ?? Directory.systemTemp;
    dir = dir_;
    await Future.wait([
      favorites.init(dir_),
      progress.init(dir_),
      history.init(dir_),
      adRemovals.init(dir_),
      followUpdates.init(dir_),
      watchFootprint.init(dir_),
    ]);
  }

  /// 由 SyncEngine 注册：清除本机数据时屏蔽删除墓碑回推，避免误删云端其他设备数据。
  static Future<void> Function(Future<void> Function() action)? localClearGuard;

  static Future<void> clearAllUserData() async {
    Future<void> run() async {
      favorites.clear();
      progress.clear();
      history.clear();
      adRemovals.clear();
      followUpdates.clear();
      await Future.wait([
        favorites.flush(),
        progress.flush(),
        history.flush(),
        adRemovals.flush(),
        followUpdates.flush(),
        watchFootprint.clear(),
      ]);
    }

    final guard = localClearGuard;
    if (guard != null) {
      await guard(run);
    } else {
      await run();
    }
  }
}
