import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'js_gate.dart';
import 'kazumi_rules.dart';

const milimiliSignInMessage =
    'MiliMili 需要登录。请到「我的 → 设置 → 播放线路 → 线路大类」，点击 milimili 的网址登录，完成后重试。';

enum SiteAction { signIn, image, verify, catalog }

/// Trusted destinations for visible, user-controlled site forms. A remote
/// rule, redirect or search result cannot add hosts to this list.
const _hosts = <String, Set<String>>{
  'milimili': {'www.milimili.moe', 'milimili.moe'},
  'lmm': {'www.lmm21.com', 'lmm21.com'},
  'ciyuancheng': {'www.cycani.org', 'cycani.org'},
  'mutefun': {'www.mutedm.com', 'mutedm.com'},
  'xfdm': {'anime.xifanacg.com'},
  'aowu': {'www.aowu.tv', 'aowu.tv'},
  'qifun': {'www.qifun.cc', 'qifun.cc'},
};

const _defaultCaptchaUa =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

bool trustedSite(String name, Uri? page) =>
    page != null &&
    page.scheme == 'https' &&
    page.port == 443 &&
    page.userInfo.isEmpty &&
    _hosts[name.toLowerCase()]?.contains(page.host) == true;

/// Parses a `Cookie` request header (`a=1; b=2`) into key-value pairs.
Map<String, String> parseCookieHeader(String? raw) {
  final out = <String, String>{};
  if (raw == null || raw.trim().isEmpty) return out;
  for (final part in raw.split(';')) {
    final idx = part.indexOf('=');
    if (idx <= 0) continue;
    final key = part.substring(0, idx).trim();
    final value = part.substring(idx + 1).trim();
    if (key.isEmpty ||
        key.contains(RegExp(r'[\r\n]')) ||
        value.contains(RegExp(r'[\r\n]'))) {
      continue;
    }
    out[key] = value;
  }
  return out;
}

/// Parses one or more comma-joined `Set-Cookie` headers while preserving
/// commas inside `Expires=Day, DD Mon YYYY HH:MM:SS GMT`.
Map<String, String> parseSetCookies(String? rawHeader) {
  final out = <String, String>{};
  if (rawHeader == null || rawHeader.trim().isEmpty) return out;
  final chunks = rawHeader.split(RegExp(r',(?=\s*[^;=,\s]+=)'));
  for (final chunk in chunks) {
    final pair = chunk.split(';').first.trim();
    final idx = pair.indexOf('=');
    if (idx <= 0) continue;
    final key = pair.substring(0, idx).trim();
    final value = pair.substring(idx + 1).trim();
    if (key.isEmpty ||
        key.contains(RegExp(r'[\r\n]')) ||
        value.contains(RegExp(r'[\r\n]'))) {
      continue;
    }
    out[key] = value;
  }
  return out;
}

String formatCookieHeader(Map<String, String> cookies) =>
    cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');

String? _headerCaseInsensitive(Map<String, String> headers, String key) {
  final target = key.toLowerCase();
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() == target) return entry.value;
  }
  return null;
}

Uint8List? decodeDataUriImage(String dataUri) {
  final m = RegExp(
    r'^data:image/[a-zA-Z0-9.+-]+;base64,([A-Za-z0-9+/=\s]+)$',
  ).firstMatch(dataUri.trim());
  if (m == null) return null;
  try {
    final bytes = base64Decode(m.group(1)!.replaceAll(RegExp(r'\s+'), ''));
    return bytes.isEmpty ? null : bytes;
  } catch (_) {
    return null;
  }
}

/// Site-issued image captcha rendered natively inside K酱 so the user only
/// types the captcha while K酱 handles searching the target anime.
class InlineCaptchaChallenge {
  const InlineCaptchaChallenge({
    required this.source,
    required this.entry,
    required this.verifyUri,
    required this.refreshUri,
    required this.csrfToken,
    required this.scene,
    required this.challengeId,
    required this.imageBytes,
    required this.cookies,
    this.keyword = '',
    this.userAgent = _defaultCaptchaUa,
    this.maxLength = 5,
    this.numeric = true,
  });

  final String source;
  final Uri entry;
  final Uri verifyUri;
  final Uri refreshUri;
  final String csrfToken;
  final String scene;
  final String challengeId;
  final Uint8List imageBytes;
  final Map<String, String> cookies;
  final String keyword;
  final String userAgent;
  final int maxLength;
  final bool numeric;
}

class InlineCaptchaVerifyResult {
  const InlineCaptchaVerifyResult({
    required this.ok,
    this.message = '',
    this.refreshed = false,
  });

  final bool ok;
  final String message;
  final bool refreshed;
}

