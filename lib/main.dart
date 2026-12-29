import 'dart:async';
import 'dart:ui' show PlatformDispatcher, AppExitResponse;
import 'dart:io' show Directory, File, FileMode, Platform;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show EagerGestureRecognizer, OneSequenceGestureRecognizer;
import 'package:flutter/services.dart'
    show HapticFeedback, LogicalKeyboardKey, MethodChannel, PlatformException,
        MissingPluginException, StandardMessageCodec, rootBundle;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:fvp/fvp.dart' as fvp;
import 'package:path_provider/path_provider.dart';
import 'package:webview_flutter/webview_flutter.dart' as wv;

import 'store/local_store.dart';
import 'pages/detail_page.dart';
import 'theme.dart';
import 'api/diag_log.dart';
import 'api/account/account_service.dart';
import 'api/account/sync_engine.dart';
import 'api/playback_probe.dart';
import 'api/ip_pin.dart';
import 'api/bangumi_api.dart';
import 'api/cover_cache.dart';
import 'api/child_process_manager.dart';
import 'api/follow_updates.dart';
import 'api/js_gate.dart';
import 'api/kazumi_rules.dart';
import 'api/media_cache.dart';
import 'api/player_backend.dart' show initPlayerBackend;
import 'api/play_resolver.dart' as resolver;
import 'api/remote/remote_config.dart';
import 'api/rule_update.dart';
import 'api/super_resolution.dart';
import 'api/system_proxy.dart';
import 'api/window_ctl.dart' as windowCtl;
import 'api/video_sources.dart';
import 'pages/home_page.dart';
import 'pages/popular_page.dart';
import 'pages/search_page.dart';
import 'pages/library_page.dart';
import 'pages/history_page.dart';
import 'pages/me_page.dart';
import 'pages/settings_page.dart';
import 'widgets/announcement.dart';
import 'api/account/bangumi_sync.dart';
import 'widgets/offline_download_host.dart';
import 'widgets/snowfall_overlay.dart';
import 'widgets/solar_icon.dart';
import 'widgets/ios_glass_icon_button.dart';
import 'widgets/update_prompt.dart';


/// 【诊断】同步落盘的**启动阶段追踪**（异步 IOSink 在原生崩溃时会丢数据，
/// 所以这里用同步写）。
///
/// 【v1.9.8 改名】原来叫 `kchan_crash.log`，但里面写的其实是
/// `step: diag` / `before runApp` / `first frame rendered` 这类**正常进度**，
/// 不是崩溃信息 —— 名字有误导性（回归脚本一度把它当成"应用崩溃了"）。
/// 现在改为 `kchan_startup.log`，语义与内容一致。
void _syncDiag(String msg) {
  try {
    File('${Directory.systemTemp.path}/kchan_startup.log')
        .writeAsStringSync('${DateTime.now().toIso8601String()} $msg\n',
            mode: FileMode.append);
  } catch (_) {}
}

