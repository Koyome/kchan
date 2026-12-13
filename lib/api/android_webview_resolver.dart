/// WebView 解析器实现（Android）
///
/// ## 与 Kazumi 完全同款的解析逻辑（2026-10-13 重写）
///
/// Kazumi 的 Android 解析核心 = 无头 WebView 加载**原始播放页** + 三段
/// `AT_DOCUMENT_START` 注入脚本，本文件把它们原样移植到 webview_flutter：
///
///  1. **blobParserScript**（非 legacy 源，DM84 / aafun 走这条）：
///     包装 `Response.prototype.text` 与 `XMLHttpRequest` 的 load 事件，
///     **按响应内容是否 `#EXTM3U` 判定** —— 不靠 URL 后缀（jx 的 m3u8
///     地址经常不带 .m3u8），这是 Kazumi 命中率高的关键。
///  2. **videoTagParserScript**：MutationObserver 盯 `<video>/<source>`
///     标签的 src（mp4 直链源走这条）。
///  3. **jsBridgeDebugScript**（legacy 源，api=1 的 AGE 走这条）：
///     MutationObserver 盯 `<iframe>` 的 src —— 真实地址藏在 iframe
///     地址的 query 参数里，Dart 侧用 [decodeVideoSource] 解包。
///
/// 另保留 K酱 原有的 URL 级探测（导航/onUrlChange/周期 probe）作为补充，
/// 双保险。
///
/// ## 为什么 WebView 必须挂进 Widget 树
///
/// webview_flutter 的 `WebViewController` 必须挂进树才持有真实平台 view。
/// 播放页放一个「可见但不拦操作」的小窗 WebView：解析期间用户能看到
/// 「确实在跑」，解析失败时它本身就是可点播的兜底播放器页。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';
// Android 专属 WebView 配置（混合内容模式 / 免手势起播）。
// 通用层 webview_flutter 不暴露这两个开关，只能下钻到平台实现。
import 'package:webview_flutter_android/webview_flutter_android.dart';

import 'play_resolver.dart';
import 'xfdm_web_playback.dart';
import 'diag_log.dart';
import 'giri_playback.dart';
import 'sefun_playback.dart';

/// 是否为媒体流地址
bool isMediaUrl(String u) {
  final page = Uri.tryParse(u);
  if (isGiriPlayerPage(u) || isXfdmPlayPage(u) || isSefunEpisode(u) ||
      (page != null && isMoonciPlaybackPage(u) &&
       const {'/player', '/player/'}.contains(page.path))) return false;
  final path = page?.path.toLowerCase() ?? '';
  if (path.endsWith('.m4s') || path.endsWith('/init.mp4')) return false;
  final l = u.toLowerCase();
  if (l.startsWith('blob:') || l.startsWith('data:')) return false;
  if (page != null && mediaTypeForPath(page) != null) return true;
  const bad = [
    '.svg', '.css', '.png', '.jpg', '.jpeg', '.gif', '.webp',
    '.woff', '.woff2', '.ttf', '.ico', '.otf', '.json', '.xml',
  ];
  for (final b in bad) {
    if (l.contains(b)) return false; // 命中静态资源后缀 → 不是媒体
  }
  if (l.endsWith('.js') || l.contains('.js?')) return false;
  if (l.endsWith('.html') || l.endsWith('/')) return false;
  return l.contains('.m3u8') || l.contains('.mp4') || l.contains('.flv') ||
      l.contains('mime=m3u8') || l.contains('format=m3u8');
}

/// 判断 URL 是否为播放器页面（用于「交给用户手动播」兜底）
bool isPlayerPage(String u) {
  final l = u.toLowerCase();
  return l.contains('/play/') ||
      l.contains('/m3u8/') ||
      l.contains('m3u8?') ||
      l.contains('/player') ||
      l.contains('jx.') ||
      l.contains('/vodplay/') ||
      l.contains('/v_play/');
}

/// 把相对路径补全
String absUrl(String u, String base) {
  if (u.isEmpty) return u;
  if (u.startsWith('//')) return 'https:$u';
  if (u.startsWith('http://') || u.startsWith('https://')) return u;
  try {
    return Uri.parse(base).resolve(u).toString();
  } catch (_) {
    return u;
  }
}

/// Android 端 WebView 解析器。
///
/// 控制器由播放页创建好再传进来 —— 见文件头说明。
class AndroidWebViewResolver implements WebViewResolver {
    /// 【v2.2.0 · xigua 提速】WebView 渲染时拦截已知的追踪/广告域名。
    ///
    /// 实测 xigua 一集的解析要 14 秒，其中约 7 秒在等：
    ///   · c.statcounter.com 的统计脚本（串行加载、阻塞渲染）
    ///   · a.adsqrt.com 的广告框架（加载后还要跑 JS）
    ///   · stats.xgcartoon.com 的上报请求
    /// 拦掉这些页面照样能解析出 m3u8 地址（它们只是埋点，不影响播放器），
    /// 但省下的时间直接体现在「开始观看」的等待上。
    static const _blockHosts = [
      'c.statcounter.com',
      'statcounter.com',
      'a.adsqrt.com',
      'adsqrt.com',
      'googlesyndication.com',
      'doubleclick.net',
      'google-analytics.com',
      'googletagmanager.com',
      'connect.facebook.net',
      'platform.twitter.com',
      'stats.xgcartoon.com',
      'hm.baidu.com',
      'cnzz.com',
      '51.la',
      'v1.adkwai.com',
    ];

    static bool _isBlockedHost(String url) {
      final h = Uri.tryParse(url)?.host.toLowerCase() ?? '';
      if (h.isEmpty) return false;
      return _blockHosts.any((p) => h == p || h.endsWith('.$p'));
    }

