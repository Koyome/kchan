/// 投屏用的局域网中转服务（HLS / mp4 通用）
///
/// ## 为什么必须是「忠实改写」而不是「重建播放列表」
///
/// 旧实现只保留 `#EXTINF` + 分片地址，把其它标签全丢了。实测后果：
///   · 带 `#EXT-X-KEY`（AES-128 加密）的源 → 电视拿不到密钥，播不了；
///   · 带 `#EXT-X-MAP`（fMP4 初始化段）的源 → 电视缺 init 段，黑屏；
///   · 多码率主列表 → 被强行降成单一码率，部分电视反而失败。
/// 所以只有 MXdm 这种「干净 HLS」能投，其它线路全挂。
///
/// 现在改成：
///   1. 播放列表**逐行改写**，只替换 URI（分片 / KEY / MAP / 变体），其它标签原样保留；
///   2. 本次播放清单中的 URI 使用临时会话地址，源地址仅保存在手机上；
///   3. 代理收到「还是 m3u8」的响应时会继续改写（支持主列表 → 子列表多层）；
///   4. 分片/密钥请求透传 Range，支持拖动与 fMP4。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';

import '../ad_detect.dart' show hlsInterstitialLines, verifiedAdLines;
import '../hls_ad_signals.dart';
import '../hls_transport_ads.dart';
import '../../store/local_store.dart';
import '../diag_log.dart' show kLog;

class CastMediaServer extends ChangeNotifier {
  static CastMediaServer instance = CastMediaServer();

  CastMediaServer({
    String? lanIpOverride,
    InternetAddress? bindAddress,
  })  : _lanIpOverride = lanIpOverride,
        _bindAddress = bindAddress;

  final String? _lanIpOverride;
  final InternetAddress? _bindAddress;

  HttpServer? _server;
  int _port = 0;
  String _base = '';

  /// 每次 prepare 递增；旧会话的请求直接 404，避免串台
  int _session = 0;
  String _ticket = '';
  final _ids = <String, int>{};
  final _resources = <String>[];
  int _activeRequests = 0;
  Future<bool>? _opening;
  int _serverGeneration = 0;

  void _clearSession() {
    _ticket = '';
    _ids.clear();
    _resources.clear();
    _playlistBody = '';
    _srcUrl = null;
    _headers = const {};
    _segCache.clear();
    _segCacheOrder.clear();
    _segCacheBytes = 0;
    _segOrder.clear();
    _prefetching.clear();
    _headRequest = null;
    _headBytes = const [];
    _headTotal = -1;
    _client?.close(force: true);
    _client = null;
  }

  String? _srcUrl;
  Map<String, String> _headers = const {};
  bool _isHls = false;

  /// 改写后的播放列表（按 session 缓存）
  String _playlistBody = '';

  int _requests = 0;
  int _hits = 0;
  DateTime? _lastHit;
  bool _allowAdCuts = true;
  String _lastError = '';

  // ───────── 提速：连接复用 + 分片缓存 + 预取 ─────────
  //
  // 旧实现**每个请求都新建 HttpClient**（`HttpClient()` + close）——
  // 对 HLS 来说每取一个分片就要重新 DNS+TLS 握手一次，300 多片就是
  // 300 多次握手，电视端表现就是「投上去要等 1~2 分钟才出画面」。
  // 现在全局复用一个客户端（keep-alive），并额外做两件事：
  //   1. 已取过的分片放进内存 LRU（电视重试/回看/拖动都能秒开）；
  //   2. 按播放列表顺序**预取后面几个分片**，把网络延迟藏在电视播放期间。
  HttpClient? _client;
  final Map<String, List<int>> _segCache = {};
  final List<String> _segCacheOrder = [];
  int _segCacheBytes = 0;
  static const int _segCacheMaxBytes = 40 * 1024 * 1024;
  static const int _prefetchAhead = 6;

  /// mp4 直链的「头部预热」缓存：电视起播时通常先要前几百 KB
  /// （moov/首帧），实测 DM84 这类源单次往返就要好几秒，
  /// 提前拉好可以让电视的第一批 Range 请求直接命中内存。
  List<int> _headBytes = const [];
  int _headTotal = -1;
  Future<void>? _headRequest;
  bool _filterBlocked = false;
  bool get filterBlocked => _filterBlocked;