/// 清理旧版本留下的诊断文件（改名后不再使用）
void _cleanupLegacyDiag() {
  try {
    final old = File('${Directory.systemTemp.path}/kchan_crash.log');
    if (old.existsSync()) old.deleteSync();
  } catch (_) {}
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isAndroid || Platform.isIOS) unawaited(BangumiApi.warmDiskCache());


  if (!kIsWeb && Platform.isWindows) {
    PaintingBinding.instance.imageCache
      ..maximumSize = 160
      ..maximumSizeBytes = 48 * 1024 * 1024;
  }
  _cleanupLegacyDiag();

  // ---------------------------------------------------------------------------
  // 【v1.9.1 · 启动耗时改造】把启动路径拆成「必须阻塞首帧」与「首帧后补做」。
  //
  // 旧顺序（全部 await，全程阻塞 runApp）：
  //   fvp.registerWith → 资产自检(读 2 个资产) → BuiltinRules.load(读+解析 65KB JSON)
  //   → Store.init → installProxyOverrides → initDiagFileLog → initPlayerBackend
  //   → runApp
  //
  // 问题在于这些事**都不需要**在第一帧之前完成：
  //   - initPlayerBackend：只有真的点播放才用得到；
  //   - 资产自检：纯诊断，输出只进日志；
  //   - Store.init / installProxyOverrides：首帧渲染不需要，但**规则搜索需要**，
  //     所以它们仍在 runApp 前，只是排到最省时的位置。
  //
  // 现在只有三件事阻塞首帧：错误兜底注册 → Store.init（读设置，4ms）→
  // 装代理 overrides（纯内存，1ms）。规则解析挪到首帧后（见下方 postFrame）。
  // ---------------------------------------------------------------------------

  FlutterError.onError = (FlutterErrorDetails details) {
    FlutterError.presentError(details);
    debugPrint('[K酱][FlutterError] ${details.exceptionAsString()}');
    _syncDiag('FlutterError: ${details.exception}');
  };
  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    debugPrint('[K酱][PlatformError] $error\n$stack');
    _syncDiag('未捕获异常: $error\n$stack');
    return true; // 已处理，不让它终止进程
  };

  // 诊断文件日志尽量早（后续所有日志都要落盘）
  try {
    _syncDiag('step: diag');
    initDiagFileLog(Directory.systemTemp.path);
    kLogSink = combineSinks(debugPrint, diagFileSink);
  } catch (e) {
    debugPrint('initDiagFileLog failed: $e');
  }

  // 本地存储：规则/设置/历史都依赖它。失败也放行（不闪退）。
  _syncDiag('step: store');
  try {
    final e2eData = Platform.environment['KCHAN_E2E_DATA_DIR'];
    await Store.init(directory: e2eData == null ? null : Directory(e2eData));
    _syncDiag('step: store done');
  } catch (e) {
    debugPrint('Store.init failed: $e');
  }

  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(['K酱'], await rootBundle.loadString('LICENSE'));
  });
  if (SuperResolution.supported) {
    LicenseRegistry.addLicense(() async* {
      final shader = await rootBundle.loadString(
        'assets/shaders/Anime4K_Clamp_Highlights.glsl',
      );
      final notice = shader.split('//!DESC').first;
      yield LicenseEntryWithLineBreaks(
        ['Anime4K'],
        notice.replaceAll(RegExp(r'^// ?', multiLine: true), '').trim(),
      );
    });
  }
  if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
    LicenseRegistry.addLicense(() async* {
      yield LicenseEntryWithLineBreaks(
        ['Solar Icon Set'],
        await rootBundle.loadString(Platform.isAndroid
            ? 'assets/android/solar/LICENSE.txt'
            : 'assets/ios/solar/LICENSE.txt'),
      );
    });
  }

  // ---------------------------------------------------------------------------
  // 网络出口：跟随系统代理 / 手动代理（**对齐 Kazumi**）。
  //
  // 【为什么要做】实测 api.bgm.tv、next.bgm.tv、agedm.io 在大陆直连不可达，
  // 而 Kazumi 之所以「用得好好的」，是因为它会跟随 Windows 系统代理，
  // 把代理规则装到所有 HTTP 客户端上。这里用同样的做法：
  //  HttpOverrides.global 让 package:http、规则搜索、解析链、图片加载
  //  全部统一走代理。回环地址（本机 CDP）永远直连。
  // ---------------------------------------------------------------------------
  _syncDiag('step: proxy');
  try {
    installProxyOverrides();
    _syncDiag('step: proxy done');
  } catch (e) {
    debugPrint('installProxyOverrides failed: $e');
  }
  if (!kIsWeb && (Platform.isAndroid || Platform.isIOS || Platform.isWindows)) {
    unawaited(Account.instance.init());
  }

  // ---------------------------------------------------------------------------
  // 【优选 IP 预热】
  //
  // 后台并发探测一组 Cloudflare 边缘 IP，挑最快的钉住（约 3 秒）。
  // 不 await：首页第一个请求通常在首帧后才发出，那时往往已完成。
  //
  // ⚠ 不要在这里加「探 86 个播放源」之类的重活 —— 实测会抢带宽，
  //   把数据源请求拖成不稳定。
  // ---------------------------------------------------------------------------
  // 【v2.1.12】两端都预热：手机端尤其需要（系统 DNS 给的是高丢包边缘）。
  if (!kIsWeb) {
    // 【v2.1.12】先用上次的优选结果（首屏立刻可用），再后台重探并在选出后落盘。
    // 真机实测：没有这步时，首屏封面会在优选完成前用坏边缘发请求 → 8 秒超时。
    IpPin.restore(Store.settings.ipPinCache);
    unawaited(IpPin.select().then((ip) {
      if (ip != null) unawaited(Store.settings.setIpPinCache(ip));
      return ip;
    }).catchError((Object e) {
      debugPrint('[IpPin] 预热失败: $e');
      return null;
    }));
  }

  final e2eSubject = int.tryParse(Platform.environment['KCHAN_E2E_SUBJECT'] ?? '');
  final e2ePage = Platform.environment['KCHAN_E2E_PAGE'] ?? '';

  // ─────────────────────────────────────────────────────────────────────────
  // 【首帧即可见】立即 runApp。规则加载放在首帧回调里做，并保证：
  //   - 设置页/详情页读 SourceRegistry 前规则已就绪（它们都在首帧之后）；
  //   - 规则未就绪时 `SourceRegistry.active` 返回空 → UI 显示「等待加载」，
  //     不会显示错误的空列表。
  // ─────────────────────────────────────────────────────────────────────────
  kLog('[启动] 首帧前初始化完成，立即 runApp'
      '（e2eSubject=$e2eSubject e2ePage=${e2ePage.isEmpty ? '-' : e2ePage}）');
  if (Platform.isAndroid || Platform.isIOS) unawaited(CoverStore.shared.warm());
  _syncDiag('before runApp');
  // 【退出清理】onExitRequested 是 Flutter 提供的「可拦截退出」钩子，
  // 返回后框架才真正退出 —— 正好用来回收子进程树。
  // 注意：若进程被强杀（任务管理器结束任务），这里不会执行；
  // 那种情况由下次启动的 sweepOrphans() 兜底。
  try {
    AppLifecycleListener(
      onExitRequested: () async {
        kLog('[退出] 开始回收子进程');
        try {
          await ChildProcessManager.instance.reapAll();
        } catch (_) {}
        flushDiagLog();
        return AppExitResponse.exit;
      },
    );
  } catch (e) {
    debugPrint('AppLifecycleListener 注册失败: $e');
  }

  runApp(KChanApp(e2eSubject: e2eSubject, e2ePage: e2ePage));
  _syncDiag('after runApp');



  // ─────────────────────────────────────────────────────────────────────────
  // 首帧后再做「不阻塞可见性」的重活，并让它们**串行排队**避免互相抢 CPU。
  // 顺序按「用到的时间早晚」排：规则（设置页/详情页立刻要用）→ 播放器后端
  // （点播放才用）→ fvp 注册（只在 media-kit 失败时兜底）。
  // ─────────────────────────────────────────────────────────────────────────
  unawaited(_warmUpAfterFirstFrame());

  // 【自检】KCHAN_SELFTEST=window：启动后自动做一次「进入全屏 → 退出全屏」，
  // 把结果写进诊断日志。用途是把「窗口 FFI 代码是否正确」与
  // 「按键有没有送到」分开验证 —— 自动化环境里按键注入很不可靠（见交接文档）。
  if (Platform.environment['KCHAN_SELFTEST'] == 'window') {
    unawaited(_windowSelfTest());
  }
}

