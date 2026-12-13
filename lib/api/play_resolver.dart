/// 播放地址解析引擎
///
/// 背景（实测结论，很重要）：
/// 国内几乎所有番剧源（AGE/libvio/aafun…）的播放页都只是**外壳**，
/// 真正地址由一个 jx 云播放器（artplayer + hls.js）在**运行时用 JS 取回**。
/// 典型证据：播放器页的内联脚本里写着 `var Vurl = '';` —— HTML 里是空的，
/// 必须由 JS 填。所以**纯 HTTP 抓取拿不到地址，必须用 WebView 跑 JS**。
/// 这正是 Kazumi 用 `useWebview: true` 的原因。
///
/// 本文件提供三层解析策略（由快到慢，逐个回退）：
///   1. [DirectHttpResolver]  纯 HTTP：部分站点把 m3u8 直接写在页面里（最省事）
///   2. [WebViewResolver]     用 WebView 加载播放页/播放器页，拦截媒体请求（主路径）
///   3. [ManualResolver]      前面都失败时，把播放器页交给用户手动播放（兜底）
///
/// 【实测已验证】用 WebView 加载 jx 播放器 URL（作为顶层文档）后，
/// 能拿到形如 `https://vip.ffzy-plays.com/.../index.m3u8` 的真实地址，
/// 且该 m3u8 与其 ts 分片均可正常下载（video/mp2t）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'android_sniffer.dart';
import 'ad_detect.dart';
import 'hls_ad_signals.dart' show inspectHlsAdSignals;
import 'diag_log.dart';
import 'playback_probe.dart';
import 'resolve_gate.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:http/http.dart' as http;

import 'kazumi_rules.dart';
import 'playback_source_order.dart';
import 'ad_removal.dart';
import 'xfdm_web_playback.dart';
import 'giri_playback.dart';
import 'source_access.dart' show trustedSite, milimiliSignInMessage;
export 'source_access.dart' show milimiliSignInMessage;
import 'sefun_playback.dart';

/// JS 反爬闸门钩子（由 Flutter 侧 js_gate.dart 注入）。
///
/// 纯 Dart 环境（vfy 验证工程）没有 WebView/Edge，钩子为 null，
/// 此时 [gateAwareGet] 退化为普通 HTTP + 原样返回 —— 行为与旧版一致。
Future<String?> Function(String url, {String referer})? jsGateHook;

/// 同域 cookie 供给（由 Flutter 侧 js_gate.dart 的 GateCookies 注入）
String? Function(String url)? gateCookieFor;

/// 判断响应是否 JS 反爬闸门页（与 js_gate.dart 的判定保持一致的精简版）
bool looksLikeGatePage(String html) {
  final h = html.trim();
  if (h.contains('/_guard/')) return true;
  if (h.contains('Security Check') && h.length < 4000) return true;
  if (h.length < 600 && h.contains('<script') && !h.contains('<div')) {
    return true;
  }
  return false;
}

/// 带反爬闸门的 HTML 抓取：
/// 自动带同域 cookie；命中闸门页时调用 [jsGateHook] 用浏览器内核解锁。
Future<String> gateAwareGet(
  String url,
  Future<String> Function(Map<String, String> headers) doGet,
  Map<String, String> headers,
) async {
  final h = <String, String>{...headers};
  final ck = gateCookieFor?.call(url);
  if (ck != null && ck.isNotEmpty && !h.containsKey('Cookie')) {
    h['Cookie'] = ck;
  }
  final html = await doGet(h);
  final hook = jsGateHook;
  if (hook == null || !looksLikeGatePage(html)) return html;
  kLog('[Resolver] 检测到 JS 闸门，尝试浏览器解锁: $url');
  final rendered = await hook(url, referer: h['Referer'] ?? '');
  return rendered ?? html;
}

/// 解析出的可播信息
class ResolvedStream {
  final String url;
  final String type; // application/x-mpegURL | video/mp4
  final Map<String, String> headers;
  final int? expiresAtMs;
  final bool urlIsCanonical;

  /// 来源说明（UI 上给用户看，便于判断是否走了兜底）
  final String via;

  /// 若需要用户手动点一下（兜底路径），这里是那个播放器页地址
  final String? manualPageUrl;

  /// 【v1.8.0】CDN 注入的广告分片区间（毫秒）：(开始, 结束)
  ///
  /// 实测这些资源站会在 m3u8 里**插入一整块广告分片**（播放列表带
  /// `# ppvod-ad-injected` 标记，广告块被两个 `#EXT-X-DISCONTINUITY` 夹住，
  /// 且片段时长整齐划一）。这块是**独立内容**，跳过它不会跳过正片 ——
  /// Kazumi 规则里的 `adBlocker` 干的就是这件事。
  final List<({int startMs, int endMs})> adRanges;

  const ResolvedStream({
    required this.url,
    this.type = 'video/mp4',
    this.headers = const {},
    this.expiresAtMs,
    this.urlIsCanonical = false,
    this.via = '',
    this.manualPageUrl,
    this.adRanges = const [],
  });

  bool get isHls => mediaTypeForUrl(url, type: type) == hlsMediaType;

  String get mediaUrl =>
      expiresAtMs == null && !urlIsCanonical ? normalizeMediaUrl(url) : url;

  String urlForRule(KazumiRule rule) => keepsMediaUrl(rule) ? url : mediaUrl;

  bool get isEmpty => url.isEmpty;
}

/// 给解析结果补上「注入广告区间」（仅 HLS；是否启用由调用方判断）
Future<ResolvedStream> withAdRanges(ResolvedStream s, String referer) async {
  if (!s.isHls) return s;
  final ranges = await scanInjectedAds(s.url, {
    ...s.headers,
    if (referer.isNotEmpty && !s.headers.containsKey('Referer')) 'Referer': referer,
  });
  if (ranges.isEmpty) return s;
  return ResolvedStream(
    url: s.url,
    type: s.type,
    headers: s.headers,
    expiresAtMs: s.expiresAtMs,
    urlIsCanonical: s.urlIsCanonical,
    via: s.via,
    manualPageUrl: s.manualPageUrl,
    adRanges: ranges,
  );
}

/// 广告扫描结果缓存（5 分钟）
///
/// 【v2.1.16】换线路 / 重进播放 / 看门狗重建都会重新解析，播放列表没变时
/// 重复扫描既费流量又拖慢起播；命中缓存直接给区间。
final Map<String, ({DateTime at, List<({int startMs, int endMs})> ranges})>
    _adScanMemo = {};

/// 【v1.8.0 · 对齐 Kazumi 的 adBlocker】扫描 HLS 播放列表里的**注入广告块**。
///
/// 背景（实测）：资源站 CDN 会在原片的 m3u8 里插一整块广告分片：
///   - 播放列表里出现 `# ppvod-ad-injected` 之类的注入标记；
///   - 广告块被两个 `#EXT-X-DISCONTINUITY` 夹住；
///   - 广告块的片段时长**整齐划一**（实测全是 4.000s），而正片片段时长参差。
///
/// 返回广告块的时间区间（毫秒）。解析不了就返回空列表（不折腾、照常播）。
Future<List<({int startMs, int endMs})>> scanInjectedAds(
  String playlistUrl,
  Map<String, String> headers, {
  int depth = 0,
}) async {
  if (depth > 1) return const []; // 主列表只下钻一层，避免循环引用
  // 【v2.1.16】同一地址 5 分钟内只扫一次：换线路/重进播放/看门狗重建
  // 都会重新解析，重复扫描既费流量又拖慢起播。
  final cacheKey = '$playlistUrl|${headers['Referer'] ?? ''}';
  final memo = _adScanMemo[cacheKey];
  if (memo != null &&
      DateTime.now().difference(memo.at) < const Duration(minutes: 5)) {
    return memo.ranges;
  }
  final client = http.Client();
  try {
    final res = await client
        .get(Uri.parse(playlistUrl), headers: headers)
        .timeout(const Duration(seconds: 3));
    if (res.statusCode != 200) return const [];
    final text = utf8.decode(res.bodyBytes, allowMalformed: true);

    // ① 可能是多码率主列表：取其中的子列表再扫一次（只下钻一层）
    // 主播放列表里只有 #EXT-X-STREAM-INF → 这是一个「主列表」，
    // 真正的分片列表在它指向的子 m3u8 里，递归一层去扫。
    //
    // 【v2.0.0 修】这里原来写的是 `return scanInjectedAds(...)`（漏了 await）。
    // 在 async 函数里直接 return 一个 Future 虽然语义上等价于 await，
    // 但外层包在 try/catch 里时，异常不会被这个 catch 捕获，
    // 且静态分析会报 unawaited_return_in_try_block —— 属于隐患，补上 await。
    if (!text.contains('#EXTINF') && text.contains('#EXT-X-STREAM-INF')) {
      // 【v2.1.11 · 修「前贴广告永远识别不到」】
      //
      // 这条正则要匹配主列表里的**任意一行**子列表地址，但没开 multiLine 时
      // Dart 的 `^` 只匹配整个字符串开头 —— 而真实主列表第一行永远是
      // `#EXTM3U`，所以永远匹配不到子列表 → 只发了主列表一次请求就返回空
      // → 广告区间永远是 []，自动跳过前贴从来没生效过。
      final m = RegExp(r'^\s*([^\s#][^\s]*\.m3u8[^\s]*)',
              caseSensitive: false, multiLine: true)
          .firstMatch(text);
      if (m != null) {
        final sub = Uri.parse(playlistUrl).resolve(m.group(1)!).toString();
        final r = await scanInjectedAds(sub, headers, depth: depth + 1);
        _adScanMemo[cacheKey] = (at: DateTime.now(), ranges: r);
        return r;
      }
      return const [];
    }

    // 统一走「共享的广告识别」（缓存代理剔除广告用的是同一份实现，
    // 避免两边判据不一致导致「扫到了却没剔」）
    final ranges = <({int startMs, int endMs})>[];
    inspectHlsAdSignals(const LineSplitter().convert(text), Uri.parse(playlistUrl),
        ranges: detectAdRanges(text), detectedRanges: ranges);
    if (ranges.isNotEmpty) {
      kLog('[广告] 播放列表含注入广告 ${ranges.length} 段: '
          '${ranges.map((r) => '${(r.startMs / 1000).toStringAsFixed(1)}~${(r.endMs / 1000).toStringAsFixed(1)}s').join(', ')}');
    }
    _adScanMemo[cacheKey] = (at: DateTime.now(), ranges: ranges);
    return ranges;
  } catch (_) {
    return const [];
  } finally {
    client.close();
  }
}

/// 解析失败时抛这个，带可读原因
class ResolveException implements Exception {
  final String message;
  final String detail;
  const ResolveException(this.message, {this.detail = ''});
  @override
  String toString() => detail.isEmpty ? message : '$message（$detail）';
}