  /// 播放列表里分片的顺序（绝对 URL），用于预取
  final List<String> _segOrder = [];
  final Set<String> _prefetching = {};

  bool get running => _server != null;
  String get baseUrl => _base;
  int get requests => _requests;

  /// 内存缓存命中次数（诊断用：命中率高说明预取生效）
  int get cacheHits => _hits;
  DateTime? get lastHit => _lastHit;
  String get lastError => _lastError;

  bool get isHls => _isHls;

  /// 准备好投屏地址。返回电视应访问的 URL；失败返回 null（调用方回退直连）。
  Future<String?> prepare({
    required String url,
    Map<String, String> headers = const {},
    required bool isHls,
  }) async {
    final session = ++_session;
    _clearSession();
    final random = Random.secure();
    _ticket = base64Url.encode(List.generate(18, (_) => random.nextInt(256)));
    _filterBlocked = false;
    _srcUrl = url;
    _allowAdCuts = true;
    _headers = Map.unmodifiable(headers);
    _isHls = isHls;
    _playlistBody = '';
    _lastError = '';

    if (!await _ensureStarted()) {
      if (_lastError.isEmpty) _lastError = '局域网服务启动失败';
      return null;
    }

    if (session != _session) return null;
    if (isHls) {
      final body = await _fetchAndRewritePlaylist(url, session);
      if (session != _session) return null;
      if (body == null) {
        if (_lastError.isEmpty) _lastError = '播放列表获取失败';
        return null;
      }
      _playlistBody = body;
      _segOrder
        ..clear()
        ..addAll(_extractSegments(body));
      notifyListeners();
      // 后台预热，不阻塞投屏建立
      unawaited(_warmUp().then((_) {
        kLog('[投屏] HLS 预热完成：${_segOrder.length} 片，'
            '已缓存 ${_segCache.length} 片'
            '${_segOrder.isEmpty ? '' : '（首片就绪）'}');
      }));
      return '$_base/play.m3u8?s=$_ticket';
    }
    unawaited(_warmHead(url).then((_) {
      kLog('[投屏] mp4 头部预热 ${(_headBytes.length / 1024).toStringAsFixed(0)}KB'
          ' / 总长 ${_headTotal > 0 ? '${(_headTotal / 1024 / 1024).toStringAsFixed(1)}MB' : '未知'}');
    }));
    return '$_base/play.mp4?s=$_ticket';
  }

  Future<void> stop() async {
    _session++;
    _serverGeneration++;
    _opening = null;
    _clearSession();
    if (_requests > 0) {
      kLog('[投屏] 中转统计：请求 $_requests 次，缓存命中 $_hits 次'
          '（命中率 ${(_hits * 100 / _requests).toStringAsFixed(0)}%）');
    }
    final s = _server;
    _server = null;
    _base = '';
    if (s != null) {
      try {
        await s.close(force: true);
      } catch (_) {}
    }
    notifyListeners();
  }

  // ───────────────────────── HTTP 服务 ─────────────────────────

  Future<bool> _ensureStarted() {
    if (_server != null) return Future.value(true);
    final generation = _serverGeneration;
    return _opening ??= _openServer(generation).whenComplete(() {
      if (_serverGeneration == generation) _opening = null;
    });
  }

  Future<bool> _openServer(int generation) async {
    try {
      final ip = _lanIpOverride ?? await _lanIp();
      if (generation != _serverGeneration) return false;
      if (ip == null) {
        _lastError = '没有可用的局域网 IP';
        return false;
      }
      final srv = await HttpServer.bind(_bindAddress ?? InternetAddress.anyIPv4, 0);
      if (generation != _serverGeneration) {
        await srv.close(force: true);
        return false;
      }
      _server = srv;
      _port = srv.port;
      _base = 'http://$ip:$_port';
      unawaited(_serve(srv));
      notifyListeners();
      return true;
    } catch (e) {
      if (generation == _serverGeneration) _lastError = '$e';
      return false;
    }
  }

