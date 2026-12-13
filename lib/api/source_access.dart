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

bool trustedSite(String name, Uri? page) =>
    page != null &&
    page.scheme == 'https' &&
    page.port == 443 &&
    page.userInfo.isEmpty &&
    _hosts[name.toLowerCase()]?.contains(page.host) == true;

class SourceAccessRequired implements Exception {
  const SourceAccessRequired(this.name, this.entry, this.action);
  final String name;
  final Uri entry;
  final SiteAction action;
  String get label => switch (action) {
    SiteAction.signIn => '站点登录',
    SiteAction.image => '填写验证码',
    SiteAction.verify => '完成验证',
    SiteAction.catalog => '打开站内搜索',
  };
  String get message => switch (action) {
    SiteAction.signIn => milimiliSignInMessage,
    SiteAction.image => '请在下方填写站点图片验证码，验证后点「完成并重试」。',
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

SourceAccessRequired? accessForResponse(
  KazumiRule rule,
  String url,
  String body, {
  int status = 200,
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
  return SourceAccessRequired(
    rule.name,
    uri!,
    image ? SiteAction.image : SiteAction.verify,
  );
}