  final bool preferHls;
  final bool forwardRequestHeaders;
  static const _userAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  /// 由播放页注入的控制器工厂
  final WebViewControllerFactory controllerFactory;
  bool _closed = false;
  void Function()? _cancel;

  AndroidWebViewResolver({
    required this.controllerFactory,
    this.preferHls = true,
    this.forwardRequestHeaders = false,
  });

  @override
  bool get available => !_closed;

  void close() {
    _closed = true;
    _cancel?.call();
  }

  @override
  Future<ResolvedStream> resolve(
    String url, {
    String referer = '',
    bool legacy = false,
    Duration timeout = const Duration(seconds: 25),
  }) async {
    if (_closed) return const ResolvedStream(url: '');
    final completer = Completer<ResolvedStream>();
    var finished = false;
    final timers = <Timer>[];
    _cancel = () {
      if (!completer.isCompleted) completer.complete(const ResolvedStream(url: ''));
    };
    final found = <String>[];
    final hlsUrls = <String>{};
    final log = <String>[];
    final xfdm = isXfdmPlayPage(url);
    var requestUserAgent = _userAgent;
    int? documentScriptView;
    const documentScript = MethodChannel('me.koyome.kchan/webview_document_start');

    late final WebViewController ctrl;

    void note(String s) {
      log.add(s);
      debugPrint('[WebView解析] $s');
    }

    String? mediaType(String url) =>
        hlsUrls.contains(url) ? hlsMediaType : mediaTypeForUrl(url);

    ResolvedStream? pickBest() {
      if (found.isEmpty) return null;
      final headers = forwardRequestHeaders
          ? {'Referer': url, 'User-Agent': requestUserAgent}
          : const <String, String>{};
      if (preferHls) {
        for (final u in found) {
          if (mediaType(u) == hlsMediaType) {
            return ResolvedStream(
              url: u,
              type: 'application/x-mpegURL',
              headers: headers,
              via: 'WebView 截获 HLS',
            );
          }
        }
      }
      final u = preferHls ? found.first : found.firstWhere(
        (u) => mediaType(u) != hlsMediaType,
        orElse: () => found.first,
      );
      return ResolvedStream(
        url: u,
        headers: headers,
        type: mediaType(u) ?? 'video/mp4',
        via: 'WebView 截获',
      );
    }

    void finish(String why) {
      if (finished || completer.isCompleted) return;
      note(why);
      final best = pickBest();
      if (best != null) {
        completer.complete(best);
      } else {
        completer.completeError(ResolveException(
          'WebView 没能截获播放地址',
          detail: log.join(' / '),
        ));
      }
    }

    /// JS 通道上报的统一入口。
    ///
    /// [fromContentSniff] 为真表示这是「`#EXTM3U` 内容嗅探」命中的地址
    /// （Kazumi blobParser 路径）：此时 URL 可能不带任何媒体后缀，
    /// 必须无条件采信 —— 这正是 Kazumi 对 jx 源高命中的关键。
    /// 非媒体但「像播放器页」的地址（实测 mgnacg 的
    /// `play.mknacg.top:8585/cloudplay/?url=<token>`）。
    /// 顶层页面里它挂在跨域 iframe 上，JS 钩子看不到里面的请求；
    /// 把它当**顶层文档**再加载一次，钩子就能看到它的请求了。
    final playerHints = <String>[];
    bool looksLikePlayerPage(String u) {
      final l = u.toLowerCase();
      if (isMediaUrl(l)) return false;
      return l.contains('/cloudplay') ||
          l.contains('/player') ||
          l.contains('/play/') ||
          l.contains('?url=') ||
          RegExp(r'^https?://(play|player|vip)\.').hasMatch(l);
    }

    /// 读 `player_aaaa` / iframe 等页面变量（MacCMS 系必需）
    Future<void> collectVars() async {
      if (completer.isCompleted) return;
      try {
        final raw = await ctrl.runJavaScriptReturningResult(playerVarsScript);
        for (final full in parsePlayerVars(raw.toString(), url)) {
          if (full.isEmpty) continue;
          if (isMediaUrl(full)) {
            if (looksLikeAdUrl(full)) continue;
            if (!found.contains(full)) {
              found.insert(0, full);
              note('页面变量命中 $full');
            }
            finish('页面变量命中');
            return;
          }
          if (looksLikePlayerPage(full) && !playerHints.contains(full)) {
            playerHints.add(full);
            note('发现播放器页(变量) $full');
          }
        }
      } catch (_) {}
    }

    void onJsReport(String raw, {required String base, bool fromContentSniff = false}) {
      if (finished || completer.isCompleted) return;
      for (final piece in raw.split('\n')) {
        var full = absUrl(piece.trim(), base);
        final uri = Uri.tryParse(full);
        if (uri == null || !['http', 'https'].contains(uri.scheme) ||
            uri.host.isEmpty ||
            looksLikeAdUrl(full, type: fromContentSniff ? hlsMediaType : null)) {
          continue;
        }
        if (fromContentSniff) {
          hlsUrls.add(full);
          // 内容嗅探命中：URL 形态任意，强制按 HLS 处理
          if (!found.contains(full)) {
            found.insert(0, full); // 内容级命中排最前
            note('内容嗅探命中 $full');
          }
          finish('拿到地址（#EXTM3U 内容判定），结束');
          return;
        }
        // legacy 模式：上报的是 iframe src，先解包 query 参数
        String decoded;
        try {
          decoded = decodeVideoSource(full);
        } on FormatException {
          continue;
        }
        if (decoded != full) {
          full = decoded;
          note('legacy 解包 $full');
        }
        if (isMediaUrl(full) && !looksLikeAdUrl(full) && !found.contains(full)) {
          found.add(full);
          note('JS通道命中 $full');
          finish('拿到地址，结束');
          return;
        }
        // 【诊断】把页面发出的 XHR/fetch 也记进日志，方便找出真正的取流接口
        // （只在解析期间生效，量很小；上线后保留也无害）
        note('网络请求 $full');
        // 播放器页：记下来，主候选失败后当顶层文档再试一次
        if (looksLikePlayerPage(full) && !playerHints.contains(full)) {
          playerHints.add(full);
          note('发现播放器页 $full');
        }
      }
    }

    try {
      ctrl = controllerFactory();
    } catch (e) {
      throw ResolveException('WebView 控制器不可用', detail: e.toString());
    }

    try {
      await ctrl.setJavaScriptMode(JavaScriptMode.unrestricted);
      // 【桌面 UA · 关键】
      //
      // 原来这里用移动 UA（`Android 13; Pixel 6 ... Mobile Safari`），
      // 手机端反馈「解析很慢、解析不出来」。原因是番剧站按 UA 分页面：
      // 移动 UA 拿到的是另一套**移动播放器**，它往往
      //   · 换用不同的播放内核，不在 document/window 层暴露 m3u8
      //   · 或把 iframe 换成需要点击交互才起来的播放器
      // 于是挂钩的 JS 嗅探一条都收不到，只能干等到超时。
      //
      // Windows 版走 EdgeCdpResolver（无头 Edge），UA 天然是桌面浏览器，
      // 同一批源能解析出来 —— 这就是两端表现不一致的根源。
      // 所以改用与桌面一致的 Chrome UA，让站点返回**与电脑上相同的**播放页。
      // （Kazumi 的解析规则同样是按桌面页面结构写的。）
      if (xfdm) {
        requestUserAgent = await ctrl.getUserAgent() ?? _userAgent;
      } else {
        await ctrl.setUserAgent(_userAgent);
      }

      // 【混合内容 · 关键】
      //
      // Android WebView 默认在 https 页面里**拦截** http 子资源。
      // 实测大量源是「播放页 https、m3u8 http」的组合，被拦后嗅探同样
      // 一条都收不到 → 表现就是「解析不出来」。
      // webview_flutter 通用层没暴露这个开关，只能取 Android 专属实例。
      try {
        final plat = ctrl.platform;
        if (plat is AndroidWebViewController) {
          await plat.setMixedContentMode(MixedContentMode.alwaysAllow);
          // 部分播放器要用户手势才起播；解析阶段没有真实手势，放开限制
          // 【v2.1.12 · 第三次修正，这次是实测结论】
      //
      // 禁播（true）→ DM84 这类站点**永远不请求 m3u8** → 解析必然超时；
      // 允许播放（false）→ 能拿到地址，但会有声音。
      //
      // 结论：**必须允许播放**，声音改用「页面内 250ms 静音循环 + 拿到即清空」
      // 压制（见 muteMediaScript / _stopResolverWebView）。
      await plat.setMediaPlaybackRequiresUserGesture(false);
        }
      } catch (e) {
        kLog('[AndroidWebView] 混合内容设置失败（继续）: $e');
      }

      // 【Kazumi 同款】内容嗅探走独立通道（不带后缀也必须采信）
      await ctrl.addJavaScriptChannel(
        'KChanM3U8',
        onMessageReceived: (msg) =>
            onJsReport(msg.message.trim(), base: url, fromContentSniff: true),
      );
      // URL 级通道（video 标签 / iframe legacy / 周期扫描）
      await ctrl.addJavaScriptChannel(
        'KChanMedia',
        onMessageReceived: (msg) {
          final raw = msg.message.trim();
          if (raw.isEmpty) return;
          if (xfdm && raw.startsWith('{')) {
            try {
              final hit = jsonDecode(raw) as Map<String, dynamic>;
              if (hit['xfdmStatus'] is int) {
                note('稀饭播放接口 HTTP ${hit['xfdmStatus']}');
                return;
              }
              final page = Uri.tryParse(hit['page'] as String? ?? '');
              final expected = Uri.parse(url);
              final media = Uri.tryParse(hit['url'] as String? ?? '');
              if (page?.origin != expected.origin || page?.path != expected.path ||
                  media == null || !['http', 'https'].contains(media.scheme) ||
                  media.host.isEmpty || media.userInfo.isNotEmpty ||
                  looksLikeAdUrl(media.toString(), type: hit['type'] as String?) || completer.isCompleted) return;
              completer.complete(ResolvedStream(
                url: media.toString(),
                type: hit['type'] == 'application/x-mpegURL'
                    ? 'application/x-mpegURL' : 'video/mp4',
                headers: {'Referer': page!.toString(), 'User-Agent': requestUserAgent},
                via: '稀饭浏览器播放响应',
              ));
            } catch (_) {}
            return;
          }
          onJsReport(raw, base: url);
        },
      );

      // 每次导航都重新挂钩子（多页/换线路场景）
      Future<bool> loginRequired() async {
        if (loginSiteForEpisode(url) == null || finished || completer.isCompleted) return false;
        try {
          final current = await ctrl.currentUrl();
          if (current == null || loginSiteForEpisode(current) != loginSiteForEpisode(url)) return false;
          final required = await ctrl.runJavaScriptReturningResult(loginProbe(url));
          if (required == true || required == 'true' || required == 1) {
            if (!finished && !completer.isCompleted) {
              completer.completeError(SourcePageException(loginMessage(url)));
            }
            return true;
          }
        } catch (_) {}
        return false;
      }

      await ctrl.setNavigationDelegate(NavigationDelegate(
        onNavigationRequest: (req) {
          final u = req.url;
          // 【v2.2.0】追踪/广告域名直接拦截：不加载、不等待
          if (_isBlockedHost(u)) {
            return NavigationDecision.prevent;
          }
          final scheme = Uri.tryParse(u)?.scheme;
          if (scheme != 'https' && scheme != 'http' && u != 'about:blank') {
            return NavigationDecision.prevent;
          }
          if (isMediaUrl(u) && !looksLikeAdUrl(u)) {
            if (!found.contains(u)) {
              found.add(u);
              note('导航命中 $u');
            }
            Future.microtask(() => finish('导航命中'));
            return NavigationDecision.prevent;
          }
          return NavigationDecision.navigate;
        },
        onPageStarted: (u) {
          if (finished || completer.isCompleted) return;
          note('开始加载 $u');
          // 【v2.1.12】尽早静音：站点常在 DOM 一就绪就开始播放
          ctrl.runJavaScript(muteMediaScript).catchError((_) {});
          if (xfdm && documentScriptView == null) {
            ctrl.runJavaScript(xfdmWebPlaybackScript).catchError((_) {});
          }
        },
        onPageFinished: (u) async {
          if (finished || completer.isCompleted) return;
          if (loginSiteForEpisode(url) != null && await loginRequired()) return;
          if (finished || completer.isCompleted) return;
          note('加载完成 $u');
          if (xfdm && documentScriptView == null) {
            await ctrl.runJavaScript(xfdmWebPlaybackScript).catchError((_) {});
          }
          // 页面换了就重新挂钩子（脚本里用 __kchanHooked 幂等）
          try {
            await ctrl.runJavaScript(legacy ? legacyIframeScript : kazumiSniffScript);
          } catch (_) {}
          try {
            await ctrl.runJavaScript(iframeHookScript);
          } catch (_) {}
          // 【v2.1.12】解析页面一律静音：否则用户会听到站点自己在播的声音
          try {
            await ctrl.runJavaScript(muteMediaScript);
          } catch (_) {}
          try {
            await ctrl.runJavaScript(autoPlayScript);
          } catch (_) {}
          await _probe(ctrl, url, found, note);
          await collectVars();
          if (found.isNotEmpty) finish('页面完成后探测命中');
          // 【v2.1.19】慢站（sorani 首屏 13.5s）加载完成时，之前的自动点播
          // 轮询都发生在“还没加载完”的阶段 → 从没点中过。这里补两次：
          if (finished || completer.isCompleted) return;
          timers.add(Timer(const Duration(milliseconds: 800), () async {
            if (finished || completer.isCompleted) return;
            try {
              await ctrl.runJavaScript(autoPlayScript);
            } catch (_) {}
          }));
          timers.add(Timer(const Duration(milliseconds: 2500), () async {
            if (finished || completer.isCompleted) return;
            try {
              await ctrl.runJavaScript(autoPlayScript);
            } catch (_) {}
          }));
        },
        onWebResourceError: (e) => note('资源错误 ${e.errorCode} ${e.description}'),
        onUrlChange: (c) {
          final u = c.url;
          if (!finished && !completer.isCompleted && u != null &&
              isMediaUrl(u) && !looksLikeAdUrl(u) && !found.contains(u)) {
            found.add(u);
            note('URL 变化命中 $u');
            finish('URL 变化命中');
          }
        },
      ));

      if (completer.isCompleted) return const ResolvedStream(url: '');
      if (xfdm && ctrl.platform is AndroidWebViewController) {
        final id = (ctrl.platform as AndroidWebViewController).webViewIdentifier;
        try {
          if (await documentScript.invokeMethod<bool>('install', {
            'viewId': id, 'script': '$xfdmWebPlaybackScript\n$muteMediaScript',
          }) == true) {
            documentScriptView = id;
          }
        } on PlatformException {
          // Fall back to the page navigation callbacks.
        } on MissingPluginException {
          // Older installations can still use normal DOM inspection.
        }
      }
      if (completer.isCompleted) return const ResolvedStream(url: '');
      await ctrl.loadRequest(Uri.parse(url));
      note('已发起加载 (legacy=$legacy)');

      // 立即注入一次（尽早 hook fetch/XHR/标签）
      try {
        await ctrl.runJavaScript(legacy ? legacyIframeScript : kazumiSniffScript);
      } catch (_) {}

      // 【v2.1.19】主页面跑到一半还没命中、但已经发现「播放器页」时，
      // 直接把它当顶层文档再加载一次（mgnacg 的 cloudplay 就是这样拿到的）。
      // 放在 55% 时间点：既给主页面足够机会，又留出重试窗口。
      final hintAt = (timeout.inMilliseconds * 0.55).round();
      timers.add(Timer(Duration(milliseconds: hintAt), () async {
        if (completer.isCompleted) return;
        if (found.isNotEmpty) return;
        final hint = playerHints.firstWhere(
          (u) => u != url,
          orElse: () => '',
        );
        if (hint.isEmpty) return;
        note('改加载播放器页 $hint');
        try {
          await ctrl.loadRequest(Uri.parse(hint));
        } catch (e) {
          note('加载播放器页失败 $e');
        }
      }));

      // 定时轮询：jx 播放器要先加载 artplayer/hls.js 再发解析请求，给足时间
      for (final ms in [1200, 2500, 4000, 6500, 9000, 13000, 15000, 17000, 19000, 21000, 24000]) {
        if (ms >= timeout.inMilliseconds) break;
        timers.add(Timer(Duration(milliseconds: ms), () async {
          if (loginSiteForEpisode(url) != null && await loginRequired()) return;
          if (finished || completer.isCompleted) return;
          try {
            await ctrl.runJavaScript(iframeHookScript);
          } catch (_) {}
          // 每轮都静音（站点会在播放器就绪后重新 play）
          try {
            await ctrl.runJavaScript(muteMediaScript);
          } catch (_) {}
          // 前几轮同时尝试自动播放（按钮出现得晚）
          // 【v2.1.19】SPA 站点（sorani 等）播放器 8~12 秒才挂上去，
          // 只在 5 秒内自动点播放会错过 → 放宽到 13 秒。
          // 慢站（sorani）加载完成在 13s 之后，点名要覆盖到 21s
          if (ms <= 21000) {
            try {
              await ctrl.runJavaScript(autoPlayScript);
            } catch (_) {}
          }
          try {
            await _probe(ctrl, url, found, note);
            await collectVars();
            if (found.isNotEmpty) finish('轮询命中');
          } catch (e) {
            note('轮询失败 $e');
          }
        }));
      }

      return await completer.future.timeout(
        timeout,
        onTimeout: () {
          final best = pickBest();
          if (best != null) return best;
          throw ResolveException('解析超时', detail: log.join(' / '));
        },
      );
    } on ResolveException {
      rethrow;
    } catch (e) {
      throw ResolveException('WebView 解析异常', detail: e.toString());
    } finally {
      finished = true;
      _cancel = null;
      for (final timer in timers) {
        timer.cancel();
      }
      try {
        if (documentScriptView != null) {
          await documentScript.invokeMethod<void>('remove', {'viewId': documentScriptView});
        }
      } catch (_) {}
      try {
        await ctrl.removeJavaScriptChannel('KChanM3U8');
        await ctrl.removeJavaScriptChannel('KChanMedia');
        await ctrl.loadRequest(Uri.parse('about:blank'));
      } catch (_) {}
    }
  }

