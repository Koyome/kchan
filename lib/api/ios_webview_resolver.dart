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
  static const _sefunProbeWindow = Duration(seconds: 4);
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
    final sefun = isSefunEpisode(url);
    final watch = Stopwatch()..start();
    Future<ResolvedStream> attempt(Duration budget) async {
      final loadBudget = sefun && budget > _sefunProbeWindow * 2
          ? budget - _sefunProbeWindow
          : budget;
      final stream = await _resolveOnce(url, referer, legacy, loadBudget);
      if (!sefun) return stream;
      return _checkSefunMedia(stream, timeout - watch.elapsed);
    }

    try {
      try {
        return await attempt(timeout);
      } on PlatformException catch (error) {
        if (sefun) {
          kLog(
            '[7sefun] 首次解析未命中 ${error.code} '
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
            (sefun &&
                const {
                  'sefun_player_error',
                  'sefun_media_error',
                }.contains(error.code));
        if (_closed || remaining < const Duration(seconds: 2) || !retryable) {
          rethrow;
        }
        return await attempt(remaining);
      }
    } on TimeoutException {
      throw const ResolveException('WKWebView 解析超时');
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

  Future<ResolvedStream> _checkSefunMedia(
    ResolvedStream stream,
    Duration remaining,
  ) async {
    if (_closed || remaining <= Duration.zero) {
      throw const ResolveException('七色番解析已结束');
    }
    final budget = remaining < _sefunProbeWindow
        ? remaining
        : _sefunProbeWindow;
    final client = HttpClient()..connectionTimeout = budget;
    _mediaProbe = client;
    try {
      return await _probeSefunMedia(client, stream).timeout(budget);
    } on Exception catch (error) {
      if (error is PlatformException) rethrow;
      throw PlatformException(
        code: 'sefun_media_error',
        message: '七色番媒体服务器暂时无法连接',
      );
    } finally {
      if (identical(_mediaProbe, client)) _mediaProbe = null;
      client.close(force: true);
    }
  }

  static Future<ResolvedStream> _probeSefunMedia(
    HttpClient client,
    ResolvedStream stream,
  ) async {
    final original = Uri.parse(stream.url);
    if (looksLikeAdUrl(stream.url)) {
      throw PlatformException(
        code: 'sefun_media_error',
        message: '七色番暂未返回正片地址',
      );
    }
    final request = await client.getUrl(original);
    stream.headers.forEach((name, value) => request.headers.set(name, value));
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-63');
    final response = await request.close();
    final status = response.statusCode;
    if (status != HttpStatus.ok && status != HttpStatus.partialContent) {
      throw PlatformException(
        code: status == HttpStatus.tooManyRequests
            ? 'source_http_error'
            : 'sefun_media_error',
        message: '七色番媒体服务器返回 HTTP $status',
      );
    }

    final selected = response.redirects.fold(
      original,
      (uri, redirect) => uri.resolveUri(redirect.location),
    );
    if (looksLikeAdUrl(selected.toString())) {
      throw PlatformException(
        code: 'sefun_media_error',
        message: '七色番暂未返回正片地址',
      );
    }
    final mime = response.headers.contentType?.mimeType.toLowerCase() ?? '';
    var hls = mime.contains('mpegurl');
    var mp4 = mime == 'video/mp4';
    if (!hls && !mp4) {
      final bytes = <int>[];
      await for (final chunk in response) {
        bytes.addAll(chunk.take(12 - bytes.length));
        if (bytes.length >= 12) break;
      }
      final prefix = ascii.decode(bytes, allowInvalid: true);
      hls = prefix.startsWith('#EXTM3U');
      mp4 = prefix.length >= 8 && prefix.substring(4, 8) == 'ftyp';
    }
    if (!hls && !mp4) {
      throw PlatformException(
        code: 'sefun_media_error',
        message: '七色番未返回可播放的媒体',
      );
    }
    return ResolvedStream(
      url: selected.toString(),
      type: hls ? 'application/x-mpegURL' : 'video/mp4',
      headers: stream.headers,
      via: stream.via,
      expiresAtMs: stream.expiresAtMs,
    );
  }

  Future<ResolvedStream> _resolveOnce(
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
              if (sefun) sefunMediaScript,
              xfdmWebPlaybackScript,
              _mediaResponses,
              _muteBeforePlay,
              'if (!window.__kchanXfdm) {\n'
                  '${legacy ? legacyIframeScript : kazumiSniffScript}\n}',
              iframeHookScript,
              muteMediaScript,
            ].join('\n'),
            // The generic scan clicks episode links on 7sefun, replacing the
            // requested episode before its embedded player can finish loading.
            'scanScript': sefun ? '' : _scanScript,
          })
          .timeout(timeout + const Duration(seconds: 2));
      final media = result?['url'];
      final hls = result?['hls'] == true;
      final mp4 = result?['type'] == 'video/mp4';
      final page = result?['referer'];
      final ua = result?['userAgent'];
      final expiry = (result?['expiresAtMs'] as num?)?.toInt();
      final uri = media is String ? Uri.tryParse(media) : null;
      if (_closed ||
          uri == null ||
          !['https', 'http'].contains(uri.scheme) ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          (!hls && !mp4 && !isMediaUrl(uri.toString()))) {
        throw const ResolveException('WKWebView 未取得可播放地址');
      }
      if (expiry != null &&
          expiry <= DateTime.now().millisecondsSinceEpoch + 1500) {
        throw PlatformException(code: 'expired', message: '播放地址已过期');
      }

      return ResolvedStream(
        url: uri.toString(),
        type: hls ? 'application/x-mpegURL' : 'video/mp4',
        headers: {
          if (page is String && page.isNotEmpty) 'Referer': page,
          if (ua is String && ua.isNotEmpty) 'User-Agent': ua,
        },
        via: 'WKWebView',
        expiresAtMs: expiry,
      );
    } finally {
      if (_request == request) _request = null;
      await _cancelRequest(request);
    }
  }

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
  function report(url, contentType) {
    if (!url || !contentType) return;
    const type = contentType.split(';', 1)[0].trim().toLowerCase();
    if (type.endsWith('/mpegurl') || type.endsWith('/x-mpegurl') ||
        type === 'application/vnd.apple.mpegurl' || type === 'video/mp4') {
      KChanMedia.postMessage({url: url, type: type});
    }
  }
  const fetch = window.fetch;
  if (typeof fetch === 'function') {
    window.fetch = function (...args) {
      const response = fetch.apply(this, args);
      response.then((result) => {
        try {
          if (result.ok) report(result.url, result.headers.get('Content-Type'));
        } catch (_) {}
      }, () => {});
      return response;
    };
  }
  const send = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.send = function (...args) {
    this.addEventListener('load', () => {
      try {
        if (this.status >= 200 && this.status < 300) {
          report(this.responseURL, this.getResponseHeader('Content-Type'));
        }
      } catch (_) {}
    }, {once: true});
    return send.apply(this, args);
  };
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