/// Manages a single manual in-app captcha verification flow against the
/// source site's own endpoints and stores the verified session cookies in
/// [GateCookies] for subsequent K酱 searches.
class InlineCaptchaSession {
  InlineCaptchaSession(
    this.initial, {
    http.Client? client,
    void Function(String url, String cookie)? storeCookie,
  }) : _client = client ?? http.Client(),
       _ownsClient = client == null,
       _storeCookie = storeCookie ?? GateCookies.store,
       _cookies = Map<String, String>.from(initial.cookies),
       _csrfToken = initial.csrfToken,
       _scene = initial.scene,
       _challengeId = initial.challengeId,
       _imageBytes = initial.imageBytes;

  final InlineCaptchaChallenge initial;
  final http.Client _client;
  final bool _ownsClient;
  final void Function(String url, String cookie) _storeCookie;
  final Map<String, String> _cookies;
  String _csrfToken;
  String _scene;
  String _challengeId;
  Uint8List _imageBytes;

  String get challengeId => _challengeId;
  Uint8List get imageBytes => _imageBytes;
  Map<String, String> get cookies => Map<String, String>.unmodifiable(_cookies);

  Map<String, String> _jsonHeaders({bool includeOrigin = false}) => {
    'User-Agent': initial.userAgent,
    'Accept': 'application/json',
    'Referer': initial.entry.toString(),
    if (includeOrigin) 'Origin': initial.entry.origin,
    if (_csrfToken.isNotEmpty) 'X-CSRF-TOKEN': _csrfToken,
    if (_cookies.isNotEmpty) 'Cookie': formatCookieHeader(_cookies),
  };

  void _absorbCookies(Map<String, String> headers) {
    final parsed = parseSetCookies(_headerCaseInsensitive(headers, 'set-cookie'));
    if (parsed.isNotEmpty) _cookies.addAll(parsed);
  }

  void _persistVerifiedSession() {
    if (_cookies.isNotEmpty) {
      _storeCookie(initial.entry.toString(), formatCookieHeader(_cookies));
    }
  }

  Future<({bool reloaded, bool passed})> _reloadGatePage() async {
    if (!trustedSite(initial.source, initial.entry)) {
      return (reloaded: false, passed: false);
    }
    final res = await _client
        .get(
          initial.entry,
          headers: {
            'User-Agent': initial.userAgent,
            'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
            'Referer': '${initial.entry.origin}/',
            if (_cookies.isNotEmpty) 'Cookie': formatCookieHeader(_cookies),
          },
        )
        .timeout(const Duration(seconds: 12));
    _absorbCookies(res.headers);
    final body = utf8.decode(res.bodyBytes, allowMalformed: true);
    final next = _parseMuteFunInlineCaptcha(
      initial.source,
      initial.entry,
      body,
      responseHeaders: res.headers,
      existingCookies: _cookies,
      keyword: initial.keyword,
      userAgent: initial.userAgent,
    );
    if (next == null) {
      if (res.statusCode >= 200 &&
          res.statusCode < 300 &&
          !_gateTitle.hasMatch(body) &&
          !_imageForm.hasMatch(body)) {
        _persistVerifiedSession();
        return (reloaded: true, passed: true);
      }
      return (reloaded: false, passed: false);
    }
    _csrfToken = next.csrfToken;
    _scene = next.scene;
    _challengeId = next.challengeId;
    _imageBytes = next.imageBytes;
    _cookies.addAll(next.cookies);
    return (reloaded: true, passed: false);
  }

  /// Requests a fresh captcha image from the site. Returns `passed: true` if
  /// the site reports this session is already verified.
  Future<({bool ok, bool passed, String message})> refresh() async {
    if (!trustedSite(initial.source, initial.refreshUri)) {
      return (ok: false, passed: false, message: '不支持的验证地址');
    }
    try {
      final res = await _client
          .get(initial.refreshUri, headers: _jsonHeaders())
          .timeout(const Duration(seconds: 12));
      _absorbCookies(res.headers);
      if (res.statusCode == 419) {
        final state = await _reloadGatePage();
        return (
          ok: state.reloaded,
          passed: state.passed,
          message: state.reloaded ? '' : '验证码会话已过期，请关闭后重试',
        );
      }
      final raw = utf8.decode(res.bodyBytes, allowMalformed: true);
      final data = jsonDecode(raw);
      if (data is! Map<String, dynamic>) {
        return (ok: false, passed: false, message: '验证码响应格式异常');
      }
      if (res.statusCode < 200 || res.statusCode >= 300) {
        return (
          ok: false,
          passed: false,
          message: '${data['message'] ?? '刷新验证码失败，请重试'}',
        );
      }
      if (data['passed'] == true) {
        _persistVerifiedSession();
        return (ok: true, passed: true, message: '');
      }
      final nextId = '${data['id'] ?? ''}'.trim();
      final bytes = decodeDataUriImage('${data['image'] ?? ''}');
      if (nextId.isEmpty || bytes == null) {
        return (ok: false, passed: false, message: '无法解析新验证码图片');
      }
      _challengeId = nextId;
      _imageBytes = bytes;
      return (ok: true, passed: false, message: '');
    } catch (_) {
      return (ok: false, passed: false, message: '刷新验证码失败，请检查网络后重试');
    }
  }

