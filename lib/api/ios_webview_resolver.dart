import 'dart:async';
import 'dart:convert' show ascii;
import 'dart:io';

import 'package:flutter/services.dart';

import 'android_webview_resolver.dart'
    show
        autoPlayScript,
        iframeHookScript,
        isMediaUrl,
        kazumiSniffScript,
        legacyIframeScript,
        muteMediaScript,
        playerVarsScript;
import 'diag_log.dart';
import 'play_resolver.dart';
import 'sefun_playback.dart';
import 'xfdm_web_playback.dart';

/// A player-page-scoped client for the native WKWebView. Closing the client
/// also prevents PlayResolver from loading further candidates after a switch.
class IosWebViewResolver implements WebViewResolver {
  static const _channel = MethodChannel('me.koyome.kchan/ios_resolver');
  static const _mediaProbeWindow = Duration(seconds: 4);
  static int _nextRequest = 0;
  int? _request;
  HttpClient? _mediaProbe;
  bool _closed = false;

  @override
  bool get available => !_closed;

  @override
  Future<ResolvedStream> resolve(
    String url, {
    String referer = '',
    bool legacy = false,
    Duration timeout = const Duration(seconds: 25),
  }) async {
    if (isXfdmPlayPage(url)) {
      final limited = XfdmPlaybackRateLimit.activeFor(url);
      if (limited != null) throw limited;
    }
    final direct = isIosDirectPlaybackPage(url);
    final watch = Stopwatch()..start();
    Future<ResolvedStream> attempt(Duration budget) async {
      final loadBudget = direct && budget > const Duration(seconds: 8)
          ? budget - const Duration(seconds: 2)
          : budget;
      final (stream, verified) = await _resolveOnce(
        url,
        referer,
        legacy,
        loadBudget,
      );
      final candidate = PlayResolver.sanitizeMediaReferer(stream);
      if (!direct || verified) return candidate;
      final left = timeout - watch.elapsed;
      return _checkDirectMedia(candidate, left);
    }

    try {
      try {
        return await attempt(timeout);
      } on PlatformException catch (error) {
        if (direct) {
          kLog(
            '[iOS 直链] ${Uri.tryParse(url)?.host} ${error.code} '
            '(${watch.elapsedMilliseconds}ms)',
          );
        }
        final remaining = timeout - watch.elapsed;
        final retryable =
            const {
              'navigation_failed',
              'terminated',
              'expired',
            }.contains(error.code) ||
            (direct &&
                !isXfdmPlayPage(url) &&
                const {
                  'sefun_player_error',
                  'direct_media_error',
                }.contains(error.code));
        if (_closed || remaining < const Duration(seconds: 2) || !retryable) {
          rethrow;
        }
        return await attempt(remaining);
      }
    } on TimeoutException {
      throw const ResolveException('播放页暂未返回视频流');
    } on PlatformException catch (error) {
      final details = error.details;
      if (error.code == 'source_throttled' && details is Map) {
        final page = details['page'];
        if (page is String && isXfdmPlayPage(page)) {
          throw XfdmPlaybackRateLimit.fromResponse(
            page,
            (details['retryAfter'] as num?)?.toInt(),
            playbackApi: details['playbackApi'] == true,
          );
        }
      }
      if (error.code == 'source_http_error') {
        throw SourcePageException(error.message ?? '播放页返回错误');
      }
      throw ResolveException(error.message ?? 'WKWebView 解析失败');
    }
  }

  Future<ResolvedStream> _checkDirectMedia(
    ResolvedStream stream,
    Duration remaining,
  ) async {
    if (_closed || remaining <= Duration.zero) {
      throw const ResolveException('播放页解析已结束');
    }
    final budget = remaining < _mediaProbeWindow
        ? remaining
        : _mediaProbeWindow;
    final client = HttpClient()..connectionTimeout = budget;
    _mediaProbe = client;
    try {
      return await _probeDirectMedia(client, stream).timeout(budget);
    } on Exception catch (error) {
      if (error is PlatformException) rethrow;
      throw PlatformException(
        code: 'direct_media_error',
        message: '媒体服务器暂时无法连接',
      );
    } finally {
      if (identical(_mediaProbe, client)) _mediaProbe = null;
      client.close(force: true);
    }
  }