  Future<void> _probe(
    WebViewController ctrl,
    String base,
    List<String> found,
    void Function(String) note,
  ) async {
    try {
      final r = await ctrl.runJavaScriptReturningResult(probeScript);
      final s = r.toString();
      for (final u in scanMedia(s)) {
        final full = absUrl(u, base);
        if (isMediaUrl(full) && !looksLikeAdUrl(full) && !found.contains(full)) {
          found.add(full);
          note('探测命中 $full');
        }
      }
      // 也直接扫一遍原始返回（scanMedia 的正则可能有边角漏网）
      for (final piece in s.split(RegExp(r'[\s\\",]+'))) {
        final t = piece.trim();
        if (t.startsWith('http') && isMediaUrl(t) && !looksLikeAdUrl(t) && !found.contains(t)) {
          found.add(t);
          note('探测(raw)命中 $t');
        }
      }
    } catch (_) {
      // 页面还没准备好时 runJavaScript 会失败，正常忽略
    }
  }
}

/// 【Kazumi blobParserScript + videoTagParserScript 原样移植】
///
/// 与 Kazumi 的唯一区别：上报通道从 `flutter_inappwebview.callHandler`
/// 换成 webview_flutter 的 `KChanM3U8.postMessage` / `KChanMedia.postMessage`。
///
/// 关键判定：**按响应内容是否 `#EXTM3U` 判定**，而不是 URL 后缀 ——
/// jx 云播的 m3u8 经常长这样：`https://vip.xxx.com/play?id=123&tm=456`，
/// 没有 .m3u8 后缀，纯 URL 匹配必漏。
const String kazumiSniffScript = r'''
(function(){
  if (window.__kchanSniffed) return;
  window.__kchanSniffed = true;

  function reportM3U8(u){
    try{ if (u && typeof u === 'string' && u.length > 4) KChanM3U8.postMessage(u); }catch(e){}
  }

  // 从任意文本（HTML / JSON / JS）里抠出 m3u8 地址。
  // 很多站点的播放地址是接口返回的 JSON，body 并不是 #EXTM3U 开头，
  // 旧实现会整段漏掉 —— moonci 这类 Next.js 站点就是这么失败的。
  function scanText(text){
    try{
      if (!text || typeof text !== 'string') return;
      var re = /(https?:\/\/[^"'\s\\<>]+?\.m3u8[^"'\s\\<>]*)|(\/[^"'\s\\<>]+?\.m3u8[^"'\s\\<>]*)/gi;
      var m, hit = 0;
      while ((m = re.exec(text)) !== null && hit < 3){
        var u = m[0];
        if (u.indexOf('http') !== 0) {
          try { u = new URL(u, location.href).href; } catch(e){ continue; }
        }
        if (/\.m3u8$/i.test(u.split(/[?#]/, 1)[0])) reportM3U8(u);
        else reportUrl(u);
        hit++;
      }
    }catch(e){}
  }
  function reportUrl(u){
    try{ if (u && typeof u === 'string' && u.length > 8) KChanMedia.postMessage(u); }catch(e){}
  }

  // ── 1) blobParser：按「响应内容」嗅探 m3u8（Kazumi 命中率的核心）──
  try{
    var _r_text = window.Response && window.Response.prototype && window.Response.prototype.text;
    if (_r_text){
      window.Response.prototype.text = function(){
        var self = this;
        return new Promise(function(resolve, reject){
          _r_text.call(self).then(function(text){
            resolve(text);
            try{
              if (text && text.trim().indexOf('#EXTM3U') === 0){
                reportM3U8(self.url);
              } else {
                scanText(text);
              }
            }catch(e){}
          }).catch(reject);
        });
      };
    }
  }catch(e){}

  try{
    var _r_json = window.Response && window.Response.prototype && window.Response.prototype.json;
    if (_r_json){
      window.Response.prototype.json = function(){
        var self = this;
        return _r_json.call(self).then(function(obj){
          try{ scanText(JSON.stringify(obj)); }catch(e){}
          return obj;
        });
      };
    }
  }catch(e){}

  try{
    var _open = window.XMLHttpRequest.prototype.open;
    window.XMLHttpRequest.prototype.open = function(){
      var args = arguments;
      // 【诊断】把「像取流接口」的请求也报上来（只报一次，量很小），
      // 方便定位 SPA 站点真正的播放地址接口。
      try{
        var uu = String(args[1] || '');
        if (/\/api\/|\/play|player|video|episode/i.test(uu) && uu.indexOf('http') === 0) {
          reportUrl(uu);
        }
      }catch(e){}
      // hls.js / 播放器拉 playlist 时，请求 URL 本身就是 m3u8（可能是 blob 播放）
      try{
        var uu2 = String(args[1] || '');
        if (/\.m3u8|mime=m3u8|format=m3u8|\.m4s|\.mp4/i.test(uu2)) {
          reportUrl(uu2);
        }
      }catch(e){}
      this.addEventListener('load', function(){
        try{
          var content = this.responseText;
          if (content && content.trim().indexOf('#EXTM3U') === 0){
            reportM3U8(args[1]);
          } else {
            scanText(content);
          }
        }catch(e){}
      });
      return _open.apply(this, args);
    };
  }catch(e){}

  // ── 2) videoTagParser：盯 <video>/<source> 的 src ──
  function processVideoElement(video){
    try{
      var src = video.getAttribute('src');
      if (src && src.trim() !== '' && src.indexOf('blob:') !== 0 && src.indexOf('googleads') < 0){
        reportUrl(src);
        return true;
      }
      var sources = video.getElementsByTagName('source');
      for (var i = 0; i < sources.length; i++){
        src = sources[i].getAttribute('src');
        if (src && src.trim() !== '' && src.indexOf('blob:') !== 0 && src.indexOf('googleads') < 0){
          reportUrl(src);
          return true;
        }
      }
    }catch(e){}
    return false;
  }
  function setupVideoProcessing(){
    try{
      var vs = document.querySelectorAll('video');
      for (var i = 0; i < vs.length; i++){ if (processVideoElement(vs[i])) return; }
      _observer.observe(document.body || document.documentElement, {
        childList: true, subtree: true, attributes: true, attributeFilter: ['src']
      });
    }catch(e){}
  }
  var _observer = new MutationObserver(function(mutations){
    for (var i = 0; i < mutations.length; i++){
      var mutation = mutations[i];
      if (mutation.type === 'attributes' && mutation.target.nodeName === 'VIDEO'){
        if (processVideoElement(mutation.target)) return;
        continue;
      }
      var nodes = mutation.addedNodes;
      for (var j = 0; j < nodes.length; j++){
        var node = nodes[j];
        if (node.nodeName === 'VIDEO'){ if (processVideoElement(node)) return; }
        if (node.querySelectorAll){
          var vids = node.querySelectorAll('video');
          for (var k = 0; k < vids.length; k++){ if (processVideoElement(vids[k])) return; }
        }
      }
    }
  });
  if (document.readyState === 'loading'){
    document.addEventListener('DOMContentLoaded', setupVideoProcessing);
  } else {
    setupVideoProcessing();
  }

  // ── 3) K酱 原有兜底：fetch/XHR 的 URL 级上报 + 周期扫全局变量 ──
  function report(u){ reportUrl(u); }
  window.__kchanReport = report;
  try{
    var _f = window.fetch;
    if (_f){
      window.fetch = function(){
        try{
          var a = arguments[0];
          report(typeof a === 'string' ? a : (a && a.url));
        }catch(e){}
        return _f.apply(this, arguments);
      };
    }
  }catch(e){}
  try{
    var d = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
    if (d && d.set){
      Object.defineProperty(HTMLMediaElement.prototype, 'src', {
        configurable: true,
        get: d.get,
        set: function(v){ try{ report(v); }catch(e){} return d.set.call(this, v); }
      });
    }
  }catch(e){}
  setInterval(function(){
    try{ if (window.Vurl) report(window.Vurl); }catch(e){}
    try{ if (window.art && window.art.url) report(window.art.url); }catch(e){}
    try{ if (window.option && window.option.url) report(window.option.url); }catch(e){}
  }, 700);
})();
''';

