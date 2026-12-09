
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../api/js_gate.dart';

String? sourceAccessLabel(String source) => switch (source.toLowerCase()) {
  'lmm' => '验证搜索',
  'milimili' => '站点登录',
  _ => null,
};

Future<bool> openSourceAccess(
  BuildContext context,
  String source,
  String url,
) async {
  final entry = Uri.tryParse(url);
  if (entry == null || entry.scheme != 'https' || entry.userInfo.isNotEmpty) {
    return false;
  }
  final allowed = switch (source.toLowerCase()) {
    'lmm' => const {'www.lmm21.com', 'lmm21.com'},
    'milimili' => const {'www.milimili.moe', 'milimili.moe'},
    _ => const <String>{},
  };
  if (!allowed.contains(entry.host)) return false;
  return (await Navigator.of(context).push<bool>(MaterialPageRoute(
    builder: (_) => _SourceAccessPage(
      entry: entry,
      hosts: allowed,
      title: '$source · ${sourceAccessLabel(source)}',
    ),
  ))) == true;
}

class _SourceAccessPage extends StatefulWidget {
  const _SourceAccessPage({required this.entry, required this.hosts, required this.title});

  final Uri entry;
  final Set<String> hosts;
  final String title;

  @override
  State<_SourceAccessPage> createState() => _SourceAccessPageState();
}

class _SourceAccessPageState extends State<_SourceAccessPage> {
  late final WebViewController _controller;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(NavigationDelegate(
        onNavigationRequest: (request) {
          final uri = Uri.tryParse(request.url);
          if (request.isMainFrame &&
              (uri?.scheme != 'https' || !widget.hosts.contains(uri?.host))) {
            return NavigationDecision.prevent;
          }
          return NavigationDecision.navigate;
        },
        onPageFinished: (_) => _readSiteCookies(),
      ))
      ..loadRequest(widget.entry);
  }

  Future<void> _readSiteCookies() async {
    try {
      final page = await _controller.currentUrl();
      if (page == null || !widget.hosts.contains(Uri.tryParse(page)?.host)) return;
      final raw = await _controller.runJavaScriptReturningResult('document.cookie');
      if (page != await _controller.currentUrl()) return;
      var cookie = raw.toString();
      if (cookie.startsWith('"')) {
        final value = jsonDecode(cookie);
        if (value is! String) return;
        cookie = value;
      }
      if (cookie.isNotEmpty && !cookie.contains(RegExp(r'[\r\n]'))) {
        GateCookies.store(page, cookie);
      }
    } catch (_) {
      // The WebView still shares its own persistent session with the resolver.
    }
  }

  Future<void> _done() async {
    if (_closing) return;
    _closing = true;
    await _readSiteCookies();
    if (mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(widget.title),
      actions: [TextButton(onPressed: _done, child: const Text('完成'))],
    ),
    body: WebViewWidget(controller: _controller),
  );
}