/// 窗口控制自检（仅 `KCHAN_SELFTEST=window` 时执行）
Future<void> _windowSelfTest() async {
  await Future<void>.delayed(const Duration(seconds: 6));
  try {
    kLog('[自检] window: 当前全屏=${windowCtl.isFullscreen}');
    final a = windowCtl.enterFullscreen();
    kLog('[自检] window: enterFullscreen -> $a，现在=${windowCtl.isFullscreen}');
    await Future<void>.delayed(const Duration(seconds: 2));
    final b = windowCtl.exitFullscreen();
    kLog('[自检] window: exitFullscreen -> $b，现在=${windowCtl.isFullscreen}');
    final c = windowCtl.maximize();
    kLog('[自检] window: maximize -> $c');
    windowCtl.logGeometry(tag: '最大化后');
    await Future<void>.delayed(const Duration(seconds: 1));
    final d = windowCtl.restore();
    kLog('[自检] window: restore -> $d');
    kLog('[自检] window: 完成');
  } catch (e, st) {
    kLog('[自检] window 失败: $e\n$st');
  }
  flushDiagLog();
}

/// 首帧后的后台预热链
Future<void> _warmUpAfterFirstFrame() async {
  // 等第一帧真的画出来（而不是等一个固定延时）
  await WidgetsBinding.instance.endOfFrame;
  _syncDiag('first frame rendered');
  if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
    unawaited(MediaCache.instance.maintainDiskStorage());
  }

  // ⓪ 远程配置（主题 + 补丁）。
  //
  // 顺序很重要：**先读本地 last-good**（纯磁盘、毫秒级、离线也能生效），
  // 再在后台联网检查是否有更新。这样：
  //   · 冷启动不依赖网络，主题该生效就生效；
  //   · 网络失败 / 配置损坏都不会影响任何现有功能（内部全部兜底）。
  try {
    await RemoteConfig.instance.loadCached();
    unawaited(RemoteConfig.instance.check());
  } catch (e) {
    kLog('[启动] 远程配置初始化失败（忽略）: $e');
  }

  // ⓪ 播放监测日志（排查广告来源用；写应用外部私有目录，adb 可取）
  try {
    await PlaybackProbe.init();
    kLog('[启动] 播放监测日志: ${PlaybackProbe.path}');
  } catch (e) {
    kLog('[启动] 播放监测日志初始化失败（忽略）: $e');
  }

  // ① 规则库：65KB JSON 读取 + 解析。设置页/详情页/首页都要用。
  try {
    installRuleAssetLoader(rootBundle.loadString);
    final sw = Stopwatch()..start();
    // 先装入「上次在线更新下载的规则」（不联网；损坏自动忽略），
    // 再加载内置资产 —— 合并时在线版本更新者覆盖同名内置规则。
    try {
      final dir = await getApplicationDocumentsDirectory();
      RuleUpdater.instance.installOverrideFile(
          '${dir.path}${Platform.pathSeparator}rules_override.json');
      // 跨重启的时间戳持久化（见 RuleUpdater.lastCheckReader 的说明）
      RuleUpdater.instance.lastCheckReader = () => Store.settings.rulesLastCheckMs;
      RuleUpdater.instance.lastCheckWriter = Store.settings.setRulesLastCheckMs;
      await RuleUpdater.instance.loadInstalledOverride();
    } catch (e) {
      kLog('[启动] 规则覆盖文件装入失败（忽略）: $e');
    }
    await BuiltinRules.load();
    kLog('[启动] 规则库就绪：${BuiltinRules.all.length} 条（${sw.elapsedMilliseconds}ms）');
    SourceRegistry.invalidate(); // 规则换新后重建源列表
  } catch (e, st) {
    debugPrint('BuiltinRules.load failed: $e\n$st');
  }
  flushDiagLog(); // 关键节点：把启动日志真正落盘

  // ①.2 预热 Bangumi 磁盘缓存（v2.1.10）。
  //
  // 把上次成功抓到的「本季放送表 / 搜索页」读回内存 —— 首页首帧即可渲染，
  // 不用等 2 秒网络请求。网络刷新照常在后台跑（拿到新数据会覆盖并重新落盘）。
  //
  // 放在规则库之后、规则更新之前：它只是读一个几十 KB 的 JSON，
  // 但不能晚于首页构造，否则首页第一次 calendar() 已经错过窗口。
  try {
    final swc = Stopwatch()..start();
    await BangumiApi.warmDiskCache();
    kLog('[启动] Bangumi 磁盘缓存预热完成（${swc.elapsedMilliseconds}ms）');
  } catch (e) {
    // 缓存预热失败绝不能影响启动
    kLog('[启动] Bangumi 磁盘缓存预热失败（忽略）: $e');
  }

  // ①.5 启动自动检查规则更新（后台静默）。
  //
  // 对齐 Kazumi 的启动检查：拉远程目录 → 版本比对 → 下载校验 → 覆盖合并。
  // 全部失败只进日志，不影响内置规则与任何现有功能。
  // 应用成功后重建源列表 —— 新番出新一集时，最新规则保证解析链路是活的，
  // 用户进入详情页重新聚合即可拿到最新一集的可用资源。
  if (Store.settings.rulesAutoUpdate) {
    unawaited(RuleUpdater.instance.autoCheck(onApplied: (report) {
      kLog('[启动] 规则库已自动更新：${report.summary}，重建源列表');
      SourceRegistry.invalidate();
    }));
  }

  // ①.6 启动自动检测「追的番有没有出新一集」（后台静默）。
  //
  // 这是「动漫更新了，k酱 里也有最新一集看」的关键一环：
  // 规则更新保证**解析链路是活的**，这里保证**用户知道出了新一集**。
  // 扫描结果写进 Store.followUpdates，追番页据此显示「更新至第 N 集」红点；
  // 点进去走 DetailPage 的实时聚合，拿到的就是最新一集的可播资源。
  //
  // 同样全部失败只进日志：检测挂了，追番列表和历史进度照常可用。
  FollowUpdateService.instance.configure(
    reader: (id) => Store.followUpdates.of(id),
    writer: (entry) => Store.followUpdates.put(entry),
    subjects: () => Store.favorites.trackedSubjects(),
  );
  if (Store.settings.followAutoScan) {
    unawaited(FollowUpdateService.instance.scan());
    // 周期兜底：软件常开时也能在新一集上线后尽快发现（30 分钟一轮）
    FollowUpdateService.instance.startAutoScan();
  }

  // ② 反爬闸门钩子：纯赋值，无 IO
  resolver.jsGateHook = bypassJsGate;
  resolver.gateCookieFor = GateCookies.forUrl;

  // ③ 播放器后端：MediaKit.ensureInitialized 只是装 FFI 绑定（不加载 DLL），
  //    但仍放到这里，让首帧完全不受影响。
  try {
    initPlayerBackend();
  } catch (e, st) {
    kLog('[播放器] media-kit init 异常: $e');
    debugPrint('media-kit init failed: $e\n$st');
  }

  // ④ fvp（libmdk 兜底内核）注册。
  //
  // 【重要】必须包 try/catch：
  //   fvp 在 Android 上会通过 JNI 加载 libfvp.so / libmdk.so。若设备 ABI 不匹配、
  //   库被 ROM 拦截、或 JNI 初始化异常，这里会抛错；若不在 try/catch 内，
  //   会让整个预热链断掉。播放器不可用只是功能降级，不该影响应用。
  //
  // 【v1.7.0 实测教训】不要传 video.decoders / lowLatency 自定义项：
  //  - fvp 默认解码链（Win: MFT:d3d=11→D3D11→DXVA→CUDA→FFmpeg；Android:
  //    AMediaCodec→FFmpeg）本身就是「硬解优先、软解兜底」的 auto-safe；
  //  - 实测 lowLatency=1 会把 ffmpeg analyzeduration 压到 0.1s，
  //    对 AES-128 加密的 HLS 流 initialize() 直接挂死（永远不出首帧）。
  try {
    if (!Platform.isIOS) {
      fvp.registerWith(options: {
        'platforms': ['windows', 'android', 'linux', 'macos'],
      });
    }
  } catch (e, st) {
    debugPrint('fvp.registerWith failed: $e\n$st');
  }

  // ⑤ 清扫**上次运行遗留**的浏览器进程。
  //
  // 【为什么需要】CDP 解析会拉起 msedge；正常路径下退出时会收掉整棵树，
  // 但若上次是崩溃/强杀退出，孤儿进程就会一直挂着（用户反馈「关掉应用
  // 后视频浏览器进程依旧存在」）。这里按 `--user-data-dir` 的
  // `kchan-edge-` 标记精确匹配我们拉起的进程，不误伤用户自己的浏览器。
  //
  // 放最后：纯清理动作，不该抢规则加载的 CPU/IO。
  unawaited(ChildProcessManager.instance.sweepOrphans());

  kLog('[启动] 后台预热完成');
  flushDiagLog();
}