  static Future<String?> _lanIp() async {
    try {
      final ifaces = await NetworkInterface.list(
          type: InternetAddressType.IPv4, includeLoopback: false);
      final addrs = [for (final i in ifaces) ...i.addresses];
      for (final a in addrs) {
        final ip = a.address;
        if (ip.startsWith('192.168.') || ip.startsWith('10.')) return ip;
        if (ip.startsWith('172.')) {
          final second = int.tryParse(ip.split('.')[1]) ?? 0;
          if (second >= 16 && second <= 31) return ip;
        }
      }
      for (final a in addrs) {
        if (!a.isLoopback) return a.address;
      }
    } catch (_) {}
    return null;
  }

  Future<void> _serve(HttpServer srv) async {
    await for (final req in srv) {
      // A streaming GET must not prevent the TV from seeking or requesting HEAD.
      unawaited(_dispatch(req));
    }
  }

  Future<void> _dispatch(HttpRequest req) async {
    final session = _session;
    _activeRequests++;
    try {
      final tokens = req.uri.queryParametersAll['s'];
      final method = req.method;
      if (_ticket.isEmpty || tokens == null || tokens.length != 1 ||
          tokens.single != _ticket) {
        req.response.statusCode = HttpStatus.notFound;
      } else if (method != 'GET' && method != 'HEAD') {
        req.response.statusCode = HttpStatus.methodNotAllowed;
        req.response.headers.set('allow', 'GET, HEAD');
      } else if (_activeRequests > 16) {
        req.response.statusCode = HttpStatus.serviceUnavailable;
      } else {
        await _handle(req);
        return;
      }
      await req.response.close();
    } catch (e) {
      if (session == _session) _lastError = '$e';
      try {
        req.response.statusCode = HttpStatus.badGateway;
        await req.response.close();
      } catch (_) {}
    } finally {
      _activeRequests--;
    }
  }

  Future<void> _handle(HttpRequest req) async {
    _requests++;
    _lastHit = DateTime.now();
    final path = req.uri.path;
    // 关键：HTTP 服务的响应默认是「缓冲输出」——要攒够一块才发。
    // 电视等首帧时这几十~几百毫秒的缓冲会放大成「转圈好几秒」。
    req.response.bufferOutput = false;

    if (_isHls && path == '/play.m3u8') {
      final body = _playlistBody;
      if (body.isEmpty) {
        req.response.statusCode = 404;
        await req.response.close();
        return;
      }
      req.response.headers.contentType =
          ContentType('application', 'vnd.apple.mpegurl');
      req.response.contentLength = utf8.encode(body).length;
      if (req.method != 'HEAD') {
        req.response.write(body);
      }
      await req.response.close();
      return;
    }

    if (!_isHls && path == '/play.mp4') {
      final src = _srcUrl;
      if (src == null) {
        req.response.statusCode = 404;
        await req.response.close();
        return;
      }
      await _serveMp4(req, src);
      return;
    }

    if (_isHls && path == '/r') {
      final target = _resource(req.uri);
      if (target != null) {
        await _proxyMaybePlaylist(req, target);
        return;
      }
    }

    req.response.statusCode = 404;
    await req.response.close();
  }