  /// Submits the user's manually entered captcha answer to the site.
  Future<InlineCaptchaVerifyResult> submit(String rawAnswer) async {
    final answer = rawAnswer.trim();
    if (answer.isEmpty) {
      return const InlineCaptchaVerifyResult(ok: false, message: '请输入验证码');
    }
    if (!trustedSite(initial.source, initial.verifyUri)) {
      return const InlineCaptchaVerifyResult(ok: false, message: '不支持的验证地址');
    }
    try {
      final res = await _client
          .post(
            initial.verifyUri,
            headers: {
              ..._jsonHeaders(includeOrigin: true),
              'Content-Type': 'application/json',
            },
            body: jsonEncode({
              'scene': _scene,
              'id': _challengeId,
              'answer': answer,
            }),
          )
          .timeout(const Duration(seconds: 12));
      _absorbCookies(res.headers);
      if (res.statusCode >= 200 && res.statusCode < 300) {
        _persistVerifiedSession();
        return const InlineCaptchaVerifyResult(ok: true);
      }
      var msg = '验证码错误，请重试';
      try {
        final data = jsonDecode(utf8.decode(res.bodyBytes, allowMalformed: true));
        if (data is Map<String, dynamic> && '${data['message'] ?? ''}'.trim().isNotEmpty) {
          msg = '${data['message']}'.trim();
        }
      } catch (_) {}
      if (res.statusCode == 419) {
        final state = await _reloadGatePage();
        if (state.passed) {
          return const InlineCaptchaVerifyResult(ok: true);
        }
        return InlineCaptchaVerifyResult(
          ok: false,
          message: state.reloaded ? '验证码已过期，已刷新图片，请重新输入' : msg,
          refreshed: state.reloaded,
        );
      }
      final next = await refresh();
      if (next.passed) {
        return const InlineCaptchaVerifyResult(ok: true);
      }
      return InlineCaptchaVerifyResult(
        ok: false,
        message: msg,
        refreshed: next.ok,
      );
    } catch (_) {
      return const InlineCaptchaVerifyResult(
        ok: false,
        message: '提交验证失败，请检查网络后重试',
      );
    }
  }

  void dispose() {
    if (_ownsClient) _client.close();
  }
}

class SourceAccessRequired implements Exception {
  const SourceAccessRequired(
    this.name,
    this.entry,
    this.action, {
    this.inlineCaptcha,
    this.keyword = '',
  });
  final String name;
  final Uri entry;
  final SiteAction action;
  final InlineCaptchaChallenge? inlineCaptcha;
  final String keyword;
  String get label => switch (action) {
    SiteAction.signIn => '站点登录',
    SiteAction.image => '填写验证码',
    SiteAction.verify => '完成验证',
    SiteAction.catalog => '打开站内搜索',
  };
  String get message => switch (action) {
    SiteAction.signIn => milimiliSignInMessage,
    SiteAction.image => inlineCaptcha != null
        ? '请输入图片中的验证码，验证后 K酱将自动继续搜索。'
        : '请在下方填写站点图片验证码，验证后点「完成并重试」。',
    SiteAction.verify => '请在下方按站点提示完成验证，随后点「完成并重试」。',
    SiteAction.catalog => '等待站点显示搜索结果或选集列表后，点「完成并重试」。',
  };
  @override
  String toString() => '$name · $label';
}

final _gateTitle = RegExp(
  r'<title[^>]*>\s*(?:搜索验证|身份验证|安全验证|人机验证|访问验证|验证码)',
  caseSensitive: false,
);
final _imageForm = RegExp(
  r'''<(?:img|input|form)\b[^>]*(?:ds-verify-img|mac_verify_img|/captcha/verify|name\s*=\s*["'](?:captcha|verify|verifycode)["'])''',
  caseSensitive: false,
);

String _extractInputAttr(String html, String inputName) {
  final tagRe = RegExp(
    '''<input\\b[^>]*\\bname\\s*=\\s*["']${RegExp.escape(inputName)}["'][^>]*>''',
    caseSensitive: false,
  );
  final tag = tagRe.firstMatch(html)?.group(0);
  if (tag == null) return '';
  final val = RegExp(
    r'''\bvalue\s*=\s*["']([^"']*)["']''',
    caseSensitive: false,
  ).firstMatch(tag);
  return val?.group(1)?.trim() ?? '';
}

