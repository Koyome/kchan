import 'dart:async';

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
import 'play_resolver.dart';
import 'sefun_playback.dart';
import 'xfdm_web_playback.dart';

/// A player-page-scoped client for the native WKWebView. Closing the client
/// also prevents PlayResolver from loading further candidates after a switch.
class IosWebViewResolver implements WebViewResolver {
  static const _channel = MethodChannel('me.koyome.kchan/ios_resolver');
  static int _nextRequest = 0;
  int? _request;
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
      final limited = XfdmPlaybackRateLimit.active;
      if (limited != null) throw limited;
    }
    final watch = Stopwatch()..start();
    Future<ResolvedStream> attempt(Duration budget) =>
        _resolveOnce(url, referer, legacy, budget);
    try {
      try {
        return await attempt(timeout);
      } on PlatformException catch (error) {
        final remaining = timeout - watch.elapsed;
        if (_closed ||
            remaining < const Duration(seconds: 2) ||
            !const {
              'navigation_failed',
              'terminated',
              'expired',
            }.contains(error.code)) {
          rethrow;
        }
        return await attempt(remaining);
      }
    } on TimeoutException {
      throw const ResolveException('WKWebView 解析超时');
    } on PlatformException catch (error) {
      if (error.code == 'source_throttled') {
        final details = error.details;
        throw XfdmPlaybackRateLimit.fromResponse(
          details is Map ? (details['retryAfter'] as num?)?.toInt() : null,
        );
      }
      throw ResolveException(error.message ?? 'WKWebView 解析失败');
    }
  }

  Future<ResolvedStream> _resolveOnce(
    String url,
    String referer,
    bool legacy,
    Duration timeout,
  ) async {
    if (_closed) throw const ResolveException('WKWebView 解析已取消');
    final request = ++_nextRequest;
    _request = request;
    try {
      final result = await _channel
          .invokeMapMethod<String, Object?>('resolve', {
            'id': request,
            'url': url,
            'referer': referer,
            'timeoutMs': timeout.inMilliseconds,
            'startScript': [
              if (isSefunEpisode(url)) sefunMediaScript,
              xfdmWebPlaybackScript,
              _mediaResponses,
              _muteBeforePlay,
              'if (!window.__kchanXfdm) {\n'
                  '${legacy ? legacyIframeScript : kazumiSniffScript}\n}',
              iframeHookScript,
              muteMediaScript,
            ].join('\n'),
            'scanScript': _scanScript,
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
