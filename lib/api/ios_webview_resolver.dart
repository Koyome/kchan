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
import 'giri_playback.dart';
import 'media_response_observer.dart';
import 'play_resolver.dart';
import 'sefun_playback.dart';
import 'xfdm_web_playback.dart';

/// A player-page-scoped client for the native WKWebView. Closing the client
/// also prevents PlayResolver from loading further candidates after a switch.
class IosWebViewResolver implements WebViewResolver {
  IosWebViewResolver({this.sefunPlan});
  final SefunEpisodePlan? sefunPlan;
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
    final managed = sefunPlan?.selected == url && isSefunEpisode(url);
    final watch = Stopwatch()..start();
    Future<ResolvedStream> attempt(Duration budget, {bool retry = false}) async {
      // Only reserve a second navigation for an episode page that can
      // actually retry. A slow success is passed through immediately.
      var loadBudget = budget;
      if (!managed && !retry && isSefunEpisode(url) && budget >= const Duration(seconds: 14)) {
        loadBudget = budget * 2 ~/ 3;
      } else if (!managed && direct && budget > const Duration(seconds: 8)) {
        loadBudget = budget - const Duration(seconds: 2);
      }
      final (stream, verified) = await _resolveOnce(
        url,
        referer,
        legacy,
        loadBudget,
      );
      final candidate = PlayResolver.sanitizeMediaReferer(stream);
      if (isGiriPlayerPage(url) && isGiriPlayerPage(candidate.url)) {
        throw PlatformException(code: 'direct_media_error', message: 'Giri 播放器未返回本集视频');
      }
      if (looksLikeAdUrl(candidate.url, type: candidate.type)) {
        throw PlatformException(code: 'direct_media_error', message: '播放页暂未返回正片地址');
      }
      if (!direct || verified || (isGiriPlayerPage(url) &&
          (candidate.isHls || isProgressiveMp4Type(mediaTypeForPath(Uri.parse(candidate.url)))))) {
        return candidate;
      }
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
        final retryable = const {
          'navigation_failed', 'terminated', 'expired',
        }.contains(error.code) ||
            (direct && const {'sefun_player_error', 'direct_media_error'}
                .contains(error.code)) ||
            (isSefunEpisode(url) && error.code == 'timeout');
        if (!_closed && managed && retryable) {
          final backup = error.details;
          if (backup is String && sefunPlan?.primary == url &&
              const {'timeout', 'sefun_player_error'}.contains(error.code)) {
            sefunPlan?.consider(backup);
          }
          throw TransientPlaybackException(error.message ?? '七色番暂未返回本集视频');
        }
        if (_closed || remaining < const Duration(seconds: 2) || !retryable) {
          rethrow;
        }
        return await attempt(remaining, retry: true);
      }
    } on TimeoutException {
      if (managed && !_closed) {
        throw const TransientPlaybackException('七色番播放页暂未返回视频流');
      }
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
      if (error.code == 'source_login_required') {
        throw const SourcePageException(milimiliSignInMessage);
      }
      if (error.code == 'source_http_error') {
        throw SourcePageException(error.message ?? '播放页返回错误',
            statusCode: details is int ? details : null);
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
    if (looksLikeAdUrl(stream.url, type: stream.type)) {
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
        details: status,
      );
    }

    final selected = response.redirects.fold(
      original,
      (uri, redirect) => uri.resolveUri(redirect.location),
    );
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
    if (looksLikeAdUrl(selected.toString(), type: type)) {
      throw PlatformException(
        code: 'direct_media_error',
        message: '播放页暂未返回正片地址',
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
    final giri = isGiriPlayerPage(url);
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
            'adHosts': playbackAdHosts,
            if (isMilimiliWatchPage(url)) 'signInProbe': milimiliSignInVisible,
            'startScript': [
              if (sefun) sefunMediaScript,
              xfdmWebPlaybackScript,
              mediaResponseObserver,
              mediaElementObserver,
              _muteBeforePlay,
              'if (!window.__kchanXfdm) {\n'
                  '${legacy ? legacyIframeScript : kazumiSniffScript}\n}',
              iframeHookScript,
              muteMediaScript,
            ].join('\n'),
            // The generic scan clicks episode links on 7sefun, replacing the
            // requested episode before its embedded player can finish loading.
            'scanScript':
                sefun || giri || isMoonciPlaybackPage(url) || isXfdmPlayPage(url)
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
        if (!_closed && sefun && sefunPlan?.selected == url) {
          throw PlatformException(code: 'sefun_player_error', message: '七色番未取得可播放地址');
        }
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
      // The site already supplied this exact episode's file. Let AVPlayer
      // make the first request rather than spending up to 4s on a second GET.
      final issuedFile = isXfdmPlayPage(url) && result?['issued'] == true &&
          !stream.isHls && isProgressiveMp4Type(mediaTypeForPath(uri));
      final siteFile = sefun && result?['siteVideoElement'] == true &&
          !stream.isHls && isSefunDirectFile(stream.url);
      return (stream, result?['verified'] == true || issuedFile || siteFile);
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
