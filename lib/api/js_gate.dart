/// JS 反爬闸门（Kazumi 反爬能力的等价实现）
///
/// ## 背景
///
/// 部分源站（实测：aafun.cc）全站挂 JS 挑战：第一次请求只返回
/// `<script src="/_guard/html.js?js=delay_jump_html">`，页面由 JS 算好
/// cookie 再刷新，纯 HTTP 永远拿不到内容。挑战脚本是加密的，无法离线复算。
/// Kazumi 的做法是让 WebView 跑一遍（它叫 antiCrawler / cookie 管理）。
///
/// ## 本文件的做法
///
///  1. **检测**：响应体形如 `_guard` / `Security Check` / 极短且只有一个
///     script 标签 → 判定为 JS 闸门。
///  2. **解锁**：用平台 JS 引擎真的加载一次该页面：
///     - Android：挂在 RootShell 的常驻离屏 WebView（[AndroidGateWebView]）
///     - Windows：无头 Edge + CDP（复用 [EdgeCdpResolver] 的通道）
///  3. **取物**：渲染后的 `outerHTML` 直接可用；同时读出 `document.cookie`
///     缓存到内存，后续同域 HTTP 请求带上 Cookie 头 —— 一次解锁，
///     后续搜索/详情/分集全部走快速 HTTP（直到进程结束或 cookie 失效）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';

import 'diag_log.dart';
import 'edge_cdp_resolver.dart';
import 'resolve_gate.dart';

/// 判断一段 HTML 是否是「JS 反爬闸门页」
bool looksLikeJsGate(String html) {
  final h = html.trim();
  if (h.contains('/_guard/')) return true;
  if (h.contains('Security Check') && h.length < 4000) return true;
  // 极短且只有一个 script（典型：<script src="/_guard/html.js?...">）
  if (h.length < 600 && h.contains('<script') && !h.contains('<div')) {
    return true;
  }
  return false;
}

/// 平台 JS 抓取器
abstract class JsGateFetcher {
  bool get available;

  /// 用 JS 引擎加载 [url]，返回渲染后的 HTML（失败返回 null）
  Future<String?> fetchRendered(String url,
      {Duration wait = const Duration(seconds: 6)});

  /// 读取某域当前 cookie（解锁后调用）
  Future<String> readCookies(String url);
}

/// Session-only cookies. Never send a verified HTTPS session to plaintext,
/// a different port, or other sites in a remotely updated rule.
class GateCookies {
  static final Map<String, String> _jar = {};

  static String? _origin(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
      return null;
    }
    return uri.origin;
  }

  static String? forUrl(String url) => _jar[_origin(url)];

  static void store(String url, String cookie) {
    final origin = _origin(url);
    if (origin == null || cookie.trim().isEmpty || cookie.contains(RegExp(r'[\r\n]'))) return;
    _jar[origin] = cookie.trim();
  }

  static void clear(String url) => _jar.remove(_origin(url));
}

// ───────────────────── Android：常驻离屏 WebView ─────────────────────

/// Android 端实现：由一个挂在 Widget 树里的常驻 WebView 驱动。
/// RootShell 启动时调用 [AndroidGateWebView.attach] 注入控制器。
class AndroidGateWebView extends JsGateFetcher {
  static AndroidGateWebView instance = AndroidGateWebView._();
  AndroidGateWebView._();

  /// 由界面层注入：loadUrl / evaluateJs 两个能力
  Future<void> Function(String url)? _loadUrl;
  Future<String> Function(String js)? _evalJs;
  void Function(void Function())? _onPageFinished;
  bool _ready = false;

  void attach({
    required Future<void> Function(String url) loadUrl,
    required Future<String> Function(String js) evalJs,
    required void Function(void Function()) onPageFinished,
  }) {
    _loadUrl = loadUrl;
    _evalJs = evalJs;
    _onPageFinished = onPageFinished;
    _ready = true;
  }

  @override
  bool get available => _ready;

  /// 常驻 WebView 只有一个，并发渲染会互相覆盖页面 → 串行化
  Future<void> _queue = Future<void>.value();

  @override
  Future<String?> fetchRendered(String url,
      {Duration wait = const Duration(seconds: 6)}) {
    final task = _queue.then((_) => _doFetch(url, wait: wait));
    _queue = task.then((_) {}, onError: (_) {});
    return task;
  }