  static Future<ResolvedStream> _probeDirectMedia(
    HttpClient client,
    ResolvedStream stream,
  ) async {
    final original = Uri.parse(stream.url);
    if (looksLikeAdUrl(stream.url)) {
      throw PlatformException(
        code: 'direct_media_error',
        message: '播放页暂未返回正片地址',
      );
    }
    Future<HttpClientResponse> fetch({required bool withRange}) async {
      final request = await client.getUrl(original);
      stream.headers.forEach(request.headers.set);
      if (withRange) request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-63');
      return request.close();
    }

    var response = await fetch(withRange: true);
    if (response.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
      await response.listen(null).cancel();
      response = await fetch(withRange: false);
    }
    final status = response.statusCode;
    if (status != HttpStatus.ok && status != HttpStatus.partialContent) {
      throw PlatformException(
        code: status == HttpStatus.tooManyRequests
            ? 'source_http_error'
            : 'direct_media_error',
        message: '媒体服务器返回 HTTP $status',
      );
    }

    final selected = response.redirects.fold(
      original,
      (uri, redirect) => uri.resolveUri(redirect.location),
    );
    if (looksLikeAdUrl(selected.toString())) {
      throw PlatformException(
        code: 'direct_media_error',
        message: '播放页暂未返回正片地址',
      );
    }
    final mime = response.headers.contentType?.mimeType.toLowerCase() ?? '';
    String? type = mime.contains('mpegurl')
        ? 'application/x-mpegURL'
        : mime.startsWith('video/')
        ? mime
        : null;
    if (type == null) {
      final bytes = <int>[];
      await for (final chunk in response) {
        bytes.addAll(chunk.take(12 - bytes.length));
        if (bytes.length >= 12) break;
      }
      final prefix = ascii.decode(bytes, allowInvalid: true);
      if (prefix.startsWith('#EXTM3U')) {
        type = 'application/x-mpegURL';
      } else if (prefix.length >= 8 && prefix.substring(4, 8) == 'ftyp') {
        type = 'video/mp4';
      } else if (bytes.length >= 4 &&
          bytes[0] == 0x1a &&
          bytes[1] == 0x45 &&
          bytes[2] == 0xdf &&
          bytes[3] == 0xa3) {
        type = selected.path.toLowerCase().endsWith('.webm')
            ? 'video/webm'
            : 'video/x-matroska';
      } else if (prefix.startsWith('FLV')) {
        type = 'video/x-flv';
      }
    }
    if (type == null) {
      throw PlatformException(
        code: 'direct_media_error',
        message: '媒体服务器未返回可播放的视频',
      );
    }
    final redirectedExpiry = DateTime.now().millisecondsSinceEpoch + 45000;
    final expires = stream.expiresAtMs;
    return ResolvedStream(
      url: selected.toString(),
      urlIsCanonical: true,
      type: type,
      headers: stream.headers,
      via: stream.via,
      expiresAtMs:
          selected == original ||
              (expires != null && expires < redirectedExpiry)
          ? expires
          : redirectedExpiry,
    );
  }