class KChanApp extends StatefulWidget {
  final int? e2eSubject;

  /// 【自检】自动化测试要直接打开的页面名（空 = 正常启动 RootShell）
  final String e2ePage;
  const KChanApp({super.key, this.e2eSubject, this.e2ePage = ''});

  @override
  State<KChanApp> createState() => _KChanAppState();
}

class _KChanAppState extends State<KChanApp> {
  late int _themeMode = Store.settings.themeMode;
  late String _themeChoice = Store.settings.themeChoice;
  late Object? _remoteTheme = K.remoteTheme;
  late ThemeData _lightTheme = K.light();
  late ThemeData _darkTheme = K.dark();

  @override
  void initState() {
    super.initState();
    Store.settings.addListener(_onThemeChanged);
    RemoteConfig.instance.addListener(_onThemeChanged);
  }

  @override
  void dispose() {
    Store.settings.removeListener(_onThemeChanged);
    RemoteConfig.instance.removeListener(_onThemeChanged);
    super.dispose();
  }

  /// 仅当主题模式、主题选择或远程皮肤变化时才重建 MaterialApp，
  /// 避免播放页调节亮度/音量/倍速/超分时触发全应用重建。
  void _onThemeChanged() {
    final nextMode = Store.settings.themeMode;
    final nextChoice = Store.settings.themeChoice;
    final nextRemote = K.remoteTheme;
    final paletteChanged =
        nextChoice != _themeChoice || !identical(nextRemote, _remoteTheme);
    if (nextMode == _themeMode && !paletteChanged) return;
    setState(() {
      _themeMode = nextMode;
      if (paletteChanged) {
        _themeChoice = nextChoice;
        _remoteTheme = nextRemote;
        _lightTheme = K.light();
        _darkTheme = K.dark();
      }
    });
  }