/// A short-lived navigation failure, not a denial, login page or rate limit.
class TransientPlaybackException extends ResolveException {
  const TransientPlaybackException(super.message);
}

class SourcePageException extends ResolveException {
  const SourcePageException(super.message, {this.statusCode});
  final int? statusCode;
}


bool isMilimiliWatchPage(String url) {
  final page = Uri.tryParse(url);
  return trustedSite('milimili', page) &&
      page?.path == '/watch';
}

String? loginSiteForEpisode(String url) {
  if (isMilimiliWatchPage(url)) return 'milimili';
  final uri = Uri.tryParse(url);
  if (trustedSite('ciyuancheng', uri) &&
      RegExp(r'^/anime/\d+/play/\d+/?$').hasMatch(uri!.path)) return 'ciyuancheng';
  return null;
}

String loginMessage(String url) => loginSiteForEpisode(url) == 'ciyuancheng'
    ? '次元城需要登录。请到「我的 → 设置 → 播放线路 → 线路大类」，点击 ciyuancheng 的网址登录，完成后重试。'
    : milimiliSignInMessage;

String loginProbe(String url) => loginSiteForEpisode(url) == 'ciyuancheng'
    ? r'''(() => {
      const text = document.body?.innerText || '';
      return text.includes('登录后观看') &&
          (text.includes('请先登录账户') || text.includes('播放地址需要验证登录状态'));
    })()'''
    : milimiliSignInVisible;

const milimiliSignInVisible = r"""(() => {
  const gate = document.querySelector('.player-login-gate');
  return !!(gate && gate.getClientRects().length &&
      gate.textContent.includes('登录后即可观看'));
})()""";

const _uaDesktop =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36';
const _uaMobile =
    'Mozilla/5.0 (Linux; Android 13; Pixel 6) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36';

/// 媒体地址识别：命中即认为是真实播放流
///
/// 【务必用三引号 raw string】
///  单引号 raw string 里写 `\'` 不是转义（raw 会把反斜杠原样保留），
///  于是那个引号提前把字符串结束掉，剩下的片段变成一个残缺的字符类，
///  运行期直接抛 `FormatException: Unterminated character class`——
///  实测就是它导致 MXdm 等源「解析必定失败」。
final _mediaRe = RegExp(
  r'''https?://[^\s"'<>\\]+?\.(?:m3u8|mp4|flv)(?:\?[^\s"'<>\\]*)?''',
  caseSensitive: false,
);

/// 明显不是正文视频的地址（广告、统计、图片）
bool _isNoise(String u) {
  final l = u.toLowerCase();
  const bad = [
    'baidu.com',
    'hm.js',
    'google-analytics',
    'googletagmanager',
    'doubleclick',
    '.gif',
    '.png',
    '.jpg',
    '.jpeg',
    '.webp',
    '.svg',
    '.css',
    '.woff',
  ];
  for (final b in bad) {
    if (l.contains(b)) return true;
  }
  return false;
}

// A discovered MP4 can still be a page ad from a known ad network.
const playbackAdHosts = [
  'adkwai.com',
  'admaster.com',
  'admaster.com.cn',
  'adsqrt.com',
  'doubleclick.net',
  'googlesyndication.com',
];

const playbackAdUrlMarkers = [
  'adkwai', 'advideo', 'ad-video', '/ad/', 'ggad', 'advert', 'admaster', '/ads/',
];

bool looksLikeAdUrl(String url, {String? type}) {
  if (isProgressiveMp4Type(mediaTypeForUrl(url, type: type))) {
    final media = Uri.tryParse(url);
    final host = media?.host.toLowerCase() ?? '';
    return media?.path.toLowerCase().contains('/advideolp/') == true ||
        playbackAdHosts.any((domain) => host == domain || host.endsWith('.$domain'));
  }
  return playbackAdUrlMarkers.any(url.toLowerCase().contains);
}

/// 从任意文本里扫出媒体地址（兜底用）
List<String> scanMedia(String text) {
  final out = <String>[];
  for (final m in _mediaRe.allMatches(text)) {
    final u = m.group(0)!;
    if (!_isNoise(u)) out.add(u);
  }
  return out;
}

/// 【对齐 Kazumi `utils/media.dart` 的 decodeVideoSource】
///
/// legacy（api=1）源的播放页里挂一个 `<iframe src="播放器页?url=真实地址">`，
/// 真实 m3u8/mp4 就藏在 **iframe 地址的 query 参数**里（URL 编码过）。
/// 例：AGE 的 `https://xxx/play/?url=https%3A%2F%2F...%2Findex.m3u8`。
///
/// 规则：URL decode 后逐个检查 query 参数值，命中 `.m3u8`/`.mp4` 即取出；
/// 没有命中则原样返回（调用方据此判断是否解出了东西）。
String decodeVideoSource(String iframeUrl) {
  final address = Uri.tryParse(iframeUrl);
  if (address != null && mediaTypeForPath(address) != null) return iframeUrl;
  final decoded = Uri.decodeFull(iframeUrl);
  final re = RegExp(
    r'(https?://.*?\.m3u8)|(https?://.*?\.mp4)',
    caseSensitive: false,
  );
  Uri? uri;
  try {
    uri = Uri.parse(decoded);
  } catch (_) {
    return iframeUrl;
  }
  var matched = iframeUrl;
  uri.queryParameters.forEach((_, value) {
    if (re.hasMatch(value)) matched = value;
  });
  return Uri.encodeFull(matched);
}

/// 判断某 URL 的 query 参数里是否藏有直链（decodeVideoSource 是否会有产出）
bool hasNestedVideoSource(String url) => decodeVideoSource(url) != url;

bool mediaUrlIsFresh(int? expiresAtMs, [int? now]) =>
    expiresAtMs == null ||
    (now ?? DateTime.now().millisecondsSinceEpoch) + 1500 < expiresAtMs;

bool isMoonciPlaybackPage(String url) =>
    const {'moonci.com', 'www.moonci.com'}.contains(Uri.tryParse(url)?.host);

bool isIosDirectPlaybackPage(String url) =>
    isMoonciPlaybackPage(url) || isSefunEpisode(url) ||
    isXfdmPlayPage(url) || isGiriPlayerPage(url);

bool isLmmEpisodePage(String url) {
  final page = Uri.tryParse(url);
  return page?.scheme == 'https' &&
      const {'www.lmm21.com', 'lmm21.com'}.contains(page?.host) &&
      RegExp(r'^/play/\d+_\d+_\d+\.html$').hasMatch(page?.path ?? '');
}

bool keepsMediaUrl(KazumiRule rule) =>
    rule.usesApiChapter ||
    const {'7sefun', 'girigirilove', 'xfdm', 'xfdmnext'}.contains(rule.name.toLowerCase());

bool isDirectVideoSource(String name) =>
    const {'moonci', 'moonic', 'xfdmnext', 'xfdm'}.contains(name.toLowerCase());

/// MoonCI sometimes returns HTTP 400 from its wrapper while its declared
/// same-episode player is available. Never take the 'next' parameter.
String? moonciDeclaredEpisode(String? wrapper) {
  if (wrapper == null || !isMoonciPlaybackPage(wrapper)) return null;
  final uri = Uri.parse(wrapper);
  if (uri.scheme != 'https' || uri.port != 443 || uri.userInfo.isNotEmpty ||
      !const {'/player', '/player/'}.contains(uri.path)) {
    return null;
  }
  final target = uri.queryParameters['url'];
  if (target == null || !isXfdmPlayPage(target)) return null;
  final page = Uri.parse(target);
  if (page.scheme != 'https' || page.port != 443) return null;
  return target;
}

const hlsMediaType = 'application/x-mpegURL';

String? mediaTypeForPath(Uri url) => switch (url.path.toLowerCase().split('.').last) {
  'm3u8' => hlsMediaType,
  'mp4' || 'm4v' => 'video/mp4',
  'mov' => 'video/quicktime',
  'webm' => 'video/webm',
  'mkv' => 'video/x-matroska',
  'flv' => 'video/x-flv',
  _ => null,
};

String? mediaTypeForUrl(String url, {String? type}) {
  final mime = type?.split(';').first.trim().toLowerCase();
  if (mime?.contains('mpegurl') == true) return hlsMediaType;
  final uri = Uri.tryParse(url);
  final pathType = uri == null ? null : mediaTypeForPath(uri);
  if (pathType == hlsMediaType) return pathType;
  if (mime?.startsWith('video/') == true && mime != 'video/mp4') return mime;
  if (pathType != null) return pathType;
  if (mime == 'video/mp4') return mime;

  // Older player URLs can carry the playlist address as a query parameter.
  final lower = url.toLowerCase();
  if (lower.contains('.m3u8') ||
      lower.contains('mime=m3u8') ||
      lower.contains('format=m3u8')) {
    return hlsMediaType;
  }
  return null;
}

bool isProgressiveMp4Type(String? type) =>
    const {'video/mp4', 'video/x-m4v', 'video/quicktime'}.contains(type);

/// Media paths and signed query values can both contain an extra escape layer
/// or unescaped UTF-8 path segments (e.g. Cloudflare R2 rejects raw non-ASCII
/// request lines with HTTP 400).
String normalizeMediaUrl(String url) {
  if (!url.startsWith('http')) return url;
  final fixed = url.replaceAllMapped(RegExp(r'%25[0-9A-Fa-f]{2}'),
    (match) => '%${match[0]!.substring(3)}');
  final parsed = Uri.tryParse(fixed);
  if (parsed == null) return url;
  final needsAscii = fixed.codeUnits.any((c) => c > 0x7E || c <= 0x20);
  return needsAscii ? parsed.toString() : fixed;
}



// ───────────────────────── 策略 1：纯 HTTP ─────────────────────────

/// 纯 HTTP 解析：适合把直链写死在页面里的源。
///
/// 【最重要的解析路径】苹果 CMS（MacCMS）系站点，播放页里有：
///
/// ```html
/// <script>var player_aaaa={"flag":"play","encrypt":0,"url":"https://.../index.m3u8",
///                          "url_next":"...","from":"dyttm3u8","id":"12271","sid":3,"nid":1}</script>
/// ```
///
/// `url` 就是**明文 m3u8**。这类源（实测：9ciyuan / FQDM / MXdm / akun…）
/// 完全不需要 WebView —— 直接正则抓 JSON 即可，最快最稳。
class DirectHttpResolver {
  DirectHttpResolver([http.Client? client]) : _c = client ?? http.Client();

  final http.Client _c;

