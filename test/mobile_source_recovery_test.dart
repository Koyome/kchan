import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kchan/api/android_webview_resolver.dart' show isMediaUrl;
import 'package:kchan/api/giri_playback.dart';
import 'package:kchan/api/kazumi_rules.dart';
import 'package:kchan/api/play_resolver.dart';
import 'package:kchan/api/resolve_gate.dart';
import 'package:kchan/api/sefun_playback.dart';
import 'package:kchan/api/xfdm_web_playback.dart';

const sefunPage = 'https://www.7sefun.top/vodplay/1234-1-2.html';
const atom = 'https://pl.girigirilove.com/addons/aplyer/atom.php?key=0&url=';
const xfdmPage = 'https://next.xifanacg.com/anime/26/play/329';
const moonPage = 'https://www.moonci.com/anime/228/play/2-1.html';
const media = 'https://cdn.test/show.mp4?sign=xy%252Fa+b&preview=x.m3u8';
const good = ResolvedStream(url: media);
KazumiRule rule(String name) =>
    KazumiRule(api: '9', name: name, baseURL: 'https://example.test/');

class _Browser implements WebViewResolver {
  _Browser(this.next);
  final ResolvedStream Function(String, int) next;
  final urls = <String>[];
  final limits = <Duration>[];

  @override
  bool get available => true;