  /// 按 `KCHAN_E2E_PAGE` 的值构造对应页面；未知值返回 null（走正常流程）
  Widget? _e2ePage() {
    switch (widget.e2ePage) {
      case 'settings':
        return const SettingsPage();
      case 'search':
        return const SearchPage();
      case 'popular':
        return const PopularPage();
      case 'home':
      case 'calendar':
        return const HomePage();
      default:
        return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final mode = _themeMode;
    final target = _e2ePage();
    return MaterialApp(
      title: 'K酱',
      navigatorObservers: [if (useIosPresentation) iosGlassRoutes],
      debugShowCheckedModeBanner: false,
      theme: _lightTheme,
      darkTheme: _darkTheme,
      themeMode: mode == 1 ? ThemeMode.light : (mode == 2 ? ThemeMode.dark : ThemeMode.system),
      locale: const Locale('zh', 'CN'),
      builder: useMobilePresentation ? (context, child) {
        final host = OfflineDownloadHost(child: child!);
        if (!useIosPresentation) return host;
        final media = MediaQuery.of(context);
        return MediaQuery(
          data: media.copyWith(textScaler: _IosTextScaler(media.textScaler)),
          child: host,
        );
      } : null,
      supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: widget.e2eSubject != null
          ? DetailPage(subjectId: widget.e2eSubject!, autoPlay: true)
          : (target != null
              ? Scaffold(appBar: AppBar(title: const Text('K酱 · 自检')), body: target)
              : const RootShell()),
    );
  }
}

class _IosTextScaler extends TextScaler {
  const _IosTextScaler(this.system);

  final TextScaler system;

  @override
  double scale(double fontSize) => system.scale(fontSize) * 1.08;

  @override
  double get textScaleFactor => scale(14) / 14;

  @override
  bool operator ==(Object other) => other is _IosTextScaler && other.system == system;

