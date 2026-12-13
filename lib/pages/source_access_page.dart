import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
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
  http.Client? captchaClient,
}) async {
  final entry = Uri.tryParse(url);
  if (!trustedSite(source, entry) ||
      challenge != null &&
          (source != challenge.name || entry != challenge.entry)) {
    return false;
  }
  final inline = challenge?.inlineCaptcha;
  if (inline != null) {
    return await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => InlineCaptchaDialog(
            challenge: inline,
            client: captchaClient,
          ),
        ) ==
        true;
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

/// Native K酱 captcha dialog: shows only the site's captcha image and input
/// inside K酱 while K酱 keeps ownership of searching the anime.
class InlineCaptchaDialog extends StatefulWidget {
  const InlineCaptchaDialog({
    super.key,
    required this.challenge,
    this.client,
  });

  final InlineCaptchaChallenge challenge;
  final http.Client? client;

  @override
  State<InlineCaptchaDialog> createState() => _InlineCaptchaDialogState();
}

class _InlineCaptchaDialogState extends State<InlineCaptchaDialog> {
  late final InlineCaptchaSession _session;
  final _input = TextEditingController();
  final _focus = FocusNode();
  bool _submitting = false;
  bool _refreshing = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _session = InlineCaptchaSession(widget.challenge, client: widget.client);
  }

  @override
  void dispose() {
    _session.dispose();
    _input.dispose();
    _focus.dispose();
    super.dispose();
  }

  bool get _busy => _submitting || _refreshing;

  Future<void> _refresh() async {
    if (_busy) return;
    setState(() {
      _refreshing = true;
      _error = null;
    });
    final res = await _session.refresh();
    if (!mounted) return;
    if (res.passed) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _refreshing = false;
      if (res.ok) {
        _input.clear();
      } else if (res.message.isNotEmpty) {
        _error = res.message;
      }
    });
    _focus.requestFocus();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final code = _input.text.trim();
    if (code.isEmpty) {
      setState(() => _error = '请输入验证码');
      _focus.requestFocus();
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    final res = await _session.submit(code);
    if (!mounted) return;
    if (res.ok) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _submitting = false;
      _error = res.message.isNotEmpty ? res.message : '验证失败，请重试';
      if (res.refreshed) _input.clear();
    });
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final ch = widget.challenge;
    final subtitle = ch.keyword.isNotEmpty
        ? 'K酱正在为你搜索「${ch.keyword}」，请输入下方验证码继续。'
        : '请输入下方验证码，验证后 K酱将自动继续搜索。';

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(Icons.verified_user_outlined, size: 20, color: cs.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '${ch.source} · 安全验证',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    visualDensity: VisualDensity.compact,
                    onPressed: _submitting
                        ? null
                        : () => Navigator.of(context).pop(false),
                    icon: const Icon(Icons.close, size: 18),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                subtitle,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.45,
                ),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: _busy ? null : _refresh,
                      child: Container(
                        height: 68,
                        alignment: Alignment.center,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF7F7F7),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: cs.outlineVariant.withValues(alpha: .7),
                          ),
                        ),
                        child: _refreshing
                            ? const SizedBox(
                                width: 20,
                                height: 20,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : Image.memory(
                                _session.imageBytes,
                                height: 60,
                                fit: BoxFit.contain,
                                gaplessPlayback: true,
                              ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  TextButton.icon(
                    onPressed: _busy ? null : _refresh,
                    icon: const Icon(Icons.refresh, size: 18),
                    label: const Text('换一张'),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              TextField(
                controller: _input,
                focusNode: _focus,
                autofocus: true,
                enabled: !_submitting,
                keyboardType: ch.numeric
                    ? TextInputType.number
                    : TextInputType.text,
                inputFormatters: ch.numeric
                    ? [FilteringTextInputFormatter.digitsOnly]
                    : null,
                maxLength: ch.maxLength,
                textInputAction: TextInputAction.done,
                onChanged: (_) {
                  if (_error != null) setState(() => _error = null);
                },
                onSubmitted: (_) => _submit(),
                decoration: InputDecoration(
                  labelText: '验证码',
                  hintText: ch.numeric ? '输入 ${ch.maxLength} 位数字' : '输入图片中的验证码',
                  counterText: '',
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  style: theme.textTheme.bodySmall?.copyWith(color: cs.error),
                ),
              ],
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _submitting
                        ? null
                        : () => Navigator.of(context).pop(false),
                    child: const Text('取消'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _busy ? null : _submit,
                    child: _submitting
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('验证并继续'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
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