  Future<bool> _hasMp4Header(ResolvedStream stream) async {
    final abort = Completer<void>();
    try {
      Future<bool> read() async {
        final request = http.AbortableRequest(
          'GET', Uri.parse(stream.url), abortTrigger: abort.future,
        )..headers.addAll(stream.headers);
        request.headers['Range'] = 'bytes=0-63';
        final response = await _c.send(request);
        if (response.statusCode != 200 && response.statusCode != 206) return false;
        final head = <int>[];
        await for (final bytes in response.stream) {
          head.addAll(bytes.take(8 - head.length));
          if (head.length == 8) return ascii.decode(head.sublist(4)) == 'ftyp';
        }
        return false;
      }
      return await read().timeout(const Duration(seconds: 2));
    } catch (_) {
      return false;
    } finally {
      abort.complete();
    }
  }

  Future<String> _loadIosPlayerPage(
    String url,
    String referer, {
    required Duration timeout,
    String cookie = '',
  }) async {
    final abort = Completer<void>();
    final sessionCookie =
        cookie.isEmpty ? gateCookieFor?.call(url) ?? '' : cookie;
    final request = http.AbortableRequest(
      'GET',
      Uri.parse(url),
      abortTrigger: abort.future,
    )..headers.addAll({
        'User-Agent': _uaDesktop,
        'Accept-Language': 'zh-CN,zh;q=0.9',
        if (referer.isNotEmpty) 'Referer': referer,
        if (sessionCookie.isNotEmpty) 'Cookie': sessionCookie,
      });
    try {
      final response = await _c
          .send(request)
          .then(http.Response.fromStream)
          .timeout(timeout);
      if (response.statusCode != 200) return '';
      return utf8.decode(response.bodyBytes, allowMalformed: true);
    } finally {
      abort.complete();
    }
  }