/// 【Kazumi jsBridgeDebugScript 原样移植】legacy（api=1）源专用。
///
/// 盯 `<iframe>` 的 src（静态 + 动态插入 + 属性变更全部覆盖），
/// 上报给 Dart 后用 [decodeVideoSource] 从 query 参数里解出真实地址。
const String legacyIframeScript = r'''
(function(){
  if (window.__kchanSniffed) return;
  window.__kchanSniffed = true;

  function report(u){
    try{ if (u && typeof u === 'string' && u.length > 8) KChanMedia.postMessage(u); }catch(e){}
  }
  window.__kchanReport = report;

  function processIframeElement(iframe){
    try{
      var src = iframe.getAttribute('src');
      if (src) report(src);
    }catch(e){}
  }

  // 已有的 iframe 先扫一遍
  try{
    var fs = document.querySelectorAll('iframe');
    for (var i = 0; i < fs.length; i++) processIframeElement(fs[i]);
  }catch(e){}

  var _observer = new MutationObserver(function(mutations){
    mutations.forEach(function(mutation){
      if (mutation.type === 'attributes' && mutation.target.nodeName === 'IFRAME'){
        processIframeElement(mutation.target);
      } else {
        mutation.addedNodes.forEach(function(node){
          if (node.nodeName === 'IFRAME') processIframeElement(node);
          if (node.querySelectorAll){
            node.querySelectorAll('iframe').forEach(processIframeElement);
          }
        });
      }
    });
  });
  _observer.observe(document.documentElement, {
    childList: true,
    subtree: true,
    attributes: true,
    attributeFilter: ['src']
  });
})();
''';