  Future<(ResolvedStream, bool)> _resolveOnce(
    String url,
    String referer,
    bool legacy,
    Duration timeout,
  ) async {
    if (_closed) throw const ResolveException('WKWebView 解析已取消');
    final sefun = isSefunEpisode(url);
    final request = ++_nextRequest;
    _request = request;
    try {
      final result = await _channel
          .invokeMapMethod<String, Object?>('resolve', {
            'id': request,
            'url': url,
            'referer': referer,
            'timeoutMs': timeout.inMilliseconds,
            'adUrlMarkers': playbackAdUrlMarkers,
            'startScript': [
              if (sefun) ...[_sefunDelegate, sefunMediaScript],
              xfdmWebPlaybackScript,
              _mediaResponses,
              _mediaElements,
              _muteBeforePlay,
              'if (!window.__kchanXfdm) {\n'
                  '${legacy ? legacyIframeScript : kazumiSniffScript}\n}',
              iframeHookScript,
              muteMediaScript,
            ].join('\n'),
            // The generic scan clicks episode links on 7sefun, replacing the
            // requested episode before its embedded player can finish loading.
            'scanScript':
                sefun || isMoonciPlaybackPage(url) || isXfdmPlayPage(url)
                ? ''
                : _scanScript,
          })
          .timeout(timeout + const Duration(seconds: 2));
      final media = result?['url'];
      final hls = result?['hls'] == true;
      final mime = (result?['type'] as String?)?.toLowerCase();
      final page = result?['referer'];
      final ua = result?['userAgent'];
      final expiry = (result?['expiresAtMs'] as num?)?.toInt();
      final uri = media is String ? Uri.tryParse(media) : null;
      if (_closed ||
          uri == null ||
          !['https', 'http'].contains(uri.scheme) ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          (!hls &&
              mime?.startsWith('video/') != true &&
              mediaTypeForPath(uri) == null &&
              !isMediaUrl(uri.toString()))) {
        throw const ResolveException('WKWebView 未取得可播放地址');
      }
      if (expiry != null &&
          expiry <= DateTime.now().millisecondsSinceEpoch + 1500) {
        throw PlatformException(code: 'expired', message: '播放地址已过期');
      }

      final stream = ResolvedStream(
        url: media as String,
        urlIsCanonical: true,
        type: hls
            ? 'application/x-mpegURL'
            : mime?.startsWith('video/') == true
            ? mime!
            : mediaTypeForPath(uri) ?? 'video/mp4',
        headers: {
          if (page is String && page.isNotEmpty) 'Referer': page,
          if (ua is String && ua.isNotEmpty) 'User-Agent': ua,
        },
        via: 'WKWebView',
        expiresAtMs: expiry,
      );
      return (stream, result?['verified'] == true);
    } finally {
      if (_request == request) _request = null;
      await _cancelRequest(request);
    }
  }

  // Some episodes publish a normal LMM player in their MacCMS configuration.
  // Use the configuration already loaded by WebKit.
  static const _sefunDelegate = r'''
(() => {
  if (window !== window.top ||
      !['www.7sefun.top', '7sefun.top'].includes(location.hostname)) return;
  document.addEventListener('DOMContentLoaded', () => {
    const config = window.player_aaaa;
    if (String(config?.from).toLowerCase() !== 'lmm' ||
        typeof config.url !== 'string') return;
    try {
      const mode = String(config.encrypt || '0');
      const raw = mode === '2' ? decodeURIComponent(atob(config.url))
        : mode === '1' ? decodeURIComponent(config.url) : config.url;
      const url = new URL(raw);
      if (url.origin === 'https://www.lmm21.com' && !url.username && !url.password &&
          /^\/play\/\d+_\d+_\d+\.html$/.test(url.pathname)) {
        KChanMedia.postMessage({sefunLmm: url.href});
      }
    } catch (_) {}
  }, {once: true});
})();
''';

  Future<void> close() async {
    _closed = true;
    _mediaProbe?.close(force: true);
    final request = _request;
    if (request != null) await _cancelRequest(request);
  }

  static Future<void> _cancelRequest(int request) async {
    try {
      await _channel.invokeMethod<void>('cancel', request);
    } on PlatformException {
      // The native view may already have been released.
    } on MissingPluginException {
      // Expected in Flutter tests without an iOS engine.
    }
  }