  @override
  Future<ResolvedStream> resolve(
    String url, {
    String referer = '',
    bool legacy = false,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    urls.add(url);
    limits.add(timeout);
    return next(url, urls.length);
  }
}

void main() {
  setUp(ResolveGate.instance.resetForTest);
  tearDown(ResolveGate.instance.resetForTest);

  test(
    'Giri preserves old raw, encoded, and twice wrapped episode URLs',
    () async {
      final web = _Browser((_, _) => throw StateError('unexpected document'));
      final resolver = PlayResolver(webview: web);
      final giri = rule('giriGiriLove');
      for (final wrapped in [
        media,
        Uri.encodeComponent(media),
        Uri.encodeComponent(Uri.encodeComponent(media)),
      ]) {
        final page = '$atom$wrapped';
        expect(isMediaUrl(page), isFalse);
        expect(giriEpisodeMp4Url(page), media);
        final stream = await resolver.resolveEpisode(
          episodeUrl: page,
          rule: giri,
          download: true,
        );
        expect(stream.urlForRule(giri), media);
        expect(stream.isHls, isFalse);
      }
      expect(web.urls, isEmpty);
      expect(giriEpisodeMp4Url('${atom}opaque'), isNull);
      expect(giriEpisodeMp4Url('${atom}https://cdn.test/init.mp4'), isNull);
    },
  );

  test(
    'Giri retains the declared HLS playlist if Atom yields no stream',
    () async {
      const playlist = 'https://cdn.test/show.m3u8?token=ab%252F';
      final page = '$atom${Uri.encodeComponent(playlist)}';
      final web = _Browser((_, _) => throw const ResolveException('timeout'));
      final stream = await PlayResolver(
        webview: web,
      ).resolveEpisode(episodeUrl: page, rule: rule('giriGiriLove'));
      expect(stream.url, playlist);
      expect(stream.isHls, isTrue);
      expect(web.urls, [page]);
    },
  );

  test('7sefun stays on the selected episode and discards fragments', () {
    final episode = Uri.parse(sefunPage);
    expect(
      isSefunNavigationPage(episode.replace(query: 'v=2'), episode: episode),
      isTrue,
    );
    expect(
      isSefunNavigationPage(episode.resolve('1234-1-3.html'), episode: episode),
      isFalse,
    );
    expect(
      isSefunNavigationPage(
        Uri.parse('https://dp.no3acg.com/'),
        episode: episode,
      ),
      isTrue,
    );
    expect(isMediaUrl('https://cdn.test/init.mp4?t=1'), isFalse);
    expect(isMediaUrl('https://cdn.test/frag.m4s'), isFalse);
    expect(isMediaUrl('blob:https://cdn.test/frag.mp4'), isFalse);
    expect(isMediaUrl('$sefunPage?hint=foo.mp4'), isFalse);
  });

  test(
    'MoonCI uses its own wrapper then the same episode after HTTP 400',
    () async {
      final client = MockClient((request) async {
        expect(request.url.toString(), moonPage);
        return http.Response(
          '<script>var player_aaaa=${jsonEncode({'from': 'X_1', 'url': xfdmPage, 'url_next': '/anime/228/play/2-2.html'})};</script>',
          200,
        );
      });
      addTearDown(client.close);
      final web = _Browser((url, index) {
        if (index == 1) throw const SourcePageException('MoonCI HTTP 400');
        return good;
      });
      final stream =
          await PlayResolver(
            webview: web,
            iosPlayback: true,
            httpClient: client,
          ).resolveEpisode(
            episodeUrl: moonPage,
            rule: rule('moonci'),
            webviewTimeout: const Duration(seconds: 12),
          );
      expect(web.urls, hasLength(2));
      expect(moonciDeclaredEpisode(web.urls.first), xfdmPage);
      expect(web.urls.last, xfdmPage);
      expect(web.limits.first, lessThanOrEqualTo(const Duration(seconds: 6)));
      expect(stream.url, media);
      expect(
        moonciDeclaredEpisode('https://www.moonci.com/player/?next=$xfdmPage'),
        isNull,
      );
      expect(
        moonciDeclaredEpisode('https://other.test/player/?url=$xfdmPage'),
        isNull,
      );
    },
  );

  for (final (name, page) in [
    ('7sefun', sefunPage),
    ('giriGiriLove', '${atom}opaque'),
    ('xfdm', xfdmPage),
    ('xfdmnext', xfdmPage),
  ]) {
    test(
      '$name retries one empty or expired same-episode result within budget',
      () async {
        for (final fail in [
          const ResolvedStream(url: ''),
          const ResolvedStream(url: media, expiresAtMs: 1),
        ]) {
          final web = _Browser((_, index) => index == 1 ? fail : good);
          final stream = await PlayResolver(webview: web).resolveEpisode(
            episodeUrl: page,
            rule: rule(name),
            webviewTimeout: const Duration(seconds: 9),
          );
          expect(web.urls, [page, page]);
          expect(web.limits.last, lessThanOrEqualTo(web.limits.first));
          expect(stream.urlForRule(rule(name)), media);
          expect(stream.isHls, isFalse);
        }
      },
    );
  }
  test(
    'cancellation prevents a stale resolution from reopening the page',
    () async {
      var cancelled = false;
      final web = _Browser((_, _) {
        cancelled = true;
        return good;
      });
      final stream = await PlayResolver(
        webview: web,
        isCancelled: () => cancelled,
      ).resolveEpisode(episodeUrl: sefunPage, rule: rule('7sefun'));
      expect(stream.isEmpty, isTrue);
      expect(web.urls, [sefunPage]);
    },
  );
  test(
    'a 429 on one page suppresses repeated navigation to that episode',
    () async {
      const limitedPage = 'https://next.xifanacg.com/anime/43/play/905';
      final web = _Browser((_, _) => good);
      final limit = XfdmPlaybackRateLimit.fromResponse(
        limitedPage,
        30,
        playbackApi: false,
      );
      await expectLater(
        PlayResolver(webview: web).resolveEpisode(
          episodeUrl: '$limitedPage/?from=history',
          rule: rule('xfdmnext'),
        ),
        throwsA(same(limit)),
      );
      expect(web.urls, isEmpty);
      expect(XfdmPlaybackRateLimit.activeFor(xfdmPage), isNull);
    },
  );
  test('no second request for a real denial or rate limit', () async {
    final denied = _Browser(
      (_, _) => throw const SourcePageException('HTTP 403'),
    );
    await expectLater(
      PlayResolver(
        webview: denied,
      ).resolveEpisode(episodeUrl: xfdmPage, rule: rule('xfdmnext')),
      throwsA(isA<SourcePageException>()),
    );
    expect(denied.urls, [xfdmPage]);
    final limited = _Browser(
      (_, _) => throw XfdmPlaybackRateLimit(
        DateTime.now().add(const Duration(seconds: 30)),
        playbackApi: true,
      ),
    );
    await expectLater(
      PlayResolver(
        webview: limited,
      ).resolveEpisode(episodeUrl: xfdmPage, rule: rule('xfdmnext')),
      throwsA(isA<XfdmPlaybackRateLimit>()),
    );
    expect(limited.urls, [xfdmPage]);
  });
}