/// 把钩子也挂进子 iframe（jx 播放器常在子 iframe 里，顶层钩子管不到）。
const String iframeHookScript = r'''
(function(){
  if (!window.__kchanReport){
    window.__kchanReport = function(u){
      try{ if (u && typeof u === 'string' && u.length > 8) KChanMedia.postMessage(u); }catch(e){}
    };
  }
  try{
    var fs = document.querySelectorAll('iframe');
    for (var i = 0; i < fs.length; i++){
      var f = fs[i];
      try{ if (f.src) window.__kchanReport(f.src); }catch(e){}
      try{
        var w = f.contentWindow;
        if (!w || w.__kchanHooked) continue;
        var d = w.document;
        if (!d) continue;
        w.__kchanHooked = true;
        (function(w, d){
          function report(u){
            try{ if (u && typeof u === 'string' && u.length > 8) KChanMedia.postMessage(u); }catch(e){}
          }
          try{
            var _f = w.fetch;
            if (_f){ w.fetch = function(){ try{ var a=arguments[0]; report(typeof a==='string'?a:(a&&a.url)); }catch(e){} return _f.apply(this,arguments); }; }
          }catch(e){}
          try{
            var _o = w.XMLHttpRequest.prototype.open;
            w.XMLHttpRequest.prototype.open = function(m,u){ try{ report(u); }catch(e){} return _o.apply(this,arguments); };
          }catch(e){}
          try{
            var dd = Object.getOwnPropertyDescriptor(w.HTMLMediaElement.prototype,'src');
            if (dd && dd.set){
              Object.defineProperty(w.HTMLMediaElement.prototype,'src',{
                configurable:true, get:dd.get,
                set:function(v){ try{ report(v); }catch(e){} return dd.set.call(this,v); }
              });
            }
          }catch(e){}
          try{
            var t = d.querySelectorAll('video,source');
            for (var k=0;k<t.length;k++){ if (t[k].src) report(t[k].src); }
          }catch(e){}
          try{
            setInterval(function(){
              try{ if (w.Vurl) report(w.Vurl); }catch(e){}
              try{ if (w.art && w.art.url) report(w.art.url); }catch(e){}
              try{
                var vs = d.querySelectorAll('video');
                for (var n=0;n<vs.length;n++){ if (vs[n].src) report(vs[n].src); }
              }catch(e){}
            }, 700);
          }catch(e){}
        })(w, d);
      }catch(e){}
    }
  }catch(e){}
  return 'ok';
})();
''';