  @override
  int get hashCode => system.hashCode;
}

class RootShell extends StatefulWidget {
  const RootShell({super.key});
  @override
  State<RootShell> createState() => _RootShellState();
}

class _RootShellState extends State<RootShell>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  int _index = 0;
  int _searchReturnIndex = 0;
  bool _useGlassTabs = false;
  bool _noticesBusy = false;
  bool _noticePending = true;
  bool _wasCurrent = false;
  bool _announced = false;
  bool _splashChecked = false;
  Timer? _noticeTimer;
  final _glassTabsCtl = _IosGlassTabsController();
  ({double left, double right, double topInView})? _glassPillMetrics;
  final _searchFocus = FocusNode(debugLabel: 'Windows search');
  late final AnimationController _tabAnimation = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 180),
    value: 1,
  );

  /// 移动端常驻离屏 WebView：给 JS 反爬闸门（如 aafun 的 _guard）
  /// 做「渲染取页 + cookie 收割」。Windows 不需要（走无头 Edge CDP）。
  wv.WebViewController? _gateCtrl;
  void Function()? _gateOnFinished;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    Account.instance.addListener(_bindSession);
    _bindSession();
    if (useIosPresentation) unawaited(_checkGlassAvailability());
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
      _gateCtrl = wv.WebViewController()
        ..setJavaScriptMode(wv.JavaScriptMode.unrestricted);
      if (Platform.isAndroid) {
        unawaited(_gateCtrl!.setUserAgent(
          'Mozilla/5.0 (Linux; Android 13; Pixel 6) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36',
        ));
      }
      unawaited(_gateCtrl!.setNavigationDelegate(wv.NavigationDelegate(
        onPageFinished: (_) => _gateOnFinished?.call(),
      )));
      AndroidGateWebView.instance.attach(
        loadUrl: (url) => _gateCtrl!.loadRequest(Uri.parse(url)),
        evalJs: (js) async {
          final r = await _gateCtrl!.runJavaScriptReturningResult(js);
          return r.toString();
        },
        onPageFinished: (cb) => _gateOnFinished = cb,
      );
    }
  }

  Future<void> _checkGlassAvailability() async {
    try {
      final supported = await _IosGlassTabs.channel.invokeMethod<bool>('isAvailable');
      if (mounted && supported == true) setState(() => _useGlassTabs = true);
    } on MissingPluginException {
      // Flutter navigation is available without the native platform view.
    } on PlatformException {
      // Keep Flutter navigation if the platform channel cannot answer.
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Retry on returning to the root route if a page covered a slow check.
    final current = ModalRoute.isCurrentOf(context) != false;
    final returned = !_wasCurrent && current;
    _wasCurrent = current;
    if (returned && _noticePending && !_noticesBusy) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _noticePending) unawaited(_runStartupNotices());
      });
    }
  }

  Future<void> _runStartupNotices() async {
    if (!mounted || _noticesBusy) return;
    _noticePending = true;
    if (!canPresentNotices(context)) return;
    _noticesBusy = true;
    _noticeTimer?.cancel();
    var success = false;
    try {
      if (!_announced) {
        _announced = await maybeShowAnnouncement(context, showSplash: !_splashChecked);
        if (!mounted || !canPresentNotices(context)) return;
        _splashChecked = true;
      }
      success = await maybePromptUpdate(context);

    } finally {
      _noticesBusy = false;
      if (mounted) {
        _noticePending = !success || !_announced;
        _noticeTimer = Timer(_noticePending
            ? const Duration(minutes: 2) : const Duration(minutes: 30), () {
          if (!mounted) return;
          if (success) _announced = false;
          unawaited(_runStartupNotices());
        });
      }
    }
  }

  // RootShell owns session updates even when the account tab is offstage.
  String? _boundSession;
  Timer? _dayTimer;
  DateTime? _lastResumeSync;

  void _bindSession() {
    final account = Account.instance;
    if (account.checkedOnce) {
      final owner = account.loggedIn ? account.user?.id : null;
      unawaited(BangumiSync.instance.bind(owner == null ? 'guest' : 'user:$owner'));
    }
    final current = account.loggedIn ? account.token : null;
    if (_boundSession == current) return;
    _boundSession = current;
    _lastResumeSync = null;
    _dayTimer?.cancel();
    if (current == null) {
      SyncEngine.instance.resetSession();
    } else {
      unawaited(SyncEngine.instance.attach());
      _scheduleActiveDay();
    }
  }

  void _scheduleActiveDay() {
    _dayTimer?.cancel();
    if (_boundSession == null) return;
    final local = DateTime.now().toUtc().add(const Duration(hours: 8));
    final next = DateTime.utc(local.year, local.month, local.day + 1, 0, 0, 2);
    _dayTimer = Timer(next.difference(local), () {
      if (!mounted || !Account.instance.loggedIn ||
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        return;
      }
      unawaited(Account.instance.refresh());
      _scheduleActiveDay();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !mounted) {
      _dayTimer?.cancel();
      return;
    }
    if (Account.instance.loggedIn) {
      _scheduleActiveDay();
      unawaited(Account.instance.refreshIfStale());
      final now = DateTime.now();
      if (_lastResumeSync == null ||
          now.difference(_lastResumeSync!).inSeconds >= 20) {
        _lastResumeSync = now;
        unawaited(SyncEngine.instance.syncNow());
      }
    }
    unawaited(BangumiSync.instance.refresh());
    unawaited(_runStartupNotices());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _dayTimer?.cancel();
    _noticeTimer?.cancel();
    Account.instance.removeListener(_bindSession);
    _tabAnimation.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  static const _destinations = [
    (Icons.star_outline_rounded, Icons.star_rounded, '推荐'),
    (Icons.calendar_month_outlined, Icons.calendar_month, '放送'),
    (Icons.search_outlined, Icons.search, '搜索'),
    (Icons.bookmark_border, Icons.bookmark, '追番'),
    (Icons.history_outlined, Icons.history, '历史'),
    (Icons.settings_outlined, Icons.settings, '设置'),
  ];

  static const _androidDestinations = [
    (Icons.star_outline_rounded, Icons.star_rounded, '推荐'),
    (Icons.calendar_month_outlined, Icons.calendar_month, '放送'),
    (Icons.search_outlined, Icons.search, '搜索'),
    (Icons.person_outline_rounded, Icons.person_rounded, '我的'),
  ];

  static const _solarTabs = ['star-angle', 'calendar', 'magnifer', 'user-circle'];

  void _selectMobileTab(int index, {bool fromNative = false}) {
    if (index < 0 || index >= _androidDestinations.length || index == _index) { return; }
    if (index == 2) _searchReturnIndex = _index;
    FocusManager.instance.primaryFocus?.unfocus();
    if (!fromNative) unawaited(HapticFeedback.selectionClick());
    if (MediaQuery.disableAnimationsOf(context)) {
      _tabAnimation.value = 1;
    } else {
      _tabAnimation.forward(from: .55);
    }
    setState(() => _index = index);
  }

  @override
  Widget build(BuildContext context) {
    if (useWindowsPresentation) return _windowsShell(context);
    final mobile = useMobilePresentation;
    final pages = mobile
        ? [
            const PopularPage(),
            const HomePage(),
            SearchPage(onExit: () => _selectMobileTab(_searchReturnIndex)),
            const MePage(),
          ]
        : const [
            PopularPage(),
            HomePage(),
            SearchPage(),
            LibraryPage(),
            HistoryPage(),
            SettingsPage(),
          ];
    final destinations = mobile ? _androidDestinations : _destinations;
    final index = _index < pages.length ? _index : 0;
    final isCurrentRoute = ModalRoute.isCurrentOf(context) ?? true;
    final keyboardHidden = MediaQuery.viewInsetsOf(context).bottom == 0;
    final reserveGlassTabs = _useGlassTabs && keyboardHidden;
    final showGlassTabs = reserveGlassTabs && isCurrentRoute;
    final safe = MediaQuery.viewPaddingOf(context);
    final tabBottom =
        (safe.bottom - _IosGlassTabs.effectPadding).clamp(0.0, safe.bottom).toDouble();
    final lowPowerSnow = K.isLowEndOf(context);
    return Scaffold(
      body: Stack(
        children: [
          Padding(
            padding: EdgeInsets.only(
              bottom: reserveGlassTabs ? _IosGlassTabs.height + tabBottom : 0,
            ),
            child: IndexedStack(
              index: index,
              children: mobile
                  ? [
                      for (var i = 0; i < pages.length; i++)
                        ExcludeFocus(
                          excluding: i != index,
                          child: TickerMode(
                            enabled: i == index && isCurrentRoute,
                            child: FadeTransition(opacity: _tabAnimation, child: pages[i]),
                          ),
                        ),
                    ]
                  : pages,
            ),
          ),
          // 0 尺寸但必须真实挂载：平台 view 只有进树才活着
          _mountedGate(),
          // 细小飘雪与底部导航栏自然积雪层（进入播放器/详情页/弹键盘/切后台自动停帧省电）
          Positioned.fill(
            child: ListenableBuilder(
              listenable: Store.settings,
              builder: (_, _) {
                final pill = _glassPillMetrics;
                final glassGroundBottom = reserveGlassTabs
                    ? (tabBottom + (_IosGlassTabs.height - (pill?.topInView ?? 27.0)))
                    : 0.0;
                final glassLeft = reserveGlassTabs ? (safe.left + (pill?.left ?? 22.0)) : 0.0;
                final glassRight = reserveGlassTabs ? (safe.right + (pill?.right ?? 22.0)) : 0.0;
                return SnowfallOverlay(
                  enabled: Store.settings.snowfallEnabled,
                  active: isCurrentRoute && keyboardHidden,
                  groundInsetBottom: glassGroundBottom,
                  horizontalInset: glassLeft,
                  rightInset: glassRight,
                  drawSnowdrift: !showGlassTabs,
                  onDriftChanged: showGlassTabs ? _glassTabsCtl.pushDrift : null,
                  lowPower: lowPowerSnow,
                );
              },
            ),
          ),
          if (showGlassTabs)
            Positioned(
              left: safe.left,
              right: safe.right,
              bottom: tabBottom,
              height: _IosGlassTabs.height,
              child: ListenableBuilder(
                listenable: Store.settings,
                builder: (_, _) => _IosGlassTabs(
                  index: index,
                  snowEnabled: Store.settings.snowfallEnabled,
                  controller: _glassTabsCtl,
                  onSelect: (index) => _selectMobileTab(index, fromNative: true),
                  onPillLayout: (metrics) {
                    final prev = _glassPillMetrics;
                    if (prev != null &&
                        (prev.left - metrics.left).abs() < 0.5 &&
                        (prev.right - metrics.right).abs() < 0.5 &&
                        (prev.topInView - metrics.topInView).abs() < 0.5) {
                      return;
                    }
                    if (mounted) setState(() => _glassPillMetrics = metrics);
                  },
                ),
              ),
            ),
        ],
      ),
      bottomNavigationBar: _useGlassTabs
          ? null
          : ListenableBuilder(
              listenable: Store.settings,
              builder: (_, _) => FrostedNavBarShell(
                enabled: Store.settings.snowfallEnabled,
                child: NavigationBar(
                  selectedIndex: index,
                  onDestinationSelected: mobile
                      ? _selectMobileTab
                      : (i) => setState(() => _index = i),
                  destinations: [
                    for (var i = 0; i < destinations.length; i++)
                      NavigationDestination(
                        icon: mobile
                            ? SolarIcon(_solarTabs[i], fallback: destinations[i].$1)
                            : Icon(destinations[i].$1, size: 21),
                        selectedIcon: mobile
                            ? SolarIcon('selected-${_solarTabs[i]}',
                                fallback: destinations[i].$2,
                                color: Theme.of(context).colorScheme.primary)
                            : Icon(destinations[i].$2, size: 21, color: K.accent),
                        label: destinations[i].$3,
                      ),
                  ],
                ),
              ),
            ),
    );
  }

  Widget _windowsShell(BuildContext context) {
    final front = ModalRoute.isCurrentOf(context) ?? true;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyK, control: true): () {
          setState(() => _index = 2);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _index == 2) _searchFocus.requestFocus();
          });
        },
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          body: Row(
            children: [
              NavigationRail(
                minWidth: 64,
                scrollable: true,
                labelType: NavigationRailLabelType.selected,
                selectedLabelTextStyle: Theme.of(context).textTheme.labelMedium?.copyWith(
                  fontSize: 13, fontWeight: FontWeight.w600,
                ),
                selectedIndex: _index,
                onDestinationSelected: (index) {
                  if (index < 0 || index >= _androidDestinations.length || index == _index) { return; }
                  FocusManager.instance.primaryFocus?.unfocus();
                  setState(() => _index = index);
                },
                destinations: [
                  for (final (icon, selectedIcon, label) in _androidDestinations)
                    NavigationRailDestination(
                      padding: EdgeInsets.zero,
                      icon: Icon(icon),
                      selectedIcon: Icon(selectedIcon),
                      label: Text(label),
                    ),
                ],
              ),
              const VerticalDivider(width: 1),
              Expanded(
                child: IndexedStack(
                  index: _index,
                  children: [
                    for (final (index, page) in <Widget>[
                      const PopularPage(),
                      const HomePage(),
                      SearchPage(focusNode: _searchFocus),
                      const MePage(),
                    ].indexed)
                      ExcludeFocus(
                        excluding: index != _index,
                        child: TickerMode(enabled: index == _index && front, child: page),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _mountedGate() {
    final controller = _gateCtrl;
    if (controller == null) return const SizedBox.shrink();
    return Positioned(
      left: 0,
      top: 0,
      child: SizedBox(
        width: 1,
        height: 1,
        child: Opacity(
          opacity: 0.001,
          child: wv.WebViewWidget(controller: controller),
        ),
      ),
    );
  }
}

class _IosGlassTabsController {
  void Function(Float32List heights)? _sink;
  Float32List? _pending;

  void attach(void Function(Float32List heights)? sink) {
    _sink = sink;
    final p = _pending;
    if (sink != null && p != null) {
      sink(p);
    }
  }

  void pushDrift(Float32List heights) {
    _pending = heights;
    _sink?.call(heights);
  }
}

class _IosGlassTabs extends StatefulWidget {
  static const viewType = 'me.koyome.kchan/ios_tabs';
  static const channel = MethodChannel(viewType);
  static const effectPadding = 16.0;
  static const height = 108.0;

  const _IosGlassTabs({
    required this.index,
    required this.snowEnabled,
    required this.controller,
    required this.onSelect,
    this.onPillLayout,
  });

  final int index;
  final bool snowEnabled;
  final _IosGlassTabsController controller;
  final ValueChanged<int> onSelect;
  final ValueChanged<({double left, double right, double topInView})>? onPillLayout;

  @override
  State<_IosGlassTabs> createState() => _IosGlassTabsState();
}

class _IosGlassTabsState extends State<_IosGlassTabs> {
  MethodChannel? _channel;

  Map<String, Object> get _appearance => {
    'index': widget.index,
    'dark': Theme.of(context).brightness == Brightness.dark,
    'snow': widget.snowEnabled,
  };

  Future<void> _update() async {
    final channel = _channel;
    if (channel == null) return;
    try {
      await channel.invokeMethod<void>('update', _appearance);
    } on MissingPluginException {
      // The platform view can be disposed while the keyboard is opening.
    } on PlatformException {
      // The next native view receives the current selection on creation.
    }
  }

  void _sendDrift(Float32List heights) {
    final channel = _channel;
    if (channel == null || !widget.snowEnabled) return;
    unawaited(channel.invokeMethod<void>('snowDrift', heights).catchError((Object _) {}));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    unawaited(_update());
  }

  @override
  void didUpdateWidget(covariant _IosGlassTabs oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.attach(null);
      widget.controller.attach(_sendDrift);
    }
    if (widget.index != oldWidget.index || widget.snowEnabled != oldWidget.snowEnabled) {
      unawaited(_update());
    }
  }

  @override
  void dispose() {
    widget.controller.attach(null);
    _channel?.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => UiKitView(
      viewType: _IosGlassTabs.viewType,
      creationParams: _appearance,
      creationParamsCodec: const StandardMessageCodec(),
      gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{
        Factory<EagerGestureRecognizer>(EagerGestureRecognizer.new),
      },
      onPlatformViewCreated: (id) {
        if (!mounted) return;
        _channel = MethodChannel('${_IosGlassTabs.viewType}/$id')..setMethodCallHandler((call) async {
          if (!mounted) return;
          if (call.method == 'select') {
            final index = call.arguments;
            if (index is int && index >= 0 && index < _RootShellState._androidDestinations.length) {
              widget.onSelect(index);
            }
          } else if (call.method == 'layout' && call.arguments is Map) {
            final m = call.arguments as Map;
            final left = (m['left'] as num?)?.toDouble();
            final top = (m['top'] as num?)?.toDouble();
            final width = (m['width'] as num?)?.toDouble();
            final viewW = (m['viewWidth'] as num?)?.toDouble();
            if (left != null && top != null && width != null && viewW != null && viewW > 0) {
              final right = (viewW - left - width).clamp(0.0, viewW);
              widget.onPillLayout?.call((left: left, right: right, topInView: top));
            }
          }
        });
        widget.controller.attach(_sendDrift);
        unawaited(_update());
      },
  );
}