  // Learn the format from successful media responses, including routes whose
  // final CDN URL has no file extension. Inspect headers without reading bodies.
  static const _mediaResponses = r'''
(() => {
  function report(url, contentType, redirected) {
    if (!url || !contentType) return;
    const type = contentType.split(';', 1)[0].trim().toLowerCase();
    if (type.endsWith('/mpegurl') || type.endsWith('/x-mpegurl') ||
        type === 'application/vnd.apple.mpegurl' || type.startsWith('video/')) {
      KChanMedia.postMessage({url, type, redirected, verified: true});
    }
  }
  const fetch = window.fetch;
  if (typeof fetch === 'function') {
    window.fetch = function (...args) {
      const response = fetch.apply(this, args);
      response.then((result) => {
        try {
          const original = typeof args[0] === 'string' ? args[0] : args[0]?.url;
          const url = result.url || (original ? new URL(original, location.href).href : '');
          if (result.ok) report(url, result.headers.get('Content-Type'), result.redirected);
        } catch (_) {}
      }, () => {});
      return response;
    };
  }
  const requests = new WeakMap();
  const open = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function (...args) {
    requests.set(this, String(args[1]));
    return open.apply(this, args);
  };
  const send = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.send = function (...args) {
    this.addEventListener('load', () => {
      try {
        if (this.status >= 200 && this.status < 300) {
          const original = requests.get(this);
          const requestUrl = original ? new URL(original, location.href).href : '';
          const url = this.responseURL || requestUrl;
          report(url, this.getResponseHeader('Content-Type'), !!requestUrl && url !== requestUrl);
        }
      } catch (_) {}
    }, {once: true});
    return send.apply(this, args);
  };
})();
''';

  static const _mediaElements = r'''
(() => {
  if (window.__kchanSefun) return;
  const sent = new WeakMap();
  const report = (video) => {
    if (!(video instanceof HTMLVideoElement)) return;
    const raw = video.currentSrc || video.getAttribute('src') ||
        video.querySelector('source[src]')?.src;
    if (!raw) return;
    let url;
    try { url = new URL(raw, location.href); } catch (_) { return; }
    if (!/^https?:$/.test(url.protocol) || url.username || url.password) return;
    const contentType = (video.getAttribute('type') ||
        video.querySelector('source[src]')?.type || '').split(';', 1)[0].trim().toLowerCase();
    const path = url.pathname.toLowerCase();
    const formats = { mp4: 'video/mp4', m4v: 'video/mp4', mov: 'video/quicktime',
                      webm: 'video/webm', mkv: 'video/x-matroska', flv: 'video/x-flv' };
    const type = /mpegurl/i.test(contentType) || path.endsWith('.m3u8') ? 'application/x-mpegURL'
      : contentType.startsWith('video/') ? contentType : formats[path.split('.').pop()];
    const verified = video.readyState >= HTMLMediaElement.HAVE_METADATA;
    if (!verified && !type) return;
    const key = url.href + ':' + verified;
    if (sent.get(video) === key) return;
    sent.set(video, key);
    KChanMedia.postMessage({
      url: url.href, type: type || 'video/mp4',
      verified: verified, videoElement: true
    });
  };
  for (const event of ['loadstart', 'loadedmetadata', 'loadeddata', 'playing']) {
    document.addEventListener(event, (event) => report(event.target), true);
  }
  const scan = () => document.querySelectorAll('video').forEach(report);
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', scan, {once: true});
  } else {
    scan();
  }
})();
''';

  // Inject in each frame before page scripts. Some players start native
  // playback immediately, before the ordinary DOM scan can find the element.
  static const _muteBeforePlay = r'''
(() => {
  const play = HTMLMediaElement.prototype.play;
  HTMLMediaElement.prototype.play = function(...args) {
    this.muted = true;
    this.volume = 0;
    return play.apply(this, args);
  };
})();
''';

  static const _scanScript =
      '''
if (location.hostname !== 'next.xifanacg.com') {
$autoPlayScript
}
(function () {
  var read = function() { return $playerVarsScript };
  var vars = read();
  if (vars) KChanScan.postMessage(vars);
})();
''';
}