/// 主动探测脚本：把页面里当前能看到的媒体地址/播放器地址整体吐出来。
/// 【v2.1.12 · 解析提速】自动触发播放。
///
/// 很多资源站（实测 7sefun）**页面加载完成后不会自己发播放请求**，
/// 必须点一下播放按钮才会请求 m3u8/mp4 —— 否则只能干等超时。
/// 这里做一套通用启发式：按可见性 + 文案/class 匹配去点，幂等且限制次数。
/// 【v2.1.12 · 真机实测】把解析用 WebView 里的媒体**静音并暂停**。
///
/// 症状：界面还在「解析中」，却已经能听到动漫声音。
/// 原因是资源站页面自己开始播放，声音从这个隐藏 WebView 出来，
/// 而我们的播放器此时根本还没创建。
const String muteMediaScript = r'''
(function(){
  try{
    function mute(){
      var roots = [document];
      try{
        var fs = document.querySelectorAll('iframe');
        for (var k = 0; k < fs.length; k++){
          try{ if (fs[k].contentDocument) roots.push(fs[k].contentDocument); }catch(e){}
        }
      }catch(e){}
      for (var r = 0; r < roots.length; r++){
        var ms = [];
        try{ ms = roots[r].querySelectorAll('video,audio'); }catch(e){ continue; }
        for (var i = 0; i < ms.length; i++){
          try{
            ms[i].muted = true;
            ms[i].volume = 0;
            // 【v2.1.19 · 关键修正】以前是「静音 + 暂停」：
            // 暂停会让播放器**根本不去请求视频地址**（mgnacg/sorani 实测），
            // 于是既没画面、又可能因为页面别的声音还在响。改成「静音 + 继续播放」：
            //   · 静音后 Chrome 允许自动播放（不会再出声）
            //   · 播放器照常去拉流 → 我们的钩子/原生嗅探能拿到地址
            if (ms[i].paused) {
              var pr = ms[i].play();
              if (pr && pr.catch) pr.catch(function(){});
            }
          }catch(e){}
        }
      }
    }
    mute();
    // 【v2.1.12】装一个 250ms 的循环：站点一旦开始出声就立刻被压掉。
    // 为什么不只靠 outer 的轮询：轮询间隔 1~5 秒，足够用户听到好几秒声音。
    if (!window.__kchanMuteTimer) {
      window.__kchanMuteTimer = setInterval(mute, 250);
    }
  }catch(e){}
})();
''';

