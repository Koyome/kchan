import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../api/js_gate.dart';
import '../api/source_access.dart';
import '../api/video_sources.dart';

String? sourceAccessLabel(String source) => switch (source.toLowerCase()) {
  'milimili' || 'ciyuancheng' => '站点登录',
  'lmm' || 'mutefun' || 'xfdm' || 'aowu' || 'qifun' => '站点网址',
  _ => null,
};

Future<bool> openSourceAccess(
  BuildContext context,
  String source,
  String url, {
  SourceAccessRequired? challenge,
  RuleVideoSource? catalog,
}) async {
  final entry = Uri.tryParse(url);
  if (!trustedSite(source, entry) ||
      challenge != null &&
          (source != challenge.name || entry != challenge.entry)) {
    return false;
  }
  final form = _SourceAccessPage(
    entry: entry!,
    source: source,
    challenge: challenge,
    catalog: catalog,
  );
  if (challenge == null || challenge.action == SiteAction.signIn) {
    return await Navigator.of(
          context,
        ).push<bool>(MaterialPageRoute(builder: (_) => form)) ==
        true;
  }
  // Keep the source selector and its selected tab alive under the form.
  return await showModalBottomSheet<bool>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        enableDrag: false,
        clipBehavior: Clip.antiAlias,
        builder: (context) =>
            FractionallySizedBox(heightFactor: .92, child: form),
      ) ==
      true;
}

class _SourceAccessPage extends StatefulWidget {
  const _SourceAccessPage({
    required this.entry,
    required this.source,
    this.challenge,
    this.catalog,
  });
  final Uri entry;
  final String source;
  final SourceAccessRequired? challenge;
  final RuleVideoSource? catalog;

  @override
  State<_SourceAccessPage> createState() => _SourceAccessPageState();
}

class _SourceAccessPageState extends State<_SourceAccessPage> {
  late final WebViewController _controller;
  bool _closing = false;
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController();
    _initialize();
  }

  Future<void> _initialize() async {
    try {
      await _controller.setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) {
            if (request.isMainFrame &&
                !trustedSite(widget.source, Uri.tryParse(request.url))) {
              return NavigationDecision.prevent;
            }
            return NavigationDecision.navigate;
          },
          onPageStarted: (_) {
            if (!mounted) return;
            setState(() {
              _loading = true;
              _error = null;
            });
          },
          onPageFinished: (url) async {
            if (!mounted) return;
            setState(() => _loading = false);
            if (widget.challenge?.action == SiteAction.image &&
                trustedSite(widget.source, Uri.tryParse(url))) {
              // Scroll the site's real form into the visible part of the sheet.
              // Do not change its fields, buttons, submission or validation.
              try {
                await _controller.runJavaScript(r'''(() => {
                const form = document.querySelector('form[action*="/captcha/verify"],.ds-verify-img,.mac_verify_img,input[name="verify"]');
                if (form) form.scrollIntoView({block:"center"});
              })()''');
              } catch (_) {}
            }
          },
          onWebResourceError: (error) {
            if (error.isForMainFrame == true) _failed();
          },
        ),
      );
      await _controller.setJavaScriptMode(JavaScriptMode.unrestricted);
      if (mounted) await _controller.loadRequest(widget.entry);
    } catch (_) {
      _failed();
    }
  }

  void _failed() {
    if (!mounted) return;
    setState(() {
      _loading = false;
      _error = '站点加载失败，请刷新重试';
    });
  }

  Future<String> _read(String script) async {
    final raw = (await _controller.runJavaScriptReturningResult(
      script,
    )).toString();
    final value = raw.startsWith('"') ? jsonDecode(raw) : raw;
    return value is String && value != 'null' ? value : '';
  }

  Future<void> _done() async {
    if (_closing) return;
    setState(() => _closing = true);
    try {
      final url = await _controller.currentUrl();
      final page = Uri.tryParse(url ?? '');
      if (!trustedSite(widget.source, page)) {
        _failed();
        return;
      }
      final origin = jsonEncode(page!.origin);
      final access = widget.challenge;
      // The original form (including its image, input, CSRF data and
      // submission) stays in the site's WebView. Read only the result list.
      if (access != null &&
          access.action != SiteAction.signIn &&
          widget.catalog != null &&
          page.origin == widget.entry.origin) {
        final html = await _read('''(() => {
          if (location.origin !== $origin || !document.body) return '';
          if ([...document.querySelectorAll('input[type=password]')].some(e => e.getClientRects().length)) return '';
          const copy = document.body.cloneNode(true);
          for (const el of copy.querySelectorAll('script,style,input,textarea,select,iframe,noscript')) el.remove();
          return '<title>'+document.title+'</title>'+copy.outerHTML;
        })()''');
        if (!mounted || url != await _controller.currentUrl()) return;
        if (accessForResponse(widget.catalog!.rule, url!, html) != null) {
          if (mounted) setState(() => _error = '站点尚未确认验证，请在网页中提交后再试');
          return;
        }
        if (page.path == widget.entry.path &&
            widget.entry.queryParameters.entries.every(
              (e) => page.queryParameters[e.key] == e.value,
            )) {
          widget.catalog!.acceptSiteResult(access, html);
        }
      }
      // WKWebView and Android WebView own the persistent login session.
      // The existing HTTP bridge only receives site-visible same-origin data.
      final cookies = await _read(
        'location.origin === $origin ? document.cookie : ""',
      );
      if (url != await _controller.currentUrl()) return;
      if (cookies.isNotEmpty && !cookies.contains(RegExp(r'[\r\n]'))) {
        GateCookies.store(url!, cookies);
      } else {
        GateCookies.clear(url!);
      }
    } catch (_) {
      // The browser session can still be used if cookies are HttpOnly.
    } finally {
      if (mounted) setState(() => _closing = false);
    }
    if (mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final access = widget.challenge;
    return Scaffold(
      resizeToAvoidBottomInset: true,
      appBar: AppBar(
        titleSpacing: 0,
        title: Text(
          access?.label ??
              '${widget.source} · ${sourceAccessLabel(widget.source)}',
          style: const TextStyle(fontSize: 16),
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          IconButton(
            tooltip: '刷新站点',
            icon: const Icon(Icons.refresh),
            onPressed: _closing
                ? null
                : () => _controller.loadRequest(widget.entry),
          ),
          TextButton(
            onPressed: _closing || _loading ? null : _done,
            child: Text(access == null ? '完成' : '完成并重试'),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
              child: Text(
                '${widget.entry.host}   ${_error ?? access?.message ?? "在站点完成操作后点右上角「完成」"}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
            if (_loading || _closing)
              const LinearProgressIndicator(minHeight: 2),
            Expanded(child: WebViewWidget(controller: _controller)),
          ],
        ),
      ),
    );
  }
}
