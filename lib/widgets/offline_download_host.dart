import 'dart:async';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:webview_flutter/webview_flutter.dart'
    show WebViewController, WebViewWidget;

import '../api/android_webview_resolver.dart';
import '../api/ios_webview_resolver.dart';
import '../api/offline_downloads.dart';
import '../api/play_resolver.dart';
import '../api/playback_source_order.dart';
import '../api/resolver_platform.dart';

class OfflineDownloadHost extends StatefulWidget {
  const OfflineDownloadHost({super.key, required this.child});

  final Widget child;

  @override
  State<OfflineDownloadHost> createState() => _OfflineDownloadHostState();
}

class _OfflineDownloadHostState extends State<OfflineDownloadHost> {
  WebViewController? _controller;
  Future<void> _lastResolution = Future.value();

  @override
  void initState() {
    super.initState();
    OfflineDownloads.instance.setResolver(_resolve);
  }

  @override
  void dispose() {
    OfflineDownloads.instance.setResolver(null);
    super.dispose();
  }

  Future<ResolvedStream> _resolve(OfflineRequest request, OfflineCancel stop) {
    // The embedded browser belongs to one episode at a time. Media transfers
    // continue independently once each episode has its URL and headers.
    const empty = ResolvedStream(url: '');
    if (stop.cancelled || !mounted) return Future.value(empty);
    final cancelled = Completer<ResolvedStream>();
    stop.onCancel = () {
      if (!cancelled.isCompleted) cancelled.complete(empty);
    };
    final result = _lastResolution.then<ResolvedStream>((_) {
      if (stop.cancelled || !mounted) return empty;
      return _resolveEpisode(request, stop);
    });
    _lastResolution = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return Future.any([result, cancelled.future]);
  }

  Future<ResolvedStream> _resolveEpisode(
    OfflineRequest request,
    OfflineCancel stop,
  ) async {
    final ios = detectWebViewPlatform() == WebViewPlatform.ios;
    final resolver = createWebViewResolver(
      iosResolver: ios ? IosWebViewResolver() : null,
      preferHls: !isDirectVideoSource(request.rule.name) &&
          !isMp4PlaybackSource(request.rule.name, [request.page]),
      forwardRequestHeaders: true,
      androidControllerFactory: () {
        if (!mounted || stop.cancelled) {
          throw StateError('Offline resolution stopped');
        }
        if (_controller == null) {
          setState(() => _controller = WebViewController());
        }
        return _controller!;
      },
    );
    final client = http.Client();
    stop.onCancel = () {
      client.close();
      if (resolver is AndroidWebViewResolver) resolver.close();
      if (resolver is IosWebViewResolver) unawaited(resolver.close());
    };
    try {
      return await PlayResolver(
        webview: resolver,
        iosPlayback: ios,
        httpClient: client,
        isCancelled: () => stop.cancelled || !mounted,
      ).resolveEpisode(
        episodeUrl: request.page,
        rule: request.rule,
        webviewTimeout: Duration(seconds: ios && isIosDirectPlaybackPage(request.page) ? 28 : 25),
        download: true,
        refreshDownload: stop.refreshSource,
      );
    } finally {
      stop.onCancel = null;
      client.close();
      if (resolver is AndroidWebViewResolver) resolver.close();
      if (resolver is IosWebViewResolver) await resolver.close();
      if (mounted && _controller != null) setState(() => _controller = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    return Stack(
      textDirection: TextDirection.ltr,
      fit: StackFit.expand,
      children: [
        if (controller != null)
          Positioned(
            left: 0,
            bottom: 0,
            width: 2,
            height: 2,
            child: IgnorePointer(child: WebViewWidget(controller: controller)),
          ),
        widget.child,
      ],
    );
  }
}