  /// Extract direct media URL from MuteFun's inline `window.MXPRO_DPLAYER_CONFIG`.
  static String? parseMuteFunDplayerUrl(String html, String pageUrl) {
    final cfg = RegExp(
      r'''MXPRO_DPLAYER_CONFIG\s*=\s*\{(.*?)\}''',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(html);
    if (cfg == null) return null;
    final src = RegExp(
      r'''["']?source["']?\s*:\s*"((?:\\.|[^"\\])+)"''',
      caseSensitive: false,
    ).firstMatch(cfg.group(1)!);
    if (src == null) return null;
    String decoded;
    try {
      decoded = jsonDecode('"${src.group(1)!}"') as String;
    } catch (_) {
      decoded = src.group(1)!.replaceAll(r'\/', '/');
    }
    decoded = decoded.trim();
    if (decoded.isEmpty) return null;
    final resolved = decoded.startsWith('//')
        ? 'https:$decoded'
        : (decoded.startsWith('http://') || decoded.startsWith('https://'))
            ? decoded
            : Uri.tryParse(pageUrl)?.resolve(decoded).toString() ?? '';
    final normalized = normalizeMediaUrl(resolved);
    final uri = Uri.tryParse(normalized);
    if (uri == null ||
        !const {'http', 'https'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return null;
    }
    return normalized;
  }

  /// Fast HTTP resolve for MuteFun play pages before falling back to WebView.
  Future<ResolvedStream?> tryResolveMuteFun(
    String episodeUrl,
    String referer, {
    String cookie = '',
  }) async {
    final html = await _loadIosPlayerPage(
      episodeUrl,
      referer,
      timeout: const Duration(seconds: 7),
      cookie: cookie,
    );
    if (html.isEmpty) return null;
    final url = parseMuteFunDplayerUrl(html, episodeUrl);
    if (url == null || url.isEmpty) return null;
    final type = mediaTypeForUrl(url) ?? 'video/mp4';
    if (looksLikeAdUrl(url, type: type)) return null;
    return ResolvedStream(
      url: url,
      type: type,
      headers: {
        if (referer.isNotEmpty) 'Referer': referer,
        'User-Agent': _uaDesktop,
      },
      via: 'MuteFun 播放配置',
      manualPageUrl: episodeUrl,
    );
  }

  /// 从 HTML 里抓 `player_aaaa` / `player_xxx` 之类的播放器配置 JSON。
  /// 返回其中的直链（可能为 null）。
  static Map<String, dynamic>? extractPlayerConfig(String html) {
    // 变量名可能是 player_aaaa / player_bbb / player_1 …，统一抓
    final re = RegExp(
      r'''player_\w+\s*=\s*(\{.*?\})\s*(?:;|</script>|\n)''',
      caseSensitive: false,
      dotAll: true,
    );
    final m = re.firstMatch(html);
    if (m == null) return null;
    var raw = m.group(1)!;
    // JS 对象不是严格 JSON：单引号、转义斜杠、尾逗号都可能出现
    raw = raw.replaceAll(r'\/', '/');
    raw = raw.replaceAll("'", '"');
    raw = raw.replaceAll(RegExp(r',\s*([}\]])'), r'$1');
    try {
      final j = jsonDecode(raw);
      if (j is Map) return j.cast<String, dynamic>();
    } catch (_) {}
    // 退一步：只抠 url 字段
    final um = RegExp(r'''"?url"?\s*:\s*["']([^"']+)["']''').firstMatch(raw);
    if (um != null) return {'url': um.group(1)!.replaceAll(r'\/', '/')};
    return null;
  }

  /// 从任意 HTML 里找 `var Vurl = '...'` 这类变量（jx 播放器用，HTML 里通常是空串）
  static String? extractVurl(String html) {
    final m = RegExp(
      r'''(?:var\s+)?(?:Vurl|vurl|videoUrl)\s*=\s*["']([^"']{8,})["']''',
      caseSensitive: false,
    ).firstMatch(html);
    return m?.group(1);
  }

  /// 【实测新增】解码 `player_aaaa.url` 里被加密/编码过的真实地址。
  ///
  /// 实测案例（anime7，`anime7.top`）：
  ///   `player_aaaa.url` = `JTY4JTc0JTc0JTcwJTcz...`
  ///   ① 它是 **base64** → 解出 `%68%74%74%70%73%3A%2F%2F...`
  ///   ② 再 **percent-decode** → `https://vip.dytt-cinema.com/.../index.m3u8`
  ///
  /// 如果不做这一步，anime7 会被误判成「需要 WebView」，白白多一层解析；
  /// 解码后它是纯 HTTP 直链，可以直接播（快且稳）。
  ///
  /// 另有部分源用普通 `escape()`/`encodeURIComponent`（`%68%74...` 直接可见），
  /// 所以这里把「base64 → 百分号解码」做成最多 3 轮的幂等循环。
  static String decodePlayerUrl(String raw) {
    var v = raw.trim();
    if (v.isEmpty) return v;

    for (var round = 0; round < 3; round++) {
      // ① 看起来是 base64 就先解 base64
      if (RegExp(r'^[A-Za-z0-9+/]{16,}={0,2}$').hasMatch(v) &&
          !v.startsWith('http')) {
        try {
          final bytes = base64.decode(base64.normalize(v));
          final decoded = utf8.decode(bytes, allowMalformed: true);
          if (decoded != v && decoded.isNotEmpty) {
            v = decoded;
            continue;
          }
        } catch (_) {
          // 不是合法 base64，继续往下走
        }
      }
      // ② 百分号编码（%68%74%74%70...）
      if (v.contains('%')) {
        try {
          final d = Uri.decodeFull(v);
          if (d != v) {
            v = d;
            continue;
          }
        } catch (_) {
          try {
            final d = Uri.decodeComponent(v);
            if (d != v) {
              v = d;
              continue;
            }
          } catch (_) {}
        }
      }
      break; // 没有可再解的了
    }
    return v;
  }

  /// 判断 URL 是否像媒体流（而非 HTML 播放页）。
  ///
  /// 【实测依据】苹果CMS 的 `player_aaaa.url` 有两种形态：
  ///   A. 直链：`https://cdn…/index.m3u8?hash=…`（可直接播）
  ///   B. 二级播放页：`https://www.lmm85.com/play/6067_1_1.html`（HTML，必须再处理）
  /// 旧代码不区分，B 会被当 video/mp4 交给播放器导致初始化必败。
  static bool looksLikeMedia(String u) {
    return RegExp(r'\.(m3u8|mp4|flv|m4s|ts)(?:[?#]|$)', caseSensitive: false)
        .hasMatch(u);
  }

  /// 抓取「二级播放页」并尝试扫出直链（只下钻一层，防死循环）。
  ///
  /// 返回 null 表示该页面也没有明文直链（典型：jx 云播 iframe，需 WebView）。
  Future<ResolvedStream?> _scanNestedPlayer(
    String pageUrl,
    String referer, {
    Future<String>? pageHtml,
  }) async {
    try {
      final html = await (pageHtml ?? gateAwareGet(pageUrl, (headers) async {
        final res = await _c
            .get(Uri.parse(pageUrl), headers: headers)
            .timeout(const Duration(seconds: 12));
        return utf8.decode(res.bodyBytes, allowMalformed: true);
      }, {
        'User-Agent': _uaDesktop,
        'Accept-Language': 'zh-CN,zh;q=0.9',
        if (referer.isNotEmpty) 'Referer': referer,
      }));

      // 二级页自己也可能带 player_aaaa 配置（如 lmm85：from=vxdev，url 为 token）
      final cfg = extractPlayerConfig(html);
      if (cfg != null) {
        final u2 = decodePlayerUrl((cfg['url'] ?? '').toString());
        if (u2.startsWith('http') && looksLikeMedia(u2) && !_isNoise(u2)) {
          return ResolvedStream(
            url: u2,
            type: mediaTypeForUrl(u2) ?? 'video/mp4',
            headers: _headersFor(u2, referer),
            via: '二级播放页配置',
          );
        }
      }

      // 页面里直接写了媒体地址
      final hits = scanMedia(html)
          .where((u) =>
              !u.contains('jx.') && !u.contains('/player') && !u.contains('_guard'))
          .toList();
      if (hits.isNotEmpty) {
        return ResolvedStream(
          url: hits.first,
          type: mediaTypeForUrl(hits.first) ?? 'video/mp4',
          headers: _headersFor(hits.first, referer),
          via: '二级播放页直链',
        );
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// 从播放页配置里推导出 jx 云播放器的 iframe 地址。
  ///
  /// **实测证据**（2026-10，直接抓 `/static/player/<from>.js` 得到）：
  /// ```js
  /// // yunjie.js（gugu3）
  /// MacPlayer.Html = '<iframe src="https://player.gugu3.com/?url='
  ///     + MacPlayer.PlayUrl + '&next=..."></iframe>';
  ///
  /// // xigua.js（ant/蚂蚁）
  /// MacPlayer.Html = '<iframe src="https://vip.sp-flv.com:8443?url='
  ///     + MacPlayer.PlayUrl + '"></iframe>';
  /// ```
  ///
  /// 也就是说：`PlayUrl` 就是 `player_aaaa.url` 里的那串 token，
  /// 拼进播放器的 `?url=` 参数即可得到一个**能直接跑 JS 解析**的页面。
  ///
  /// 返回 null 表示这不是一个可识别的 jx 源。
  static String? buildJxPlayerUrl(Map<String, dynamic> cfg, String pageUrl) {
    final from = (cfg['from'] ?? '').toString().trim().toLowerCase();
    final token = (cfg['url'] ?? '').toString().trim();
    if (from.isEmpty || token.isEmpty) return null;
    // 已经是正常 http 地址的（苹果CMS 直链）不走这里
    if (token.startsWith('http')) return null;
    // 已知 jx 播放器模板（键为 player_aaaa.from 的值）
    const templates = <String, String>{
      'yunjie': 'https://player.gugu3.com/?url={token}',
      'xigua': 'https://vip.sp-flv.com:8443?url={token}',
    };
    final tpl = templates[from];
    if (tpl == null) return null;
    return tpl.replaceAll('{token}', token);
  }

  static String? lmmPlayerUrl(String html, String page) {
    if (!isLmmEpisodePage(page)) return null;
    final config = extractPlayerConfig(html);
    final token = config?['url'];
    if (config?['from'] != 'vxdev' || config?['encrypt'] != 0 ||
        token is! String ||
        !RegExp(r'^\d+_[a-zA-Z0-9_-]{6,128}$').hasMatch(token)) {
      return null;
    }
    return Uri.https('yun.92cj.com', '/yunbox/', {
      'type': 'vxdev',
      'vid': token,
      'referer': page,
    }).toString();
  }

  /// 返回 null 表示这个源用不了纯 HTTP，需要走 WebView
  /// 桌面 UA 拿到空壳（<1KB）时，换**手机 UA** 再抓一次。
  ///
  /// 实测 7sefun：同样的播放页，桌面 UA 返回 0 字节（反爬），
  /// 手机 UA 返回 31KB 正常 HTML —— 只差一个 UA，解析结果天壤之别。
  Future<String> _fetchWithUaFallback(String pageUrl, Map<String, String> headers) async {
    Future<String> once(String ua) async {
      final res = await _c
          .get(Uri.parse(pageUrl), headers: {...headers, 'User-Agent': ua})
          .timeout(const Duration(seconds: 12));
      return utf8.decode(res.bodyBytes, allowMalformed: true);
    }

    var html = await once(_uaDesktop);
    if (html.length >= 1024) return html;
    try {
      final mobile = await once(_uaMobile);
      if (mobile.length > html.length) {
        kLog('[Resolver] 桌面 UA 只拿到 ${html.length}B，手机 UA 拿到 ${mobile.length}B');
        html = mobile;
      }
    } catch (_) {}
    return html;
  }

  Future<ResolvedStream?> tryResolve(
    String pageUrl,
    String referer, {
    String cookie = '',
    bool noWwwRetried = false,
    Future<String>? pageHtml,
  }) async {
    try {
      final html = await (pageHtml ?? gateAwareGet(pageUrl, (headers) {
        return _fetchWithUaFallback(pageUrl, headers);
      }, {
        'User-Agent': _uaDesktop,
        'Accept-Language': 'zh-CN,zh;q=0.9',
        if (referer.isNotEmpty) 'Referer': referer,
      }));

      // ① 【最优先】苹果CMS 的 player_aaaa JSON —— 覆盖面最广、最可靠
      final cfg = extractPlayerConfig(html);
      if (cfg != null) {
        final rawUrl = (cfg['url'] ?? '').toString();
        // 【实测修复】有些源把真实地址做了 base64 / 百分号编码，
        // 必须先解码再判断（否则 anime7 这类源会被误判成需 WebView）。
        final u = decodePlayerUrl(rawUrl);
        if (u.startsWith('http') && !_isNoise(u)) {
          final enc = cfg['encrypt'];
          final isEnc = enc == 1 || enc == '1' || enc == true;
          if (looksLikeMedia(u)) {
            return ResolvedStream(
              url: u,
              type: mediaTypeForUrl(u) ?? 'video/mp4',
              headers: _headersFor(u, referer),
              via: isEnc
                  ? '播放页配置（加密流，播放器自动解密）'
                  : '播放页配置',
            );
          }
          // 【实测新增 · 2026-10-12】解码出来的不是媒体地址而是**二级播放页**
          // （实测：7sefun 的 encrypt=2 解出 https://www.lmm85.com/play/xxx.html）。
          // 旧逻辑把它当 video/mp4 直接交给播放器 → 必初始化失败。
          // 正确做法：抓一次这个二级页扫直链；扫不到就把它作为
          // jx 链入口（manualPageUrl），交给 WebView 或兜底页。
          if (pageHtml == null) {
            final nested = await _scanNestedPlayer(u, referer);
            if (nested != null) return nested;
          }
          return ResolvedStream(
            url: '',
            headers: _headersFor(u, referer),
            via: 'jx 云播（需 WebView 跑 JS）',
            manualPageUrl: u,
          );
        }

        // 【实测新增】jx 云播源：url 是一个不透明 token，真实地址由
        //   `/static/player/<from>.js` 拼成**第三方播放器 iframe** 里的 JS 取回。
        //   实测（2026-10）：
        //     gugu3  from=yunjie → https://player.gugu3.com/?url=<token>
        //     ant    from=xigua  → https://vip.sp-flv.com:8443?url=<token>
        //   这类源**必须**跑 JS，所以返回一个带 jxPlayerUrl 的结果，
        //   让 WebView 直接打开这个播放器地址（比加载整页更快、更稳）。
        final jx = buildJxPlayerUrl(cfg, pageUrl);
        if (jx != null) {
          return ResolvedStream(
            url: '',
            headers: _headersFor(jx, referer),
            via: 'jx 云播（需 WebView 跑 JS）',
            manualPageUrl: jx,
          );
        }
        // 有配置但 url 为空 → 是 jx 类，需要 WebView
      }

      // ② 页面里有没有明的 m3u8/mp4
      final direct = scanMedia(html);
      // 排除 jx 播放器自身地址（那不是视频）与已知噪声
      final filtered = direct
          .where((u) =>
              !u.contains('jx.') &&
              !u.contains('/player') &&
              !u.contains('_guard'))
          .toList();
      if (filtered.isNotEmpty) {
        return ResolvedStream(
          url: filtered.first,
          type: mediaTypeForUrl(filtered.first) ?? 'video/mp4',
          headers: _headersFor(filtered.first, referer),
          via: '页面内直链',
        );
      }

      // ③ 兜底：Vurl 变量（jx 播放器为空串时说明要跑 JS）
      final v = extractVurl(html);
      if (v != null && v.isNotEmpty && !_isNoise(v)) {
        return ResolvedStream(
          url: v,
          type: mediaTypeForUrl(v) ?? 'video/mp4',
          headers: _headersFor(v, referer),
          via: '页面变量',
        );
      }
      return null;
    } catch (e) {
      kLog('[Resolver] 纯HTTP解析失败: $e');
      // 【v2.1.18】有的源把 www 子域打挂了（实测 sorani 的 www 恒 502）：
      // 失败且主机带 www 时，去掉 www 重试一次。
      if (pageHtml == null && !noWwwRetried) {
        final u = Uri.tryParse(pageUrl);
        if (u != null && u.host.startsWith('www.')) {
          final alt = u.replace(host: u.host.substring(4)).toString();
          kLog('[Resolver] 去 www 重试: $alt');
          return tryResolve(alt, referer, cookie: cookie, noWwwRetried: true);
        }
      }
      return null;
    }
  }

  /// MoonCI's X_1 config identifies a video to its own player.
  static String? moonciPlayerUrl(String html, String pageUrl) {
    final page = Uri.tryParse(pageUrl);
    if (page == null ||
        !const {'moonci.com', 'www.moonci.com'}.contains(page.host)) return null;
    final frames = RegExp(r"""<iframe\b[^>]*\bsrc\s*=\s*["']([^"']+)["']""",
        caseSensitive: false);
    for (final frame in frames.allMatches(html)) {
      final src = Uri.tryParse(frame[1]!);
      if (src == null) continue;
      final player = page.resolveUri(src);
      if (player.origin == page.origin &&
          (player.path == '/player/' || player.path == '/player') &&
          player.queryParameters.containsKey('url')) return player.toString();
    }
    final config = extractPlayerConfig(html);
    if (config?['from']?.toString().toUpperCase() != 'X_1') return null;
    final media = decodePlayerUrl(config?['url']?.toString() ?? '');
    final uri = Uri.tryParse(media);
    if (uri == null || !isXfdmPlayPage(media)) return null;
    final next = decodePlayerUrl(config?['url_next']?.toString() ?? '');
    final nextUri = Uri.tryParse(next);
    final nextPage = nextUri == null || next.isEmpty
        ? null : page.resolveUri(nextUri);
    return page.replace(
      path: '/player/',
      queryParameters: {
        'url': media,
        if (nextPage != null && nextPage.origin == page.origin)
          'next': nextPage.toString(),
      },
    ).toString();
  }

  /// 从播放页里找出 iframe 播放器地址（下一步交给 WebView）
  Future<String?> findPlayerIframe(
    String pageUrl,
    String referer, {
    String cookie = '',
    Future<String>? pageHtml,
  }) async {
    try {
      final html = await (pageHtml ?? gateAwareGet(pageUrl, (headers) {
        return _fetchWithUaFallback(pageUrl, headers);
      }, {
        'User-Agent': _uaDesktop,
        if (referer.isNotEmpty) 'Referer': referer,
        // 【v1.8.0】规则里带了站点 Cookie（人机验证通过后）就随播放页请求发送
        if (cookie.isNotEmpty) 'Cookie': cookie,
      }));

      // ① 页面里真的写了 <iframe src=...>（部分源是静态的）
      //
      // 【v1.8.0 实测修复】不能无脑取「第一个 iframe」：ezdmw 播放页的第一个
      // iframe 是**评论区**（/comment/?comment_index=…），取到它必然解析超时。
      // 现在改成打分：命中播放器特征（player / danmuku / video / play / m3u8）
      // 加分，命中干扰项（comment / 广告 / ad / 统计）直接跳过，取最高分那个。
      final iframes = RegExp(r'<iframe[^>]*\bsrc\s*=\s*"([^"]+)"', caseSensitive: false)
          .allMatches(html)
          .map((x) => x.group(1)!.trim())
          .where((u) => u.isNotEmpty)
          .toList();
      String? best;
      var bestScore = -1;
      for (final u in iframes) {
        final lower = u.toLowerCase();
        if (lower.contains('comment') ||
            lower.contains('/ad') ||
            lower.contains('advert') ||
            lower.contains('stat') ||
            lower.contains('hm.baidu')) {
          continue;
        }
        var score = 0;
        for (final k in <String>['player', 'danmuku', 'danmu', 'video', 'play', 'm3u8']) {
          if (lower.contains(k)) score += 10;
        }
        if (score > bestScore) {
          bestScore = score;
          best = u;
        }
      }
      if (best != null) return absolutize(best, pageUrl);

      // ② 【实测新增】jx 云播源：HTML 里**没有** iframe 标签，
      //    播放器 iframe 是由 `/static/player/<from>.js` 在运行时 document.write 出来的。
      //    我们已经能直接推导出那个地址（见 buildJxPlayerUrl），所以在这里补上，
      //    让上层拿到「真正的播放器页」用于兜底展示 / 或作为 WebView 备选目标。
      final cfg = extractPlayerConfig(html);
      if (cfg != null) {
        final jx = buildJxPlayerUrl(cfg, pageUrl);
        if (jx != null) return jx;
      }

      // ③ 【v1.8.0 实测新增】播放器地址由 JS 拼装、静态 HTML 里没有 iframe
      //    标签（ezdmw 就是：地址藏在 JS 里的 player.ezdmw.com/danmuku/?nk=…）。
      //    直接从页面文本里找「像播放器」的绝对地址。
      // 注意：Dart 原始字符串里无法转义引号，这里用「先取宽匹配、再剔除
      // 含引号的候选」代替正则字符类里写引号。
      final urls = RegExp(r'https?://[^\s<>\\]{10,300}')
          .allMatches(html)
          .map((x) => x.group(0)!)
          .where((u) => !u.contains('"') && !u.contains("'"))
          .toList();
      String? bestUrl;
      var bestUrlScore = 0;
      for (final u in urls) {
        final low = u.toLowerCase();
        if (low.contains('comment') || low.contains('baidu') || low.contains('google')) {
          continue;
        }
        var sc = 0;
        if (low.contains('.m3u8')) sc += 100;
        if (low.contains('player.')) sc += 40;
        if (low.contains('/danmuku/') || low.contains('danmu')) sc += 30;
        if (low.contains('/play') || low.contains('video')) sc += 10;
        if (sc > bestUrlScore) {
          bestUrlScore = sc;
          bestUrl = u;
        }
      }
      if (bestUrl != null) {
        kLog('[Resolver] 页面文本里找到播放器地址: $bestUrl');
        return bestUrl;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// jx「云播放器」类 iframe 页（`.../m3u8/?url=age_xxx`）把直链**明文**写在
  /// HTML 里：`var Vurl = 'https://vip.ffzy-plays.com/..../index.m3u8';`
  ///
  /// 也就是说这类"看起来要跑 JS"的源，纯 HTTP 取一次就能拿到 m3u8 ——
  /// 本轮 AGE 就是靠这个从"解析失败"变成秒开。
  Future<String?> m3u8FromIframePage(String iframeUrl, String referer) async {
    try {
      final html = await gateAwareGet(iframeUrl, (headers) {
        return _fetchWithUaFallback(iframeUrl, headers);
      }, {
        'User-Agent': _uaDesktop,
        if (referer.isNotEmpty) 'Referer': referer,
      });
      final m = RegExp(r"""Vurl["']?\s*[:=]\s*["']([^"']+)["']""").firstMatch(html);
      final u = m?.group(1)?.trim();
      if (u != null && mediaTypeForUrl(u) == hlsMediaType) return u;
      // MP4 search parameters may mention a playlist.
      for (final media in scanMedia(html)) {
        if (mediaTypeForUrl(media) == hlsMediaType) return media;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// 【对齐 Kazumi legacy 解析器】
  ///
  /// api=1 / useLegacyParser 的源（典型：AGE）：播放页 HTML 里挂一个
  /// `<iframe src="...?url=真实m3u8">`，直链藏在 iframe 地址的 query 参数里。
  /// 这条路**纯 HTTP 就能走通**（不需要跑 JS），Windows 同样适用。
  ///
  /// 返回 null 表示 iframe 地址里没有明文直链（真实地址由 JS 运行时取回，
  /// 得交给 WebView/Edge CDP 的 legacy 模式）。
  Future<ResolvedStream?> tryLegacyResolve(String pageUrl, String referer, {String cookie = ''}) async {
    try {
      final html = await gateAwareGet(pageUrl, (headers) async {
        final res = await _c
            .get(Uri.parse(pageUrl), headers: headers)
            .timeout(const Duration(seconds: 12));
        return utf8.decode(res.bodyBytes, allowMalformed: true);
      }, {
        'User-Agent': _uaDesktop,
        'Accept-Language': 'zh-CN,zh;q=0.9',
        if (referer.isNotEmpty) 'Referer': referer,
      });

      // ① 所有静态 iframe 的 src 都试一遍 decodeVideoSource
      final iframes = RegExp(
        r'<iframe[^>]*\bsrc\s*=\s*"([^"]+)"',
        caseSensitive: false,
      ).allMatches(html);
      for (final m in iframes) {
        final src = absolutize(m.group(1)!.trim(), pageUrl);
        final decoded = decodeVideoSource(src);
        if (decoded != src && looksLikeMedia(decoded) && !_isNoise(decoded)) {
          return ResolvedStream(
            url: decoded,
            type: mediaTypeForUrl(decoded) ?? 'video/mp4',
            headers: _headersFor(decoded, referer),
            via: 'legacy iframe 直链',
          );
        }
      }

      // ② 【实测】部分 legacy 源把 iframe 地址写在 JS 变量里
      //    （document.write / 动态插入），HTML 标签里抓不到。
      final jsIfs = RegExp(
        r'''(?:iframe|player|play)[\w$]*\s*[=:]\s*["']([^"']*(?:\?|&)url=[^"']+)["']''',
        caseSensitive: false,
      ).allMatches(html);
      for (final m in jsIfs) {
        final src = absolutize(m.group(1)!.trim(), pageUrl);
        final decoded = decodeVideoSource(src);
        if (decoded != src && looksLikeMedia(decoded) && !_isNoise(decoded)) {
          return ResolvedStream(
            url: decoded,
            type: mediaTypeForUrl(decoded) ?? 'video/mp4',
            headers: _headersFor(decoded, referer),
            via: 'legacy JS 变量直链',
          );
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Map<String, String> _headersFor(String url, String referer) {
    final h = <String, String>{'User-Agent': _uaDesktop};
    if (referer.isNotEmpty) h['Referer'] = referer;
    return h;
  }
}

// ───────────────────────── 策略 2：WebView ─────────────────────────

/// WebView 解析结果回调
typedef StreamCallback = void Function(ResolvedStream? result, String log);

/// 由界面层提供的 WebView 控制器工厂。
///
/// 之所以要「工厂」而不是直接给实例：Android 的 WebView 必须挂进 Widget 树
/// 才持有真实平台 view；每次解析都要一个新的控制器，所以传函数。
/// 返回类型用 `dynamic` 是为了让本文件不依赖任何 WebView 插件
/// （Windows 构建时不引入 webview_flutter，避免原生依赖）。
typedef WebViewControllerFactory = dynamic Function();

/// WebView 解析器抽象。
///
/// 之所以抽出来，是因为不同平台实现不同：
///  - Android：webview_flutter（系统 WebView）
///  - Windows：flutter_inappwebview（WebView2）
/// 解析逻辑一致：加载目标页 → 监听网络请求 → 抓到媒体地址就回调。
abstract class WebViewResolver {
  /// 是否可用（平台支持 + 依赖就绪）
  bool get available;

  /// 加载 [url]，等最多 [timeout]；抓到媒体地址即完成。
  /// [legacy] 为真时走 Kazumi legacy 模式：盯 iframe 的 src 并做
  /// [decodeVideoSource] 解包（api=1 的源，如 AGE）；否则盯
  /// XHR/fetch 的 `#EXTM3U` 内容与 `<video>` 标签。
  Future<ResolvedStream> resolve(
    String url, {
    String referer = '',
    bool legacy = false,
    Duration timeout = const Duration(seconds: 25),
  });
}

/// 当平台没有 WebView 时的占位实现，直接抛可读错误
class UnsupportedWebViewResolver implements WebViewResolver {
  final String reason;
  const UnsupportedWebViewResolver(this.reason);
  @override
  bool get available => false;
  @override
  Future<ResolvedStream> resolve(String url,
      {String referer = '',
      bool legacy = false,
      Duration timeout = const Duration(seconds: 25)}) async {
    throw ResolveException('当前平台没有可用的 WebView 解析器', detail: reason);
  }
}

// ───────────────────────── 统一入口 ─────────────────────────

/// 解析任意一集的真实播放地址。
///
/// 流程：纯 HTTP 试一次 → 不行就找播放器 iframe → WebView 解析。
///
/// 关键保证：**绝不返回空**。全部解析失败时，返回一个 `isEmpty == true`
/// 但带 `manualPageUrl` 的结果，UI 据此提示用户「用浏览器打开」，
/// 从而彻底避免「点了完全没反应 / 完全看不了」。
class PlayResolver {
  /// 【v2.2.0】从剧集页 URL 里提取「本集编号」，给原生嗅探打分用。
  ///
  /// 站点常见形态（实测）：
  ///   `/play/2742-1-1/`    → 1（线路1-第1集）
  ///   `/episode/01`        → 1
  ///   `/2023/12345-1.html` → 1
  ///   `/vodplay/xxx-2-3/`  → 3（线路2-第3集）
  /// 取「路径里最后一个 1~4 位数字段」，排除年份/分辨率这类明显不是集数的值。
  static String episodeHintOf(String url) {
    try {
      final u = Uri.parse(url);
      final segs = <String>[
        ...u.pathSegments,
        ...u.queryParameters.entries
            .where((e) => e.key.toLowerCase().contains('ep'))
            .map((e) => e.value),
      ];
      final nums = <int>[];
      final re = RegExp(r'(?:^|[^0-9])([0-9]{1,4})(?=[^0-9]|$)');
      for (final s in segs) {
        for (final m in re.allMatches(s)) {
          final v = int.tryParse(m.group(1) ?? '');
          if (v == null) continue;
          if (v > 1900 && v < 2100) continue;      // 年份
          if (v == 720 || v == 1080 || v == 2160) continue; // 分辨率
          nums.add(v);
        }
      }
      if (nums.isEmpty) return '';
      return nums.last.toString();
    } catch (_) {
      return '';
    }
  }

  final DirectHttpResolver _http;
  final WebViewResolver webview;

  PlayResolver({
    required this.webview,
    this.isCancelled,
    this.iosPlayback = false,
    this.onAdRemoval,
    this.sefunPlan,
    http.Client? httpClient,
  }) : _http = DirectHttpResolver(httpClient);

  final bool Function()? isCancelled;
  final bool iosPlayback;
  final void Function(AdRemoval)? onAdRemoval;
  final SefunEpisodePlan? sefunPlan;
  bool get _cancelled => isCancelled?.call() ?? false;

  void _traceRejectedMedia(String via, String page, String media) {
    if (!_cancelled && onAdRemoval != null) {
      final host = Uri.tryParse(media)?.host ?? '';
      if (host.isNotEmpty) onAdRemoval!(AdRemoval(host, const [], 0, rejectedMedia: 1));
    }
    if (!PlaybackProbe.tracingAds) return;
    PlaybackProbe.log(
      'AD_REJECT',
      'via=$via page=${PlaybackProbe.origin(page)} '
      'media=${PlaybackProbe.origin(media)} rule=looksLikeAdUrl',
    );
  }

  /// 按顺序解析候选页。iOS 共用一个超时预算，保留尝试原始播放页的时间。
  Future<ResolvedStream?> _raceWebviewCandidates(
    List<String> candidates, {
    required String referer,
    required bool legacy,
    required Duration timeout,
    required void Function(String adUrl) onAd,
    String? episodePage,
  }) async {
    if (candidates.isEmpty) return null;

    // 【v2.1.12 · 真机教训】候选必须**串行**。
    //
    // androidControllerFactory 返回的是播放页那**同一个** WebView，
    // 两个候选并发会互相抢导航，还可能各自触发一次播放 ——
    // 表现就是「解析不稳定」+「两路声音叠加」。
    // 速度交给原生嗅探（请求层拦截），不靠并发抢时间。
    final watch = Stopwatch()..start();
    ResolveException? pageFailure;
    for (final (index, target) in candidates.indexed) {
      if (_cancelled || !webview.available) break;
      final limited = XfdmPlaybackRateLimit.activeFor(target);
      if (limited != null) throw limited;
      final remaining = timeout - watch.elapsed;
      if (remaining <= Duration.zero) break;
      final sefun = isSefunEpisode(target);
      final plan = sefun && sefunPlan?.primary == target ? sefunPlan : null;
      final xfdm = isXfdmPlayPage(target);
      final giri = isGiriPlayerPage(target);
      final scoped = sefun || xfdm || giri;
      final more = index < candidates.length - 1;
      final budget = !more ? remaining
          : moonciDeclaredEpisode(target) != null ? remaining ~/ 2
          : iosPlayback && isMoonciPlaybackPage(target) ? remaining * 4 ~/ 5
          : remaining * 2 ~/ 3;
      final candidateReferer = episodePage != null && target != episodePage
          ? episodePage : referer;
      kLog('[Resolver] 解析候选 ${Uri.tryParse(target)?.host}');
      Future<ResolvedStream> attempt(Duration limit) async {
        final result = await webview.resolve(
          plan?.selected ?? target, referer: candidateReferer, legacy: legacy && !xfdm, timeout: limit,
        );
        if (scoped && !_cancelled && webview.available &&
            (result.isEmpty || !mediaUrlIsFresh(result.expiresAtMs) ||
             isGiriPlayerPage(result.url))) {
          throw const TransientPlaybackException('暂未取得本集可用的视频地址');
        }
        return result;
      }
      try {
        final started = watch.elapsed;
        ResolvedStream stream;
        try {
          // Share one deadline and one retry between Dart and the native resolver.
          final split = sefun && (!iosPlayback || plan != null) &&
              budget >= const Duration(seconds: 12);
          final firstBudget = !split ? budget
              : plan?.hasBackup == true ? const Duration(seconds: 7)
              : budget * 2 ~/ 3;
          stream = await attempt(firstBudget);
        } on TransientPlaybackException {
          final left = budget - (watch.elapsed - started);
          if (!scoped || _cancelled || !webview.available ||
              left < const Duration(seconds: 3)) {
            rethrow;
          }
          final limitedNow = XfdmPlaybackRateLimit.activeFor(target);
          if (limitedNow != null) throw limitedNow;
          kLog('[Resolver] 临时失败，仅重载当前集一次');
          plan?.retry();
          stream = await attempt(left);
        }
        if (_cancelled) return null;
        if (!stream.isEmpty) {
          if (looksLikeAdUrl(stream.url, type: stream.type)) {
            _traceRejectedMedia('webview', target, stream.url);
            onAd(stream.url);
            continue;
          }
          return stream;
        }
      } on XfdmPlaybackRateLimit {
        rethrow;
      } on SourcePageException catch (e) {
        if (scoped || const {401, 403, 429}.contains(e.statusCode)) rethrow;
        pageFailure = e;
      } on ResolveException catch (e) {
        if (scoped || (iosPlayback && isMoonciPlaybackPage(target))) pageFailure = e;
        kLog('[Resolver] WebView 尝试失败 (${Uri.tryParse(target)?.host}): $e');
      } catch (e) {
        kLog('[Resolver] WebView 尝试失败 (${Uri.tryParse(target)?.host}): $e');
      }
    }
    if (pageFailure != null && !_cancelled) throw pageFailure;
    return null;
  }

  /// Sorani redirects its bare domain to www on mainland connections.
  static const Map<String, String> _hostFixups = {
    'sorani.net': 'www.sorani.net',
  };

  /// 把已知坏主机替换成可用主机（对 URL 与 Referer 都适用）
  static String applyHostFixup(String url) {
    if (url.isEmpty) return url;
    try {
      final u = Uri.parse(url);
      final fixed = _hostFixups[u.host];
      if (fixed == null) return url;
      final out = u.replace(host: fixed).toString();
      if (out != url) {
        kLog('[Resolver] 主机修复: ${u.host} → $fixed');
      }
      return out;
    } catch (_) {
      return url;
    }
  }

  /// 只走 WebView 的解析（给「播放页是 SPA」的源用）。
  ///
  /// 与主流程共用同一把并发闸门与候选逻辑，区别只是**不做纯 HTTP 探测**：
  /// sorani 这类站点的播放页首屏就要 15 秒，HTML 里又没有媒体地址，
  /// HTTP 探测纯属浪费超时预算。
  Future<ResolvedStream?> _webviewOnly(
    KazumiRule rule,
    String episodeUrl,
    String referer, {
    required bool legacy,
    required Duration timeout,
    required bool background,
    String? preferredPlayer,
  }) async {
    if (_cancelled || !webview.available) return null;

    // 【v2.1.19 · 实测结论】SPA 源**不要**先嗅探：
    // sorani 的直链是**短时效签名地址**（实测解析后 20 秒就 403「已经过期」），
    // 嗅探 12 秒基本必然不命中，反而把有效期耗光 → 拿到地址也已过期。
    // 直接进 WebView，把总耗时压到最低。

    final lock = ResolveGate.instance
        .acquire(foreground: !background, wait: const Duration(seconds: 25));
    var held = lock != null;
    if (lock != null) {
      try {
        await lock;
      } catch (_) {
        held = false;
      }
    }
    if (!held) return null;
    ResolvedStream? hit;
    try {
      hit = await _raceWebviewCandidates(
        [if (preferredPlayer != null) preferredPlayer, episodeUrl],
        referer: referer,
        legacy: legacy,
        timeout: timeout,
        episodePage: episodeUrl,
        onAd: (u) => kLog('[Resolver] WebView 命中是广告地址，弃用: $u'),
      );
    } finally {
      ResolveGate.instance.release();
    }
    if (hit == null || hit.isEmpty) return null;
    kLog('[Resolver] WebView（SPA 直入）命中: ${Uri.tryParse(hit.url)?.host}');
    return ResolvedStream(
      url: hit.url,
      type: hit.type,
      expiresAtMs: hit.expiresAtMs,
      urlIsCanonical: hit.urlIsCanonical,
      headers: {
        ...hit.headers,
        if (referer.isNotEmpty && !hit.headers.containsKey('Referer'))
          'Referer': referer,
        // CDN 常按 UA 判定；带手机 UA 与 Referer 一起过防盗链
        if (!hit.headers.containsKey('User-Agent')) 'User-Agent': _uaMobile,
      },
      via: hit.via.isEmpty ? 'WebView 解析' : hit.via,
      manualPageUrl: episodeUrl,
    );
  }

  Future<String?> prepareLmmPlayer(String episodeUrl, KazumiRule rule) async {
    if (_cancelled || rule.name.toLowerCase() != 'lmm' ||
        !isLmmEpisodePage(episodeUrl)) return null;
    final referer = rule.referer.isNotEmpty ? rule.referer : rule.baseURL;
    try {
      final html = await _http._loadIosPlayerPage(
        episodeUrl, referer, cookie: rule.cookie,
        timeout: const Duration(seconds: 2),
      );
      return DirectHttpResolver.lmmPlayerUrl(html, episodeUrl);
    } catch (_) {
      return null;
    }
  }

  Future<ResolvedStream> resolveEpisode({
    required String episodeUrl,
    required KazumiRule rule,
    Duration webviewTimeout = const Duration(seconds: 25),
    /// 【v2.1.12】后台预取专用：跳过原生嗅探（它要占 2.5 秒且会抢带宽）
    bool background = false,
    bool download = false,
    bool refreshDownload = false,
    String? preparedLmmPlayer,
  }) async {
    final raw = await _resolveEpisodeCore(
      episodeUrl: episodeUrl,
      rule: rule,
      webviewTimeout: webviewTimeout,
      background: background,
      download: download,
      refreshDownload: refreshDownload,
      preparedLmmPlayer: preparedLmmPlayer,
    );
    if (_cancelled) return const ResolvedStream(url: '');
    var stream = sanitizeMediaReferer(raw);
    if (!stream.isEmpty && rule.name.toLowerCase() == 'girigirilove' && stream.isHls &&
        mediaTypeForPath(Uri.parse(stream.url)) != hlsMediaType) {
      // Older WebViews may infer HLS from a parameter in an extensionless URL.
      if (await _http._hasMp4Header(stream)) {
        stream = ResolvedStream(
          url: stream.url,
          type: 'video/mp4',
          headers: stream.headers,
          expiresAtMs: stream.expiresAtMs,
      urlIsCanonical: stream.urlIsCanonical,
          via: stream.via,
          manualPageUrl: stream.manualPageUrl,
        );
      }
    }
    if (_cancelled) return const ResolvedStream(url: '');
    if (!stream.isEmpty) {
      rememberPlaybackFormat(rule.name,
          mp4: !stream.isHls &&
              (stream.type.toLowerCase() == 'video/mp4' || isMp4MediaUrl(stream.url)));
    }
    return stream;
  }

  /// 【v2.2.0 · DM84 修复】这些视频 CDN 的防盗链是「禁止带 Referer」而不是「验证 Referer」。
  ///
  /// 实测（curl + 真机）：
  ///   groupvideo.photo.qq.com（DM84 的腾讯群视频 CDN）
  ///     · 不带 Referer → 200 OK, 58MB, video/mp4 ✅
  ///     · 任何 Referer（hhjx.hhplayer.com / dmbus.cc / 空串）→ **404** ❌
  ///
  /// 解析器默认把解析页的 Referer 传给视频地址（对绝大多数 CDN 是对的），
  /// 但对这类「反 Referer」CDN 反而致命 —— mpv 拿到地址后 Failed to open，
  /// 然后触发同源重试 → 又解析 → 又 404 → 死循环。
  /// 这里在返回给播放器之前把 Referer 剥掉。
  static ResolvedStream sanitizeMediaReferer(ResolvedStream s) {
    if (s.isEmpty) return s;
    final host = Uri.tryParse(s.url)?.host.toLowerCase() ?? '';
    if (host.isEmpty) return s;
    const noReferer = [
      'groupvideo.photo.qq.com',
      'video.dispatch.tc.qq.com',
      'ugc.video.qq.com',
    ];
    final hit = noReferer.any((p) => host == p || host.endsWith('.$p'));
    if (!hit) return s;
    final cleaned = <String, String>{
      for (final e in s.headers.entries)
        if (e.key.toLowerCase() != 'referer') e.key: e.value,
    };
    if (cleaned.length == s.headers.length) return s;
    kLog('[Resolver] $host 防盗链=禁带 Referer（实测 404），已剥离，'
        '否则 mpv Failed to open');
    return ResolvedStream(
      url: s.url,
      type: s.type,
      headers: cleaned,
      expiresAtMs: s.expiresAtMs,
    urlIsCanonical: s.urlIsCanonical,
      via: s.via,
      manualPageUrl: s.manualPageUrl,
      adRanges: s.adRanges,
    );
  }

  Future<ResolvedStream> _resolveEpisodeCore({
    required String episodeUrl,
    required KazumiRule rule,
    Duration webviewTimeout = const Duration(seconds: 25),
    bool background = false,
    bool download = false,
    bool refreshDownload = false,
    String? preparedLmmPlayer,
  }) async {
    // Preserve the host serving Sorani's playback page.
    if (_cancelled) return const ResolvedStream(url: '');
    episodeUrl = applyHostFixup(episodeUrl);
    final referer = applyHostFixup(
        rule.referer.isNotEmpty ? rule.referer : rule.baseURL);
    final legacy = !isXfdmPlayPage(episodeUrl) &&
        (rule.useLegacyParser || rule.api == '1');
    final fastPage = iosPlayback || (isDirectVideoSource(rule.name) &&
        (download || (!kIsWeb && Platform.isAndroid)));
    kLog('[Resolver] 解析 ${rule.name} · ${Uri.tryParse(episodeUrl)?.host} (legacy=$legacy)');

    final giri = rule.name.toLowerCase() == 'girigirilove';
    // Old Giri play pages wrap the same public link now returned by the API.
    final giriMedia = giri ? giriEpisodeMp4Url(episodeUrl) : null;
    final directUrl = giriMedia ?? episodeUrl;
    final direct = Uri.tryParse(directUrl);
    if ((rule.usesApiChapter || giriMedia != null || isDirectVideoSource(rule.name)) &&
        direct != null &&
        const {'http', 'https'}.contains(direct.scheme) &&
        direct.host.isNotEmpty && direct.userInfo.isEmpty) {
      final type = mediaTypeForPath(direct);
      if (type != null && !looksLikeAdUrl(directUrl, type: type) &&
          !direct.path.toLowerCase().endsWith('/init.mp4')) {
        return ResolvedStream(
          url: directUrl,
          type: type,
          headers: {
            if (referer.isNotEmpty) 'Referer': referer,
            'User-Agent': rule.userAgent.isNotEmpty ? rule.userAgent : _uaDesktop,
          },
          via: '分集接口直链',
          urlIsCanonical: true,
        );
      }
    }

    // ── ⓪ legacy 源先试纯 HTTP：iframe 地址 query 里常藏明文直链（AGE 实测）──
    if (legacy) {
      try {
        final hit = await _http.tryLegacyResolve(episodeUrl, referer, cookie: rule.cookie);
        if (hit != null && !hit.isEmpty && !refreshDownload) {
          if (looksLikeAdUrl(hit.url, type: hit.type)) {
            _traceRejectedMedia('legacy', episodeUrl, hit.url);
          } else {
            kLog('[Resolver] legacy HTTP 命中: ${hit.url}');
            return hit;
          }
        }
      } catch (e) {
        kLog('[Resolver] legacy HTTP 异常: $e');
      }
    }

    // 【v2.1.18 · 解析提速】API 型 SPA（search/chapter 都走 JSON 接口，
    // 播放页是前端渲染）——播放页 HTML 里**不可能**有媒体地址，
    // 再去抓一次（实测 sorani 一次要 15 秒）纯属浪费，还会把超时全部吃掉。
    // 这类源直接进 WebView。
    // 【v2.1.19 · sorani 提速】分集走 JSON 接口的源（sorani / xfdmnext / milimili …），
    // 播放页是纯前端渲染的 SPA：实测 sorani 一次首字节就要 15 秒，
    // 且 HTML 里**不可能**有媒体地址 —— 再去抓一次白白浪费 15~30 秒，
    // 还会把 WebView 的超时预算吃光。这类源直接进 WebView。
    final apiChapterSpa =
        rule.usesApiChapter && !rule.chapterApiConfig.request.isEmpty;
    final lmm = rule.name.toLowerCase() == 'lmm' && isLmmEpisodePage(episodeUrl);
    final catalogPlayer = const {'ciyuancheng', 'mutefun'}.contains(rule.name.toLowerCase()) &&
        trustedSite(rule.name, Uri.tryParse(episodeUrl)) && Uri.parse(episodeUrl).path.contains('/play/');
    if (rule.name.toLowerCase() == 'mutefun' && catalogPlayer && !refreshDownload) {
      try {
        final directMute = await _http.tryResolveMuteFun(
          episodeUrl,
          referer,
          cookie: rule.cookie,
        );
        if (!_cancelled && directMute != null && !directMute.isEmpty) {
          kLog('[Resolver] MuteFun 直取命中: ${Uri.tryParse(directMute.url)?.host}');
          return directMute;
        }
      } catch (e) {
        kLog('[Resolver] MuteFun 直取异常，回退 WebView: $e');
      }
    }
    if (apiChapterSpa || catalogPlayer || lmm || isXfdmPlayPage(episodeUrl) ||
        (giri && isGiriPlayerPage(episodeUrl)) ||
        (rule.name == '7sefun' && isSefunEpisode(episodeUrl))) {
      kLog('[Resolver] 直接加载当前集播放器');

      final preferredPlayer = lmm && webview.available
          ? preparedLmmPlayer ?? await prepareLmmPlayer(episodeUrl, rule)
          : null;
      final declared = giri && isGiriPlayerPage(episodeUrl)
          ? giriEpisodeMediaUrl(episodeUrl) : null;
      try {
        final hit = await _webviewOnly(rule, episodeUrl, referer,
            legacy: legacy, timeout: webviewTimeout, background: background,
            preferredPlayer: preferredPlayer);
        if (hit != null) return hit;
      } on SourcePageException {
        rethrow;
      } on ResolveException {
        if (declared == null || _cancelled) rethrow;
      }
      // Older Atom pages can already carry the complete playlist. It still
      // goes through the normal HLS filter, including offline downloads.
      if (!_cancelled && declared != null &&
          mediaTypeForPath(Uri.parse(declared)) == hlsMediaType &&
          !looksLikeAdUrl(declared, type: hlsMediaType)) {
        return ResolvedStream(
          url: declared, type: hlsMediaType,
          headers: {'Referer': 'https://pl.girigirilove.com/', 'User-Agent': _uaMobile},
          via: 'Giri 分集清单', manualPageUrl: episodeUrl,
        );
      }
      return ResolvedStream(
        url: '',
        headers: {if (referer.isNotEmpty) 'Referer': referer},
        via: '需 WebView（SPA）',
        manualPageUrl: episodeUrl,
      );
    }

    // 【v2.2.0 · DM84 提速】tryResolve 和 findPlayerIframe **并行**跑。
    //
    // 原来是串行：先 tryResolve（拿页面找直链，~1.2s）→ 没有再
    // findPlayerIframe（**再取一次同一页**找 iframe，~1.2s）= 白等 1.2 秒。
    // 两个函数互不依赖（各自独立取页、各自解析），并行完全不冲突；
    // 谁先有用谁的结果：直链命中直接返回，否则用 iframe 进 WebView。
    ResolvedStream? httpHit;
    String? iframeFound;
    final moonci = const {'moonci', 'moonic'}.contains(rule.name.toLowerCase());
    final loadPageOnce = fastPage && rule.useWebview && !legacy;
    final pageHtml = loadPageOnce
        ? _http._loadIosPlayerPage(episodeUrl, referer,
            timeout: Duration(milliseconds: moonci ? 3200 : 5000),
            cookie: rule.cookie)
        : null;
    if (moonci && pageHtml != null) {
      final html = await pageHtml.catchError((_) => '');
      if (_cancelled) return const ResolvedStream(url: '');
      iframeFound = DirectHttpResolver.moonciPlayerUrl(html, episodeUrl);
      if (iframeFound == null && html.isNotEmpty) {
        httpHit = await _http.tryResolve(episodeUrl, referer, pageHtml: pageHtml);
      }
    }
    if (iframeFound == null && !moonci) {
      await Future.wait([
        _http
            .tryResolve(episodeUrl, referer, cookie: rule.cookie, pageHtml: pageHtml)
            .then((v) => httpHit = v)
            .catchError((e) {
          kLog('[Resolver] 纯HTTP异常: $e');
          return null;
        }),
        _http
            .findPlayerIframe(episodeUrl, referer, cookie: rule.cookie, pageHtml: pageHtml)
            .then((v) => iframeFound = v)
            .catchError((_) => null),
      ]);
    }
    if (_cancelled) return const ResolvedStream(url: '');
    // 【v1.8.0 实测】站点会把**广告视频**直接写在播放页里（实测 sbdl.cc /
    // 7sefun 都命中 v1.adkwai.com 的 .mp4）。这类地址能播但播的是广告，
    // 不能当命中 → 判为广告后继续走浏览器解析找真正的正片地址。
    if (httpHit != null && !httpHit!.isEmpty) {
      if (looksLikeAdUrl(httpHit!.url, type: httpHit!.type)) {
        _traceRejectedMedia('http', episodeUrl, httpHit!.url);
        kLog('[Resolver] 纯HTTP命中的是广告地址，弃用: ${httpHit!.url}');
      } else if (!refreshDownload) {
        kLog('[Resolver] 纯HTTP命中: ${httpHit!.url}');
        return httpHit!;
      }
    }
    // jx 云播：已知播放器地址，但必须跑 JS
    ResolvedStream? jxHint;
    if (httpHit != null && httpHit!.isEmpty && httpHit!.manualPageUrl != null) {
      jxHint = httpHit;
      kLog('[Resolver] jx 云播地址: ${httpHit!.manualPageUrl}');
    }

    // ── ② 播放器 iframe（并行结果已在 iframeFound 里） ──
    String? iframeUrl = jxHint?.manualPageUrl ?? iframeFound;
    if (!moonci && iframeUrl != null && iframeUrl.isNotEmpty &&
        !(fastPage && isXfdmPlayPage(iframeUrl)) &&
        !(loadPageOnce && iframeUrl == episodeUrl) && !refreshDownload) {
      kLog('[Resolver] 播放器 iframe（并行命中）: $iframeUrl');
      // 【2026-11-15】先试「iframe 页里有明文 m3u8」这条路（jx 的 /m3u8/ 就是），
      // 命中直接起播，省掉整段 WebView 解析。
      if (loadPageOnce) {
        final hit = await _http._scanNestedPlayer(
          iframeUrl,
          iframeUrl,
          pageHtml: _http._loadIosPlayerPage(iframeUrl, episodeUrl,
              timeout: const Duration(seconds: 2)),
        );
        if (hit != null && !looksLikeAdUrl(hit.url, type: hit.type)) return hit;
      }
      final direct = loadPageOnce ? null : await _http.m3u8FromIframePage(iframeUrl, referer);
      if (direct != null &&
          mediaTypeForUrl(direct) == hlsMediaType) {
        if (looksLikeAdUrl(direct)) {
          _traceRejectedMedia('iframe', iframeUrl, direct);
        } else {
          kLog('[Resolver] iframe 页内直链命中: $direct');
          return ResolvedStream(
            url: direct,
            type: 'application/x-mpegURL',
            headers: _http._headersFor(direct, referer),
            via: 'iframe页内直链',
          );
        }
      }
    }

    // 兜底页面：iframe 优先（那是真正能播的页面），其次原始播放页
    final manual = (iframeUrl != null && iframeUrl.isNotEmpty) ? iframeUrl : episodeUrl;

    // ══════════════════════════════════════════════════════════════════
    // 【v2.1.12 · Android 原生嗅探】对齐电脑端 CDP 的能力
    //
    // JS 钩子进不了跨域 iframe，只能靠「让页面播放」来触发请求 ——
    // 那正是「声音先出来 / 声音重叠」的根源。
    //
    // 原生 WebView 的 `shouldInterceptRequest` 能看到**每一个**请求
    // （含跨域 iframe），命中 .m3u8/.mp4 立刻回传并当场销毁 WebView：
    //   · 不需要页面真的播放出声音
    //   · 不需要等 11 秒超时
    // 拿不到再回退下面的旧方案（fvp/浏览器兜底仍然保留）。
    // ══════════════════════════════════════════════════════════════════
    // 【v2.1.12】已经发现 jx 播放器 iframe 时，嗅探必然不命中（地址在跨域
    // iframe 里、要跑 JS 才出现），再等 2.5 秒纯属浪费 —— 直接跳过。
    // 【v2.1.12】停用原生嗅探：
    // 它允许自动播放（否则抓不到地址），等于又开了一路音源 ——
    // 「关掉视频后还有声音」就是它和解析 WebView 一起造成的。
    // 现在解析统一走「纯 HTTP + 解析 WebView（注入静音 + 拿到即清空）」。
    final needBrowser = iframeUrl != null && iframeUrl.isNotEmpty;
    // 【v2.2.0】重新启用原生嗅探（用户要求「加强原生嗅探，拿到正确的那一集」）。
    //
    // 以前禁用它是因为它会出声；现在原生侧做了两件事：
    //   ① onPageStarted 就给 HTMLMediaElement.play 挂静音钩子（播放即静音）；
    //   ② 命中后立刻 destroy WebView。
    // 另外加了「集数提示 + 打分窗口」：不会再把预告/下一集/广告当成目标。
    if (!_cancelled && !kIsWeb && Platform.isAndroid && !background && !needBrowser &&
        !(download && fastPage)) {
      final swNative = Stopwatch()..start();
      // 嗅探要么很快命中（请求一发出就能看到），要么就不会命中。
      // 给它 5 秒上限，避免和后面的 WebView 串行叠加成 20 秒。
      // 【v2.1.12】嗅探靠请求层拦截，命中是**秒级**的；
      // 等 5 秒纯属浪费（每个失败线路都白等）。压到 2.5 秒。
      // 【v2.2.0】窗口 1.8s / 上限 2.0s：实测命中的都在 1s 内，
      // 没命中就是没命中，不能让每条线路白等 2.5s。
      final snifferTimeout = webviewTimeout > const Duration(milliseconds: 2000)
          ? const Duration(milliseconds: 2000)
          : webviewTimeout;
      final hour = PlayResolver.episodeHintOf(episodeUrl);
      final hit = await AndroidSniffer.sniff(
        episodeUrl,
        timeout: snifferTimeout,
        hint: hour,
      );
      if (_cancelled) return const ResolvedStream(url: '');
      // 【v2.2.0】埋点：命中率与耗时直接看日志就知道这条通道值不值得留
      kLog('[嗅探] ${hit == null ? "未命中" : "命中"}'
          '（${swNative.elapsedMilliseconds}ms，集数提示="$hour"，页面='
          '${Uri.tryParse(episodeUrl)?.host}）');
      if (hit != null && hit.isNotEmpty) {
        if (looksLikeAdUrl(hit)) {
          _traceRejectedMedia('nativeSniffer', episodeUrl, hit);
          kLog('[Resolver] 原生嗅探命中的是广告地址，弃用: $hit');
        } else {
          kLog('[Resolver] 原生嗅探命中: $hit（${swNative.elapsedMilliseconds}ms）');
          return ResolvedStream(
            url: hit,
            type: mediaTypeForUrl(hit) ?? 'video/mp4',
            headers: {if (referer.isNotEmpty) 'Referer': referer},
            via: '原生嗅探',
            manualPageUrl: manual,
          );
        }
      } else {
        kLog('[Resolver] 原生嗅探未命中（${swNative.elapsedMilliseconds}ms），回退 WebView');
      }
    }

    // ── ③ WebView 解析 ──
    if (!_cancelled && webview.available) {
      // 【实测更正 · 很重要】
      // 早前以为「把 jx 播放器地址作为顶层文档加载成功率最高」，**这是错的**。
      // 实测抓 `player.gugu3.com` 的源码发现它开头就有反盗链检查：
      //     if (window.self === window.top) { window.location.href = 'https://www.gugu3.com'; return; }
      // 也就是说：**直接打开 jx 播放器会被它自己跳走**，永远解析不到地址。
      //
      // 正确顺序是：**先加载原始播放页** —— 播放页用 `MacPlayer.Html` 把 jx
      // 播放器写进 `<iframe>`，这样 `self !== top`，反盗链检查通过，JS 才会真正跑。
      // （Kazumi 的 useWebview 走的也是这个路径：加载播放页，而不是播放器页。）
      //
      // jx 地址作为第二候选，只对**没有反盗链**的播放器有效，留着不吃亏。
      // 【v2.1.12】安卓上只试原始播放页。
      //
      // 实测 jx 播放器页（如 lmm85）有反盗链：直接加载会被它自己跳走，
      // 必然等满一整个超时；在手机上叠加起来就是「一条坏线路 20+ 秒」。
      // 桌面端仍保留双候选（那边的 CDP 能处理）。
      // 【v2.1.19 · 提速关键】直接**先加载 jx 播放器页**：
      // 实测 moonci 播放页里 `<player/?url=<jx>>` 这层是站内代理（同源），
      // 它几秒内就会去拉 mp4；而外层播放页要等整页渲染，常常 10s+。
      // 失败再回退原始播放页（原来的顺序），稳快兼顾。
      final declared = moonci ? moonciDeclaredEpisode(iframeUrl) : null;
      final candidates = <String>[
        if (iframeUrl != null && iframeUrl.isNotEmpty) iframeUrl,
        if (declared != null) declared,
        episodeUrl,
      ];
      final tried = <String>{};
      // WebView 命中的广告地址（记录下来：所有候选都只出广告时，至少要告诉
      // 用户「这个源的正片地址没解析出来」，而不是拿广告充数）
      final adHits = <String>[];
      // 【v2.1.12 · 解析提速】候选页面**并发**解析。
      //
      // 旧实现串行：先原播放页（等满一个超时），再 jx 播放器页（再等一个）。
      // 手机端超时 11 秒 → 最坏 22 秒以上，用户全程盯着「解析播放地址…」。
      // 现在两条同时开跑，谁先给出**非广告**地址就用谁。
      // 【v2.1.18 · 解析闸门】WebView 全局串行，避免并发把彼此的超时预算吃光
      ResolvedStream? hit;
      final lock = ResolveGate.instance
          .acquire(foreground: !background, wait: const Duration(seconds: 25));
      var held = lock != null;
      if (lock != null) {
        try {
          await lock;
        } catch (_) {
          held = false; // 排队超时：按「没拿到锁」处理，不阻塞用户
        }
      }
      try {
        if (held) {
          hit = await _raceWebviewCandidates(
            candidates.where((c) => c.isNotEmpty && tried.add(c)).toList(),
            referer: referer,
            legacy: legacy,
            timeout: webviewTimeout,
            episodePage: episodeUrl,
            onAd: (u) {
              kLog('[Resolver] WebView 命中是广告地址，弃用: $u');
              adHits.add(u);
            },
          );
        }
      } finally {
        if (held) ResolveGate.instance.release();
      }
      if (hit != null && !hit.isEmpty) {
        kLog('[Resolver] WebView 命中: ${Uri.tryParse(hit.url)?.host}');
        return ResolvedStream(
          url: hit.url,
          type: hit.type,
          expiresAtMs: hit.expiresAtMs,
      urlIsCanonical: hit.urlIsCanonical,
          headers: {
            ...hit.headers,
            // 解析器若已给出更精确的 Referer（如 jx 清单域名）就别覆盖
            if (referer.isNotEmpty && !hit.headers.containsKey('Referer'))
              'Referer': referer,
          },
          via: hit.via.isEmpty ? 'WebView 解析' : hit.via,
          manualPageUrl: manual,
        );
      }
      if (adHits.isNotEmpty) {
        kLog('[Resolver] 该源只解析到 ${adHits.length} 个广告地址，未找到正片 → 判为失败');
      }
    }

    // ── ④ 全失败：返回「空地址 + 可手动播放页」而不是直接抛错 ──
    //     这样 UI 永远有东西可展示、可点击，用户不会遇到死路。
    kLog('[Resolver] 全部解析失败，回退到手动播放页: $manual');
    return ResolvedStream(
      url: '',
      type: 'application/x-mpegURL',
      via: '需在播放器页内播放',
      manualPageUrl: manual,
    );
  }

  /// 供「浏览器打开」兜底用：返回最适合手动播放的页面地址
  Future<String> manualPageFor(String episodeUrl, KazumiRule rule) async {
    final referer = rule.referer.isNotEmpty ? rule.referer : rule.baseURL;
    final iframe = await _http.findPlayerIframe(episodeUrl, referer, cookie: rule.cookie);
    return (iframe != null && iframe.isNotEmpty) ? iframe : episodeUrl;
  }
}