const String autoPlayScript = r'''
(function(){
  try{
    if (window.__kchanAutoAt && Date.now() - window.__kchanAutoAt < 1200) return;
    window.__kchanAutoAt = Date.now();
    var re = /(播放|立即播放|开始播放|继续播放|点击播放|正片|第\s*\d+\s*[集话話]|play)/i;
    function visible(el){
      try{
        var r = el.getBoundingClientRect();
        return r.width > 8 && r.height > 8 && r.top < (window.innerHeight * 4);
      }catch(e){ return false; }
    }
    function clickIn(root){
      var n = 0;
      var els;
      try{ els = root.querySelectorAll('a,button,[role=button],div,span,i'); }catch(e){ return 0; }
      for (var i = 0; i < els.length && n < 6; i++){
        var el = els[i];
        if (el.__kchanClicked) continue;
        var txt = (el.innerText || el.textContent || '').replace(/\s+/g, ' ').trim();
        var al = '';
        try{ al = el.getAttribute('aria-label') || ''; }catch(e){}
        var cls = '';
        try{ cls = (el.className && el.className.toString) ? el.className.toString() : ''; }catch(e){}
        var hit = (txt && txt.length <= 14 && re.test(txt)) || re.test(al) ||
                  /(play-btn|playbutton|play_btn|btn-play|player-btn|play-icon)/i.test(cls);
        if (!hit) continue;
        if (!visible(el)) continue;
        el.__kchanClicked = 1;
        try{ el.click(); n++; }catch(e){}
      }
      return n;
    }
    var total = clickIn(document);
    try{
      var fs = document.querySelectorAll('iframe');
      for (var k = 0; k < fs.length; k++){
        try{ if (fs[k].contentDocument) total += clickIn(fs[k].contentDocument); }catch(e){}
      }
    }catch(e){}
    try{
      var vs = document.querySelectorAll('video');
      for (var v = 0; v < vs.length; v++){
        try{
          // 【v2.1.12】这里**必须保持静音**：解析在隐藏 WebView 里进行，
          // 一旦解除静音，用户就会在画面出来之前先听到站点页面的声音。
          vs[v].muted = true;
          vs[v].volume = 0;
          var p = vs[v].play();
          if (p && p.catch) p.catch(function(){});
        }catch(e){}
      }
    }catch(e){}
    // 点击「播放」按钮后站点往往立刻开始出声，这里再兜一次静音
    try{
      var ms2 = document.querySelectorAll('video,audio');
      for (var q = 0; q < ms2.length; q++){
        try{ ms2[q].muted = true; ms2[q].volume = 0; }catch(e){}
      }
    }catch(e){}
    try{ window.__kchanReport && window.__kchanReport('自动播放尝试 ' + total); }catch(e){}
  }catch(e){}
})();
''';