String _extractMetaCsrf(String html) {
  final tag = RegExp(
    r'''<meta\b[^>]*\bname\s*=\s*["']csrf-token["'][^>]*>''',
    caseSensitive: false,
  ).firstMatch(html)?.group(0);
  if (tag == null) return '';
  return RegExp(
        r'''\bcontent\s*=\s*["']([^"']+)["']''',
        caseSensitive: false,
      ).firstMatch(tag)?.group(1)?.trim() ??
      '';
}

InlineCaptchaChallenge? _parseMuteFunInlineCaptcha(
  String sourceName,
  Uri entry,
  String body, {
  Map<String, String> responseHeaders = const {},
  Map<String, String> existingCookies = const {},
  String keyword = '',
  String userAgent = _defaultCaptchaUa,
}) {
  if (sourceName.toLowerCase() != 'mutefun' || !trustedSite(sourceName, entry)) {
    return null;
  }
  final actionMatch = RegExp(
    r'''<form\b[^>]*\baction\s*=\s*["']([^"']*/captcha/verify[^"']*)["']''',
    caseSensitive: false,
  ).firstMatch(body);
  if (actionMatch == null) return null;
  final verifyUri = entry.resolve(actionMatch.group(1)!.trim());
  if (!trustedSite(sourceName, verifyUri)) return null;

  final imgMatch = RegExp(
    r'''<img\b[^>]*\bsrc\s*=\s*["'](data:image/[^"']+)["']''',
    caseSensitive: false,
  ).firstMatch(body);
  if (imgMatch == null) return null;
  final imageBytes = decodeDataUriImage(imgMatch.group(1)!);
  if (imageBytes == null) return null;

  final challengeId = _extractInputAttr(body, 'id');
  if (challengeId.isEmpty) return null;
  final sceneRaw = _extractInputAttr(body, 'scene');
  final scene = sceneRaw.isNotEmpty ? sceneRaw : 'search';
  final csrf = _extractMetaCsrf(body).isNotEmpty
      ? _extractMetaCsrf(body)
      : _extractInputAttr(body, '_token');

  final refreshUri = entry.resolveUri(
    Uri(path: '/captcha/challenge', queryParameters: {'scene': scene}),
  );
  if (!trustedSite(sourceName, refreshUri)) return null;

  final cookies = <String, String>{
    ...parseCookieHeader(GateCookies.forUrl(entry.toString())),
    ...existingCookies,
    ...parseSetCookies(_headerCaseInsensitive(responseHeaders, 'set-cookie')),
  };
  final kw = keyword.trim().isNotEmpty
      ? keyword.trim()
      : (entry.queryParameters['q'] ?? '').trim();

  return InlineCaptchaChallenge(
    source: sourceName,
    entry: entry,
    verifyUri: verifyUri,
    refreshUri: refreshUri,
    csrfToken: csrf,
    scene: scene,
    challengeId: challengeId,
    imageBytes: imageBytes,
    cookies: cookies,
    keyword: kw,
    userAgent: userAgent.isNotEmpty ? userAgent : _defaultCaptchaUa,
  );
}

SourceAccessRequired? accessForResponse(
  KazumiRule rule,
  String url,
  String body, {
  int status = 200,
  Map<String, String> responseHeaders = const {},
  String keyword = '',
  String userAgent = '',
}) {
  final uri = Uri.tryParse(url);
  final name = rule.name.toLowerCase();
  if (!trustedSite(name, uri)) return null;
  if (name == 'milimili') {
    if (status == 401 ||
        RegExp(
              r'''"code"\s*:\s*"unauthenticated"|请先登录|未登录|登录后即可观看''',
            ).hasMatch(body) &&
            (body.length < 4096 || body.contains('player-login-gate'))) {
      return SourceAccessRequired(
        rule.name,
        Uri.parse('https://milimili.moe/'),
        SiteAction.signIn,
      );
    }
    return null;
  }
  final image = _imageForm.hasMatch(body);
  final gate =
      _gateTitle.hasMatch(body) ||
      (name == 'lmm' && body.contains('smart-verify-btn')) ||
      (rule.antiCrawler.enabled &&
          body.contains('<') &&
          KazumiParser(rule).detectsCaptchaChallenge(body));
  if (!gate && !image) return null;
  final inline = image
      ? _parseMuteFunInlineCaptcha(
          rule.name,
          uri!,
          body,
          responseHeaders: responseHeaders,
          keyword: keyword,
          userAgent: userAgent,
        )
      : null;
  final kw = keyword.trim().isNotEmpty
      ? keyword.trim()
      : (uri!.queryParameters['q'] ?? '').trim();
  return SourceAccessRequired(
    rule.name,
    uri!,
    image ? SiteAction.image : SiteAction.verify,
    inlineCaptcha: inline,
    keyword: kw,
  );
}