  Future<String?> _doFetch(String url,
      {Duration wait = const Duration(seconds: 6)}) async {
    if (!_ready) return null;
    try {
      final finished = Completer<void>();
      _onPageFinished?.call(() {
        if (!finished.isCompleted) finished.complete();
      });
      await _loadUrl!(url).timeout(const Duration(seconds: 10));
      await finished.future.timeout(const Duration(seconds: 10),
          onTimeout: () {});
      // CycAni is a normal SPA. Read its visible catalog as soon as links
      // arrive, without blocking every request on the generic six-second wait.
      final page = Uri.parse(url);
      if (page.host == 'www.cycani.org') {
        final query = page.path == '/category';
        for (var i = 0; i < 20; i++) {
          final ready = await _evalJs!(query
              ? r'''!!document.querySelector('a[href^="/anime/"],input[name="verify"]') || /没有找到|暂无相关|共\s*0\s*部/.test(document.body.innerText)'''
              : '''!!document.querySelector('a[title][href*="/play/"],input[name="verify"]')''')
              .timeout(const Duration(seconds: 4));
          if (ready == 'true' || ready == '1') break;
          if (i == 19) return null;
          await Future<void>.delayed(const Duration(milliseconds: 150));
        }
      } else if (!(page.host == 'www.mutedm.com' && page.path == '/search') &&
          !(page.host == 'www.lmm21.com' && page.path == '/vod/search.html')) {
        await Future<void>.delayed(wait);
      }
      final html = await _evalJs!(
          'document.documentElement ? document.documentElement.outerHTML : ""')
          .timeout(const Duration(seconds: 4));
      return _unquote(html);
    } catch (e) {
      kLog('[JsGate] Android 渲染失败: $e');
      return null;
    }
  }

  @override
  Future<String> readCookies(String url) async {
    if (!_ready) return '';
    try {
      final expected = Uri.parse(url);
      if (expected.scheme != 'https') return '';
      final origin = jsonEncode(expected.origin);
      final c = await _evalJs!('location.origin === $origin ? document.cookie : ""')
          .timeout(const Duration(seconds: 3));
      return _unquote(c) ?? '';
    } catch (_) {
      return '';
    }
  }

  /// webview_flutter 的 runJavaScriptReturningResult 会带 JSON 引号与转义
  static String? _unquote(String raw) {
    if (raw.startsWith('"') && raw.endsWith('"')) {
      try {
        final value = jsonDecode(raw);
        return value is String && value.isNotEmpty ? value : null;
      } catch (_) { return null; }
    }
    return raw.isEmpty || raw == 'null' ? null : raw;
  }
}

// ───────────────────── Windows：Edge CDP ─────────────────────

class WindowsGateWebView extends JsGateFetcher {
  String _cookies = '';

  @override
  bool get available => Platform.isWindows;

  @override
  Future<String?> fetchRendered(String url,
      {Duration wait = const Duration(seconds: 6)}) async {
    _cookies = '';
    try {
      final page = await EdgeCdpResolver.renderedPage(url, wait: wait);
      _cookies = page?.cookies ?? '';
      return page?.html;
    } catch (e) {
      kLog('[JsGate] Windows 渲染失败: $e');
      return null;
    }
  }

  @override
  Future<String> readCookies(String url) async => _cookies;
}

/// 平台工厂
JsGateFetcher createGateFetcher() {
  if (kIsWeb) return AndroidGateWebView.instance; // 不会用到
  if (Platform.isWindows) return WindowsGateWebView();
  return AndroidGateWebView.instance;
}

// ───────────────────── 给 HTTP 抓取层的一站式帮手 ─────────────────────

/// 用平台 JS 引擎解锁 [url] 的反爬闸门：
/// 成功返回渲染后的 HTML，并顺手收割 cookie 进 [GateCookies]。
Future<String?> bypassJsGate(
  String url, {
  String referer = '',
  bool background = false,
}) async {
  final fetcher = createGateFetcher();
  if (!fetcher.available) return null;
  // 【v2.1.19】解闸门同样要开 WebView：和「线路解析」共用一把闸门锁。
  //
  // **只捡空档、绝不排队**：解闸门是「锦上添花」，一旦排到别人后面，
  // 会把用户真正要的播放解析堵住（实测追番检测里一条源解闸门要 50 秒）。
  // 有人正在解析 → 本次直接跳过，让调用方走「无 cookie 直连」或 WebView 兜底。
  final lock = ResolveGate.instance.acquire(foreground: false);
  if (lock == null) {
    kLog('[JsGate] 解析进行中，跳过本次解锁（避免堵住播放）');
    return null;
  }
  try {
    await lock;
  } catch (_) {
    return null;
  }
  final String? html;
  try {
    html = await fetcher
        .fetchRendered(url)
        .timeout(const Duration(seconds: 18), onTimeout: () => null);
  } finally {
    ResolveGate.instance.release();
  }
  if (html != null && !looksLikeJsGate(html)) {
    try {
      final ck = await fetcher.readCookies(url);
      if (ck.isNotEmpty) GateCookies.store(url, ck);
    } catch (_) {}
    return html;
  }
  return null;
}