  HttpClient get _http {
    final c = _client;
    if (c != null) return c;
    final made = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8)
      ..idleTimeout = const Duration(seconds: 30)
      ..maxConnectionsPerHost = 8
      ..autoUncompress = false;
    _client = made;
    return made;
  }

  /// 代理一个资源；如果它本身是 m3u8，就继续改写成局域网地址
  Future<void> _proxyMaybePlaylist(HttpRequest req, String url) async {
    final session = _session;
    final headers = _headersFor(url);
    // 命中内存缓存 → 立刻返回，电视不用等网络
    final cached = _isHls ? _segCache[url] : null;
    final rangeHdr = req.headers.value(HttpHeaders.rangeHeader);
    // 电视经常用 `Range: bytes=0-` 来「整段取」，这种也应当命中内存缓存，
    // 否则每个分片都回源，预取就白做了。
    final fullRange = rangeHdr == null || rangeHdr.trim() == 'bytes=0-';
    if (cached != null && fullRange) {
      _hits++;
      if (rangeHdr != null) {
        req.response.statusCode = 206;
        req.response.headers.set(
            'content-range', 'bytes 0-${cached.length - 1}/${cached.length}');
      }
      req.response.headers.contentType = _contentTypeFor(url);
      req.response.headers.set('accept-ranges', 'bytes');
      req.response.contentLength = cached.length;
      if (req.method != 'HEAD') req.response.add(cached);
      await req.response.close();
      if (session == _session) _prefetchAround(url);
      return;
    }
    final client = _http;
    try {
      final up = await client.getUrl(Uri.parse(url));
      headers.forEach((k, v) => up.headers.set(k, v));
      final range = req.headers.value(HttpHeaders.rangeHeader);
      if (range != null) up.headers.set(HttpHeaders.rangeHeader, range);

      final resp = await up.close().timeout(const Duration(seconds: 20));
      if (session != _session) {
        await resp.listen(null).cancel();
        throw const HttpException('投屏会话已结束');
      }
      final ct = (resp.headers.contentType?.mimeType ?? '').toLowerCase();
      final isPlaylist =
          ct.contains('mpegurl') || url.toLowerCase().contains('.m3u8');

      if (isPlaylist) {
        final text = await utf8.decoder.bind(resp).join();
        if (!text.contains('#EXTM3U')) {
          req.response.statusCode = 502;
          await req.response.close();
          return;
        }
        if (session != _session) throw const HttpException('投屏会话已结束');
        final body = await _rewriteUpstreamPlaylist(text, Uri.parse(url), resp);
        req.response.headers.contentType =
            ContentType('application', 'vnd.apple.mpegurl');
        if (req.method != 'HEAD') req.response.write(body);
        await req.response.close();
        return;
      }

      req.response.statusCode = resp.statusCode;
      req.response.headers.contentType =
          ContentType.parse(ct.isEmpty ? 'application/octet-stream' : ct);
      if (req.method == 'HEAD') {
        await resp.listen(null).cancel();
        if (resp.contentLength >= 0) {
          req.response.contentLength = resp.contentLength;
        }
        await req.response.close();
        return;
      }
      if (resp.contentLength >= 0) {
        req.response.contentLength = resp.contentLength;
      }
      final cr = resp.headers.value('content-range');
      if (cr != null) req.response.headers.set('content-range', cr);
      req.response.headers.set('accept-ranges', 'bytes');
      // 小分片读进内存缓存（供重试/预取命中），大文件直接透传不断流
      // Never cache a 206 response as the entire segment for the next seek.
      if (_isHls && resp.statusCode == HttpStatus.ok && range == null &&
          resp.contentLength >= 0 && resp.contentLength <= 8 * 1024 * 1024) {
        final bytes = await resp.fold<List<int>>(
            <int>[], (acc, chunk) => acc..addAll(chunk));
        if (session == _session) _segCachePut(url, bytes);
        req.response.add(bytes);
        await req.response.close();
      } else {
        await resp.pipe(req.response);
      }
    } catch (e) {
      if (session == _session) {
        _lastError = '代理失败：$e';
        if (e is HlsAdFilterException) _filterBlocked = true;
      }
      try {
        req.response.statusCode = 502;
        await req.response.close();
      } catch (_) {}
    } finally {
      // 共享客户端保持存活（关闭由 stop() 负责）
    }
  }

  // ───────────────────────── 播放列表抓取/改写 ─────────────────────────

  ContentType _contentTypeFor(String url) {
    final u = url.toLowerCase();
    if (u.contains('.m4s') || u.contains('.mp4')) {
      return ContentType('video', 'mp4');
    }
    if (u.contains('.aac')) return ContentType('audio', 'aac');
    if (u.contains('.ts')) return ContentType('video', 'mp2t');
    if (u.contains('.key') || u.contains('key.bin')) {
      return ContentType('application', 'octet-stream');
    }
    return ContentType('application', 'octet-stream');
  }

  void _segCachePut(String url, List<int> bytes) {
    if (_segCache.containsKey(url)) return;
    _segCache[url] = bytes;
    _segCacheOrder.add(url);
    _segCacheBytes += bytes.length;
    while (_segCacheBytes > _segCacheMaxBytes && _segCacheOrder.isNotEmpty) {
      final old = _segCacheOrder.removeAt(0);
      final b = _segCache.remove(old);
      if (b != null) _segCacheBytes -= b.length;
    }
  }

  /// 电视取到第 N 片后，后台把 N+1..N+3 拉进内存
  void _prefetchAround(String url) {
    final i = _segOrder.indexOf(url);
    if (i < 0) return;
    for (var k = 1; k <= _prefetchAhead; k++) {
      final j = i + k;
      if (j >= _segOrder.length) break;
      unawaited(_prefetchOne(_segOrder[j]));
    }
  }

  Future<void> _prefetchOne(String url) async {
    if (_segCache.containsKey(url) || _prefetching.contains(url)) return;
    final session = _session;
    final headers = _headersFor(url);
    _prefetching.add(url);
    try {
      final req = await _http.getUrl(Uri.parse(url));
      headers.forEach((k, v) => req.headers.set(k, v));
      final resp = await req.close().timeout(const Duration(seconds: 12));
      const limit = 8 * 1024 * 1024;
      if (session != _session || resp.statusCode != 200 ||
          resp.contentLength > limit ||
          (resp.headers.contentType?.mimeType ?? '').toLowerCase().contains('mpegurl')) {
        await resp.listen(null).cancel();
        return;
      }
      final data = BytesBuilder(copy: false);
      await for (final chunk in resp.timeout(const Duration(seconds: 12))) {
        if (session != _session || data.length + chunk.length > limit) return;
        data.add(chunk);
      }
      if (session == _session && data.isNotEmpty) _segCachePut(url, data.takeBytes());
    } catch (_) {
    } finally {
      if (session == _session) _prefetching.remove(url);
    }
  }

  /// 预拉 mp4 头部 512KB（含 moov / 首个 GOP）
  Future<void> _warmHead(String url) =>
      _headRequest ??= _fetchHead(url, _session);

  Future<void> _fetchHead(String url, int session) async {
    const limit = 512 * 1024;
    final headers = _headers;
    try {
      final req = await _http.getUrl(Uri.parse(url));
      headers.forEach((k, v) => req.headers.set(k, v));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${limit - 1}');
      final resp = await req.close().timeout(const Duration(seconds: 15));
      final range = RegExp(r'^bytes 0-(\d+)/(\d+)$', caseSensitive: false)
          .firstMatch(resp.headers.value('content-range') ?? '');
      final partial = resp.statusCode == HttpStatus.partialContent && range != null;
      final whole = resp.statusCode == HttpStatus.ok &&
          resp.contentLength > 0 && resp.contentLength <= limit;
      // Some CDNs ignore Range and send the whole movie. Stream it on demand.
      if (!partial && !whole) {
        await resp.listen(null).cancel();
        return;
      }
      final total = partial ? int.parse(range[2]!) : resp.contentLength;
      final length = partial ? int.parse(range[1]!) + 1 : resp.contentLength;
      final bytes = <int>[];
      await for (final chunk in resp.timeout(const Duration(seconds: 6))) {
        if (session != _session || bytes.length + chunk.length > limit) return;
        bytes.addAll(chunk);
      }
      if (session != _session || bytes.length != length || total < length) return;
      _headTotal = total;
      _headBytes = bytes;
    } catch (_) {}
  }

  /// mp4 直链：**头部缓存秒回 + 剩余部分续流**
  ///
  /// 之前的实现只对「落在头部缓存内的小 Range」返回 206，电视请求
  /// `bytes=0-`（开放式）时会被截成 512KB，很多播放器会因此反复重试、
  /// 表现为「投上去要等 40 秒」。现在：
  ///   · HEAD → 直接给头部信息（不少电视先探测再播放）；
  ///   · 起始位置在头部缓存内 → 先把缓存立刻发出去并 flush；
  ///   · 剩下的字节用 Range 续流，Content-Length 按总长给足。
  Future<void> _serveMp4(HttpRequest req, String src) async {
    final session = _session;
    final headers = _headers;
    if (_headBytes.isEmpty) {
      await _warmHead(src).timeout(const Duration(seconds: 6),
          onTimeout: () {});
    }
    if (session != _session || src != _srcUrl) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }
    final head = _headBytes;
    final total = _headTotal;
    if (head.isEmpty || total <= 0) {
      await _proxyMaybePlaylist(req, src);
      return;
    }
    final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);

    var start = 0;
    int? end;
    var hasRange = false;
    if (rangeHeader != null) {
      final m = RegExp(r'bytes=(\d*)-(\d*)').firstMatch(rangeHeader);
      if (m != null) {
        hasRange = true;
        start = int.tryParse(m.group(1) ?? '') ?? 0;
        final e = int.tryParse(m.group(2) ?? '');
        if (e != null) end = e;
        // 后缀范围（bytes=-N）直接交给上游
        if ((m.group(1) ?? '').isEmpty) {
          await _proxyMaybePlaylist(req, src);
          return;
        }
      }
    }
    if (end == null || end >= total) end = total - 1;
    if (start > end || start >= total) {
      req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      req.response.headers.set('content-range', 'bytes */$total');
      await req.response.close();
      return;
    }

    req.response.headers.contentType = ContentType('video', 'mp4');
    req.response.headers.set('accept-ranges', 'bytes');
    req.response.contentLength = end - start + 1;
    if (hasRange) {
      req.response.statusCode = 206;
      req.response.headers.set('content-range', 'bytes $start-$end/$total');
    }
    if (req.method == 'HEAD') {
      await req.response.close();
      return;
    }

    // 1) 先把头部缓存里能覆盖的部分立刻发出去
    final headEnd = end < head.length ? end : head.length - 1;
    if (start < head.length && headEnd >= start) {
      req.response.add(head.sublist(start, headEnd + 1));
      await req.response.flush();
      start = headEnd + 1;
      if (start > end) {
        await req.response.close();
        return;
      }
    }

    if (session != _session) {
      await req.response.close();
      return;
    }
    // 2) 剩余部分从上游续流（带 Range，避免重下头部）
    final client = _http;
    try {
      final up = await client.getUrl(Uri.parse(src));
      headers.forEach((k, v) => up.headers.set(k, v));
      up.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
      final resp = await up.close().timeout(const Duration(seconds: 20));
      final range = resp.headers.value(HttpHeaders.contentRangeHeader) ?? '';
      if (resp.statusCode != HttpStatus.partialContent ||
          range.toLowerCase() != 'bytes $start-$end/$total') {
        await resp.listen(null).cancel();
        throw const HttpException('Invalid MP4 continuation range');
      }
      await req.response.addStream(resp);
      await req.response.close();
    } catch (e) {
      if (session == _session) _lastError = 'mp4 续流失败：$e';
      try {
        await req.response.close();
      } catch (_) {}
    }
  }

  /// 投屏开始前预热前几片：电视第一帧不用等网络
  Future<void> _warmUp() async {
    // 并发预热首批（串行会把起播延迟叠加起来）
    final n = _segOrder.length < _prefetchAhead ? _segOrder.length : _prefetchAhead;
    await Future.wait([
      for (var i = 0; i < n; i++) _prefetchOne(_segOrder[i]),
    ]);
  }

  Future<String?> _fetchAndRewritePlaylist(String url, int session) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final req = await client.getUrl(Uri.parse(url));
      if (session != _session) return null;
      _headers.forEach((k, v) => req.headers.set(k, v));
      final resp = await req.close().timeout(const Duration(seconds: 20));
      if (session != _session) return null;
      if (resp.statusCode != 200) {
        _lastError = '播放列表 HTTP ${resp.statusCode}';
        return null;
      }
      final text = await utf8.decoder.bind(resp).join();
      if (!text.contains('#EXTM3U')) {
        _lastError = '播放列表不是 m3u8';
        return null;
      }
      if (session != _session) return null;
      return await _rewriteUpstreamPlaylist(text, Uri.parse(url), resp);
    } on HlsAdFilterException catch (error) {
      if (session == _session) {
        _lastError = error.message;
        _filterBlocked = true;
      }
      return null;
    } catch (e) {
      if (session == _session) _lastError = '$e';
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<String> _rewriteUpstreamPlaylist(
    String text,
    Uri base,
    HttpClientResponse response,
  ) async {
    final session = _session;
    final headers = _headersFor(base.toString());
    for (final redirect in response.redirects) {
      base = base.resolveUri(redirect.location);
    }
    final lines = const LineSplitter().convert(text);
    if (hasLinkedHlsTracks(lines)) _allowAdCuts = false;
    if (!Store.settings.adFilterEnabled) return rewriteHls(text, base, _relay);
    final verification = await verifiedAdLines(lines, base);
    final ads = inspectHlsAdSignals(
      lines,
      base,
      knownLines: verification.removed,
      suspectedLines: verification.candidates,
      transportLines: await findHlsTransportAds(lines, base, headers),
    );
    if (ads.unmappedAdBreak ||
        (ads.evidence.isNotEmpty &&
         (!_allowAdCuts || ads.removesAllMedia ||
          !lines.contains('#EXT-X-ENDLIST') ||
          lines.any((line) => line.startsWith('#EXT-X-BYTERANGE:') ||
              (line.startsWith('#EXT-X-KEY:') && line != '#EXT-X-KEY:METHOD=NONE'))))) {
      throw const HlsAdFilterException('检测到广告，但投屏清单无法剔除广告分片');
    }
    final removed = {...ads.lines, ...verification.removed, ...hlsInterstitialLines(lines)};
    if (session != _session) throw const HttpException('投屏会话已结束');
    return rewriteHls([
      for (final (index, line) in lines.indexed)
        if (!removed.contains(index)) line,
    ].join('\n'), base, _relay);
  }

  Map<String, String> _headersFor(String url) {
    if (Uri.parse(url).origin == Uri.parse(_srcUrl!).origin) return _headers;
    const shared = {'user-agent', 'referer', 'origin', 'accept', 'accept-language'};
    return {for (final item in _headers.entries)
      if (shared.contains(item.key.toLowerCase())) item.key: item.value};
  }

  List<String> _extractSegments(String playlist) {
    // Master lists point to other manifests, not segments to cache as bytes.
    if (playlist.contains('#EXT-X-STREAM-INF:')) return const [];
    final out = <String>[];
    for (final line in const LineSplitter().convert(playlist)) {
      final s = line.trim();
      if (s.isEmpty || s.startsWith('#')) continue;
      final url = _resource(Uri.parse(s));
      if (url != null && !Uri.parse(url).path.toLowerCase().endsWith('.m3u8')) {
        out.add(url);
      }
    }
    return out;
  }

  String? _resource(Uri request) {
    final values = request.queryParametersAll['u'];
    if (values == null || values.length != 1) return null;
    final index = int.tryParse(values.single);
    if (index == null || index < 0 || index >= _resources.length) return null;
    return _resources[index];
  }

  String _relay(String absoluteUrl) {
    final uri = Uri.parse(absoluteUrl);
    if (!const {'http', 'https'}.contains(uri.scheme) || uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      throw const FormatException('无效的投屏资源地址');
    }
    final id = _ids.putIfAbsent(absoluteUrl, () {
      if (_resources.length >= 50000) throw const FormatException('播放清单过大');
      _resources.add(absoluteUrl);
      return _resources.length - 1;
    });
    return '$_base/r?s=$_ticket&u=$id';
  }
}

/// 把 m3u8 里所有 URI 改写成中转地址，**其它标签原样保留**
///
/// 覆盖：普通分片、`#EXT-X-KEY:...URI="..."`、`#EXT-X-MAP:URI="..."`
/// `#EXT-X-MEDIA:...URI="..."`、`#EXT-X-I-FRAME-STREAM-INF:...URI="..."`、
/// 以及主列表里的变体地址。
@visibleForTesting
String rewriteHls(String text, Uri base, String Function(String) relay) {
  final out = <String>[];
  final lines = const LineSplitter().convert(text);
  for (final raw in lines) {
    final line = raw.trim();
    if (line.isEmpty) {
      out.add(raw);
      continue;
    }
    if (!line.startsWith('#')) {
      out.add(relay(base.resolve(line).toString()));
      continue;
    }
    if (line.contains('URI="')) {
      final replaced = line.replaceAllMapped(
        RegExp(r'URI="([^"]*)"'),
        (m) {
          final u = m.group(1) ?? '';
          if (u.isEmpty) return m.group(0)!;
          return 'URI="${relay(base.resolve(u).toString())}"';
        },
      );
      out.add(replaced);
      continue;
    }
    out.add(raw);
  }
  return out.join('\n');
}
