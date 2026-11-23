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
              _muteBeforePlay,
              legacy ? legacyIframeScript : kazumiSniffScript,
              iframeHookScript,
              muteMediaScript,
            ].join('\n'),
            'scanScript': _scanScript,
          })
          .timeout(timeout + const Duration(seconds: 2));
      final media = result?['url'];
      final hls = result?['hls'] == true;
      final page = result?['referer'];
      final ua = result?['userAgent'];
      final uri = media is String ? Uri.tryParse(media) : null;
      if (_closed ||
          uri == null ||
          !['https', 'http'].contains(uri.scheme) ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          (!hls && !isMediaUrl(uri.toString()))) {
        throw const ResolveException('WKWebView 未取得可播放地址');
      }

      return ResolvedStream(
        url: uri.toString(),
        type: hls ? 'application/x-mpegURL' : 'video/mp4',
        headers: {
          if (page is String && page.isNotEmpty) 'Referer': page,
          if (ua is String && ua.isNotEmpty) 'User-Agent': ua,
        },
        via: 'WKWebView',
      );
    } on TimeoutException {
      throw const ResolveException('WKWebView 解析超时');
    } on PlatformException catch (e) {
      throw ResolveException(e.message ?? 'WKWebView 解析失败');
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
$autoPlayScript
(function () {
  var read = function() { return $playerVarsScript };
  var vars = read();
  if (vars) KChanScan.postMessage(vars);
})();
''';
}