/// 解析 [playerVarsScript] 的返回值：一行一个 URL
///
/// Android 的 `runJavaScriptReturningResult` 返回的是 **JSON 字符串字面量**
/// （带引号、`\n` 转义），这里统一清洗成 URL 列表，并补全相对地址。
@visibleForTesting
List<String> parsePlayerVars(String raw, String base) {
  var s = raw.trim();
  if (s.isEmpty || s == 'null') return const [];
  if (s.startsWith('"') || s.startsWith("'")) {
    try {
      s = jsonDecode(s) as String;
    } catch (_) {
      s = s.replaceAll(RegExp(r'''^["']|["']$'''), '');
    }
  }
  final out = <String>[];
  for (final piece in s.split('\n')) {
    final u = absUrl(piece.trim(), base);
    if (u.isNotEmpty && !out.contains(u)) out.add(u);
  }
  return out;
}

/// 从页面变量里抠「真正的播放页/直链」。
///
/// MacCMS（苹果CMS）系站点把播放地址放在 `player_aaaa.url`，
/// 而且是 **percent-encoded**；它既不在 DOM 里、也不是网络请求，
/// 所以旧嗅探完全看不到 —— moonci 的「解析不出来」就是这个原因。
const String playerVarsScript = r'''
(function(){
  var out = [];
  function push(v){ try{ if (v && typeof v === 'string') out.push(v); }catch(e){} }
  try{
    if (window.player_aaaa && window.player_aaaa.url){
      var u = window.player_aaaa.url;
      try { u = decodeURIComponent(u); } catch(e){}
      push(u);
    }
  }catch(e){}
  try{
    if (window.player_aaaa2 && window.player_aaaa2.url){
      var u2 = window.player_aaaa2.url;
      try { u2 = decodeURIComponent(u2); } catch(e){}
      push(u2);
    }
  }catch(e){}
  // 有些站点把它挂在 player_data / MacPlayer 上
  try{
    var pd = window.player_data || (window.MacPlayer && window.MacPlayer.Config);
    if (pd && pd.url) push(decodeURIComponent(pd.url));
  }catch(e){}
  try{
    var fs = document.querySelectorAll('iframe');
    for (var i = 0; i < fs.length; i++){ if (fs[i].src) push(fs[i].src); }
  }catch(e){}
  return out.join('\n');
})();
''';

const String probeScript = r'''
(function(){
  var out = [];
  function push(v){ try{ if (v && typeof v === 'string') out.push(v); }catch(e){} }
  try{ push(window.Vurl); }catch(e){}
  try{ push(window.art && window.art.url); }catch(e){}
  try{ push(window.option && window.option.url); }catch(e){}
  try{
    var vs = document.querySelectorAll('video');
    for (var i = 0; i < vs.length; i++){
      push(vs[i].src);
      if (vs[i].currentSrc) push(vs[i].currentSrc);
      try{
        for (var c = 0; c < vs[i].childNodes.length; c++){
          var ch = vs[i].childNodes[c];
          if (ch.src) push(ch.src);
        }
      }catch(e){}
    }
  }catch(e){}
  try{
    var ss = document.querySelectorAll('source');
    for (var j = 0; j < ss.length; j++){ push(ss[j].src); }
  }catch(e){}
  try{
    var fs = document.querySelectorAll('iframe');
    for (var k = 0; k < fs.length; k++){
      push(fs[k].src);
      try{
        var w = fs[k].contentWindow, d = w && w.document;
        if (d){
          try{ push(w.Vurl); }catch(e){}
          try{ push(w.art && w.art.url); }catch(e){}
          var ivs = d.querySelectorAll('video,source');
          for (var m = 0; m < ivs.length; m++){ push(ivs[m].src); if (ivs[m].currentSrc) push(ivs[m].currentSrc); }
        }
      }catch(e){}
    }
  }catch(e){}
  try{ out.push(document.documentElement.outerHTML.slice(0, 300000)); }catch(e){}
  return out.join('\n');
})();
''';
