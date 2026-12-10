
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kchan/api/android_webview_resolver.dart' show isMediaUrl;
import 'package:kchan/api/kazumi_rules.dart';
import 'package:kchan/api/play_resolver.dart';

void main() {
  final all = RuleRegistry.fromJsonList(
    File('assets/rules/kazumi_rules.json').readAsStringSync(),
  );
  KazumiParser parser(String name) =>
      KazumiParser(all.singleWhere((rule) => rule.name == name));

  test('LMM uses the current search host and extracts only episode links', () {
    final lmm = parser('LMM');
    final results = lmm.parseSearch('''
      <div id="mdym"><div><h6 class="title"><a href="/vod/6909.html">胆大党</a></h6></div></div>
    ''');
    expect(results.single.url, 'https://www.lmm21.com/vod/6909.html');
    final detail = lmm.parseDetail('''
      <div class="module-player-list">
        <a href="/vod/6909.html">作品信息</a>
        <div class="scroll-content"><a href="/play/6909_1_1.html">第01集</a>
        <a href="/play/6909_1_2.html">第02集</a></div>
      </div>
    ''');
    expect(detail.roads.single.episodes.map((episode) => episode.sort), [1, 2]);
    expect(detail.roads.single.episodes.first.url, 'https://www.lmm21.com/play/6909_1_1.html');
  });

  test('TvTFun numbers the episodes from the selected watch page', () {
    final tv = parser('TvTFun');
    final search = tv.parseSearchJson('''
      {"data":{"items":[{"name":"葬送的芙莉莲","slug":"400602"},
      {"name":"葬送的芙莉莲 第二季","slug":"515759"}]}}
    ''');
    expect(search.first.url, 'https://www.tvtfun.net/watch/400602/1');
    expect(search.last.url, 'https://www.tvtfun.net/watch/515759/1');
    final season = tv.parseDetail('''
      <ol class="tvt-watch-episodes"><li><a href="/watch/400602/1">第1集</a></li>
      <li><a href="/watch/400602/2">第2集</a></li></ol>
      <ol class="related"><li><a href="/watch/515759/1">第1集</a></li></ol>
    ''');
    expect(season.allEpisodes.map((episode) => episode.sort), [1, 2]);
    expect(season.allEpisodes.last.url, 'https://www.tvtfun.net/watch/400602/2');
  });

  test('LMM tries its declared player with the episode referer before the original page', () async {
    const page = 'https://www.lmm21.com/play/6909_1_1.html';
    final client = MockClient((request) async {
      expect(request.url.toString(), page);
      return http.Response(
        '<script>var player_aaaa={"from":"vxdev","encrypt":0,"url":"1071_sample_episode"};</script>',
        200,
      );
    });
    addTearDown(client.close);
    final web = _LmmWebView();
    final stream = await PlayResolver(webview: web, httpClient: client)
        .resolveEpisode(episodeUrl: page, rule: all.singleWhere((rule) => rule.name == 'LMM'));
    expect(web.opened.length, 2);
    final direct = Uri.parse(web.opened.first.url);
    expect(direct.host, 'yun.92cj.com');
    expect(direct.queryParameters['vid'], '1071_sample_episode');
    expect(direct.queryParameters['referer'], page);
    expect(web.opened.first.referer, page);
    expect(web.opened.last.url, page);
    expect(stream.url, 'https://cdn.test/episode.mp4');
  });

  test('LMM reuses prepared episode metadata and falls back to the site player', () async {
    const page = 'https://www.lmm21.com/play/6909_1_2.html';
    final rule = all.singleWhere((rule) => rule.name == 'LMM');
    final requests = <Uri>[];
    final client = MockClient((request) async {
      requests.add(request.url);
      return http.Response(
        '<script>var player_aaaa={"from":"vxdev","encrypt":0,"url":"1071_ep02_sample"};</script>',
        200,
      );
    });
    addTearDown(client.close);
    final web = _LmmWebView();
    final resolver = PlayResolver(webview: web, httpClient: client);
    final prepared = await resolver.prepareLmmPlayer(page, rule);
    expect(prepared, isNotNull);
    expect(web.opened, isEmpty);
    expect(requests, [Uri.parse(page)]);

    final stream = await resolver.resolveEpisode(
      episodeUrl: page,
      rule: rule,
      preparedLmmPlayer: prepared,
    );
    expect(requests, [Uri.parse(page)]);
    expect(web.opened.first, (url: prepared!, referer: page));
    expect(web.opened.last.url, page);
    expect(stream.url, 'https://cdn.test/episode.mp4');
  });

  test('Giri keeps a signed MP4 direct and uses Atom for opaque episodes', () {
    final giri = parser('giriGiriLove');
    const mp4 = 'https://cdn.test/ep01.MP4?token=a%252Fb';
    final detail = giri.parseDetailJson(jsonEncode({
      'info': {
        'vod_play_from': 'chs',
        'vod_play_url': '01\$$mp4#02\$opaque-id',
      },
    }), source: '400602');
    expect(detail.allEpisodes.first.url, mp4);
    final atom = Uri.parse(detail.allEpisodes.last.url);
    expect(atom.host, 'pl.girigirilove.com');
    expect(atom.queryParameters, {'key': '0', 'url': 'opaque-id'});
  });
  test('Giri unwraps old Atom links without treating the page as a playlist', () async {
    final giri = all.singleWhere((rule) => rule.name == 'giriGiriLove');
    final client = MockClient((_) async => throw StateError('Unexpected HTTP request'));
    addTearDown(client.close);
    const mp4 = 'https://cdn.test/01.mp4?preview=list.m3u8&token=a%252Fb';
    const playlist = 'https://cdn.test/02.m3u8?token=a%252Fb&other=1';
    String atom(String source) => Uri.https(
      'pl.girigirilove.com', '/addons/aplyer/atom.php', {'key': '0', 'url': source},
    ).toString();
    final browser = _FixtureWebView((url) {
      expect(url, atom(playlist));
      return const ResolvedStream(url: playlist, type: hlsMediaType);
    });
    final resolver = PlayResolver(webview: browser, httpClient: client);
    for (final (url, isHls) in [(mp4, false), (playlist, true)]) {
      expect(isMediaUrl(atom(url)), isFalse);
      final stream = await resolver.resolveEpisode(episodeUrl: atom(url), rule: giri);
      expect(stream.urlForRule(giri), url);
      expect(stream.isHls, isHls);
    }
  });

  test('Giri only changes an ambiguous playlist when the bytes prove MP4', () async {
    final giri = all.singleWhere((rule) => rule.name == 'giriGiriLove');
    final page = Uri.https('pl.girigirilove.com', '/addons/aplyer/atom.php', {
      'key': '0',
      'url': 'opaque-episode',
    }).toString();
    const media = 'https://cdn.test/media?format=m3u8&token=a%252Fb';
    for (final (body, isHls) in [
      ([0, 0, 0, 24, 102, 116, 121, 112], false),
      (utf8.encode('#EXTM3U\n#EXTINF:2,\na.ts'), true),
    ]) {
      var requests = 0;
      final client = MockClient((request) async {
        requests++;
        expect(request.url.toString(), media);
        expect(request.headers['Range'], 'bytes=0-63');
        return http.Response.bytes(body, 206);
      });
      addTearDown(client.close);
      final browser = _FixtureWebView((url) {
        expect(url, page);
        return const ResolvedStream(url: media, type: hlsMediaType);
      });
      final stream = await PlayResolver(webview: browser, httpClient: client)
          .resolveEpisode(episodeUrl: page, rule: giri);
      expect(requests, 1);
      expect(stream.urlForRule(giri), media);
      expect(stream.isHls, isHls);
    }
  });
}

class _LmmWebView implements WebViewResolver {
  final opened = <({String url, String referer})>[];

  @override
  bool get available => true;

  @override
  Future<ResolvedStream> resolve(
    String url, {
    String referer = '',
    bool legacy = false,
    Duration timeout = const Duration(seconds: 25),
  }) async {
    opened.add((url: url, referer: referer));
    if (opened.length == 1) throw const ResolveException('test player fallback');
    return const ResolvedStream(url: 'https://cdn.test/episode.mp4');
  }
}


class _FixtureWebView implements WebViewResolver {
  _FixtureWebView(this.respond);

  final ResolvedStream Function(String) respond;

  @override
  bool get available => true;

  @override
  Future<ResolvedStream> resolve(
    String url, {
    String referer = '',
    bool legacy = false,
    Duration timeout = const Duration(seconds: 25),
  }) async => respond(url);
}
