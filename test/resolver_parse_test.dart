// 播放解析的「解析逻辑」确定性单测 —— 不发网络请求
//
// 解析链分两段：
//   ① 把播放页抓下来            ← 网络（靠 IpPin / http 修复保证）
//   ② 从页面 HTML 里提取真实地址 ← 纯逻辑（本文件验证）
//
// ② 是决定「能不能解析出来」的核心。这里用真实站点的 HTML 形态做断言，
// 避免「网络通了但提取不出来」这种隐性失败。
//
//   flutter test test/resolver_parse_test.dart

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kchan/api/ios_webview_resolver.dart';
import 'package:kchan/api/kazumi_rules.dart';
import 'package:kchan/api/play_resolver.dart';
import 'package:kchan/api/video_sources.dart';
import 'package:kchan/api/resolve_gate.dart';

void main() {
  test(
    'hands a direct chapter API URL to playback and download intact',
    () async {
      final client = MockClient(
        (_) async => throw StateError('Unexpected HTTP request'),
      );
      addTearDown(client.close);
      final resolver = PlayResolver(
        webview: const UnsupportedWebViewResolver('fixture'),
        httpClient: client,
      );
      const rule = KazumiRule(
        name: 'giriGiriLove',
        baseURL: 'https://ani.girigirilove.com/',
        chapterMode: RuleMode.api,
      );
      for (final (path, hls) in [
        ('ad/movie.MP4?preview=sample.m3u8&token=a%252Fb', false),
        ('list.m3u8?file=movie.mp4&token=a%252Fb', true),
      ]) {
        final url = 'https://media.test/$path';
        for (final download in [false, true]) {
          final stream = await resolver.resolveEpisode(
            episodeUrl: url,
            rule: rule,
            download: download,
          );
          expect(stream.urlForRule(rule), url);
          expect(stream.isHls, hls);
          expect(stream.headers['Referer'], rule.baseURL);
        }
      }
    },
  );

  group('AppleCMS / MacPlayer 形态', () {
    // 这是最常见的番剧站播放页形态：地址被 percent-encode 后放在
    // player_aaaa 的 url 字段里，纯 HTTP 直接就能解出来（最快路径）。
    const htmlWithMacPlayer = '''
<!DOCTYPE html><html><head><title>葬送的芙莉莲 第01集</title></head><body>
<div id="player"></div>
<script type="text/javascript">
  var player_aaaa={"flag":"play","encrypt":0,"trysee":0,
  "url":"https%3A%2F%2Fvip.ffzy-play.com%2F20231007%2F1234%2Findex.m3u8",
  "from":"ffzy"};
</script>
</body></html>''';

    test('extractPlayerConfig 能取出 player_aaaa 配置', () {
      final cfg = DirectHttpResolver.extractPlayerConfig(htmlWithMacPlayer);
      // ignore: avoid_print
      print('extractPlayerConfig => $cfg');
      expect(cfg, isNotNull);
      expect(cfg!['url'], isNotNull);
    });

    test('decodePlayerUrl 能把 percent-encode 的地址还原成 m3u8', () {
      const raw =
          'https%3A%2F%2Fvip.ffzy-play.com%2F20231007%2F1234%2Findex.m3u8';
      final decoded = DirectHttpResolver.decodePlayerUrl(raw);
      // ignore: avoid_print
      print('decodePlayerUrl => $decoded');
      expect(decoded, startsWith('https://'));
      expect(decoded, contains('index.m3u8'));
      expect(decoded, isNot(contains('%2F')));
    });
  });

  group('scanMedia：从任意文本里扫媒体地址', () {
    test('能扫出 m3u8 / mp4，并跳过明显噪音', () {
      const text = '''
        随便一些文字
        var u = "https://vip.example.com/a/b/index.m3u8?token=abc";
        另一个: https://cdn.example.net/v/1080p.mp4
        无关: https://example.com/style.css
      ''';
      final hits = scanMedia(text);
      // ignore: avoid_print
      print('scanMedia => $hits');
      expect(
        hits.any((u) => u.contains('index.m3u8')),
        isTrue,
        reason: '必须能扫出 m3u8',
      );
      expect(hits.any((u) => u.contains('.mp4')), isTrue, reason: '必须能扫出 mp4');
      expect(hits.any((u) => u.contains('.css')), isFalse, reason: '样式表不是媒体地址');
    });
  });

  group('广告过滤', () {
    test('MP4 签名参数和目录不触发广告或 HLS 判定', () {
      const url = 'https://media.test/ad/episode.mp4?url=https://cdn.test/index.m3u8';
      expect(decodeVideoSource(url), url);
      expect(looksLikeAdUrl(url), isFalse);
      expect(const PlayInfo(url: url).isProgressiveMp4, isTrue);
      expect(const PlayInfo(url: url).isHls, isFalse);

      const opaque = 'https://media.test/clip?tag=advert&preview=sample.m3u8';
      expect(looksLikeAdUrl(opaque, type: 'video/mp4'), isFalse);
      expect(const ResolvedStream(url: opaque).isHls, isFalse);

      // An actual manifest still follows HLS even at a disguised .mp4 path.
      expect(const PlayInfo(url: url, type: hlsMediaType).isHls, isTrue);
      expect(looksLikeAdUrl(url, type: hlsMediaType), isTrue);
      expect(mediaTypeForUrl('https://media.test/proxy?url=episode.m3u8'), hlsMediaType);
    });

    test('adkwai 广告 mp4 必须被判为广告', () {
      const ad = 'https://v1.adkwai.com/video/adVideoLp/2024/01.mp4';
      expect(looksLikeAdUrl(ad), isTrue, reason: '实测这类地址能播但播的是广告，必须拦掉');
    });

    test('正常 CDN 的 m3u8 不能误判为广告', () {
      const normal = 'https://vip.ffzy-play.com/20231007/1234/index.m3u8';
      expect(looksLikeAdUrl(normal), isFalse);
    });
  });

  group('iframe 里藏地址的形态（jx 云播）', () {
    test('decodeVideoSource 能从 iframe src 的 query 里取回真实地址', () {
      // 形态：播放器 iframe 的 url 参数里套了一层 percent-encode
      const iframe =
          'https://player.example.com/?url=https%3A%2F%2Fcdn.example.com%2Fv%2Findex.m3u8';
      final decoded = decodeVideoSource(iframe);
      // ignore: avoid_print
      print('decodeVideoSource => $decoded');
      expect(decoded, contains('index.m3u8'));
      expect(hasNestedVideoSource(iframe), isTrue);
    });

    test('已是纯地址时不应再解包', () {
      const direct = 'https://cdn.example.com/v/index.m3u8';
      expect(decodeVideoSource(direct), direct);
      expect(hasNestedVideoSource(direct), isFalse);
    });
  });

  group('iOS 播放页解析', () {
    const moonPage = 'https://www.moonci.com/play/39-1-1.html';
    const nextPage = 'https://next.xifanacg.com/anime/3322/play/48082';
    const moon = KazumiRule(
      api: '9',
      name: 'moonci',
      baseURL: 'https://www.moonci.com/',
    );
    const next = KazumiRule(
      api: '8',
      name: 'xfdmnext',
      baseURL: 'https://next.xifanacg.com/',
    );
    const stream = ResolvedStream(
      url: 'https://cdn.example.test/live/index.m3u8',
    );
    const capsule = '<script>var player_aaaa={"url":"$nextPage"};</script>';

    setUp(ResolveGate.instance.resetForTest);
    tearDown(ResolveGate.instance.resetForTest);

    test('MoonCI 只取一次静态播放页，稀饭子页直接启动 WebView', () async {
      final requests = <Uri>[];
      final client = MockClient((request) async {
        requests.add(request.url);
        return http.Response(capsule, 200);
      });
      addTearDown(client.close);
      final webview = _RecordedWebView((_) => stream);
      final result = await PlayResolver(
        webview: webview,
        iosPlayback: true,
        httpClient: client,
      ).resolveEpisode(episodeUrl: moonPage, rule: moon);

      expect(requests, [Uri.parse(moonPage)]);
      expect(webview.calls.single.url, nextPage);
      expect(webview.calls.single.referer, moonPage);
      expect(result.url, stream.url);
    });

    test('静态直链用同一份 HTML 解析，直接交给播放器', () async {
      var requests = 0;
      final client = MockClient((_) async {
        requests++;
        return http.Response(
          '<script>var player_aaaa={"url":"${stream.url}"};</script>',
          200,
        );
      });
      addTearDown(client.close);
      final webview = _RecordedWebView(
        (_) => throw StateError('unexpected WebView'),
      );
      final result = await PlayResolver(
        webview: webview,
        iosPlayback: true,
        httpClient: client,
      ).resolveEpisode(episodeUrl: moonPage, rule: moon);

      expect(requests, 1);
      expect(webview.calls, isEmpty);
      expect(result.url, stream.url);
    });

    test('MoonCI 直接解析当前集的站内播放器封装', () async {
      const selected = '$nextPage?mode=hd&line=2';
      final requests = <Uri>[];
      final client = MockClient((request) async {
        requests.add(request.url);
        return http.Response('''
          <iframe src="/comment/"></iframe>
          <iframe src='/player/?url=${Uri.encodeComponent(selected)}'></iframe>
        ''', 200);
      });
      addTearDown(client.close);
      final webview = _RecordedWebView((_) => stream);

      final result = await PlayResolver(
        webview: webview,
        iosPlayback: true,
        httpClient: client,
      ).resolveEpisode(episodeUrl: moonPage, rule: moon);

      expect(requests, [Uri.parse(moonPage)]);
      expect(Uri.parse(webview.calls.single.url).path, '/player/');
      expect(
        Uri.parse(webview.calls.single.url).queryParameters['url'],
        selected,
      );
      expect(webview.calls.single.referer, moonPage);
      expect(result.url, stream.url);
    });

    test('嵌入页失败后在同一个超时预算内回到原始播放页', () async {
      final client = MockClient((_) async => http.Response(capsule, 200));
      addTearDown(client.close);
      final webview = _RecordedWebView((url) {
        if (url == nextPage) {
          throw const ResolveException('fixture navigation error');
        }
        return stream;
      });
      const budget = Duration(seconds: 12);
      final result =
          await PlayResolver(
            webview: webview,
            iosPlayback: true,
            httpClient: client,
          ).resolveEpisode(
            episodeUrl: moonPage,
            rule: moon,
            webviewTimeout: budget,
          );

      expect(webview.calls.map((call) => call.url), [nextPage, moonPage]);
      expect(
        webview.calls.first.timeout,
        lessThanOrEqualTo(const Duration(seconds: 8)),
      );
      expect(webview.calls.last.timeout, lessThanOrEqualTo(budget));
      expect(result.url, stream.url);
    });

    test('稀饭播放页直接解析，后台任务遇到在用的原生 WebView 则让路', () async {
      var requests = 0;
      final client = MockClient((_) async {
        requests++;
        return http.Response('', 200);
      });
      addTearDown(client.close);
      final webview = _RecordedWebView((_) => stream);
      final resolver = PlayResolver(
        webview: webview,
        iosPlayback: true,
        httpClient: client,
      );

      await ResolveGate.instance.acquire();
      try {
        final pending = await resolver.resolveEpisode(
          episodeUrl: nextPage,
          rule: next,
          background: true,
        );
        expect(pending.isEmpty, isTrue);
        expect(webview.calls, isEmpty);
      } finally {
        ResolveGate.instance.release();
      }
      final result = await resolver.resolveEpisode(
        episodeUrl: nextPage,
        rule: next,
      );
      expect(webview.calls.single.url, nextPage);
      expect(requests, 0);
      expect(result.url, stream.url);
    });

    test('静态请求被拒后直接回到原始播放页的 WebView', () async {
      var requests = 0;
      final client = MockClient((_) async {
        requests++;
        return http.Response('', 403);
      });
      addTearDown(client.close);
      final webview = _RecordedWebView((_) => stream);
      final result = await PlayResolver(
        webview: webview,
        iosPlayback: true,
        httpClient: client,
      ).resolveEpisode(episodeUrl: moonPage, rule: moon);

      expect(requests, 1);
      expect(webview.calls.single.url, moonPage);
      expect(result.url, stream.url);
    });
  });

  testWidgets('WKWebView 可将无后缀 MP4 连同当前页面请求头交给播放器', (tester) async {
    const channel = MethodChannel('me.koyome.kchan/ios_resolver');
    final messenger = tester.binding.defaultBinaryMessenger;
    const media = 'https://cdn.example.test/media?id=7';
    const page = 'https://next.xifanacg.com/anime/3322/play/48082';
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'cancel') return null;
      final arguments = call.arguments as Map;
      final script = arguments['startScript'] as String;
      expect(script, contains('AbortSignal.any'));
      expect(script, contains('AbortSignal.timeout'));
      expect(script, contains('/functions/v1/issue-web-playback'));
      expect(script, contains("result.headers.get('Content-Type')"));
      return {
        'url': media,
        'type': 'video/mp4',
        'verified': true,
        'referer': page,
        'userAgent': 'iOS fixture',
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final resolved = await IosWebViewResolver().resolve(page);
    expect(resolved.url, media);
    expect(resolved.type, 'video/mp4');
    expect(resolved.headers, {'Referer': page, 'User-Agent': 'iOS fixture'});
    expect(calls, ['resolve', 'cancel']);
  });

  testWidgets('WKWebView 临时导航失败只在剩余时间内重试一次', (tester) async {
    const channel = MethodChannel('me.koyome.kchan/ios_resolver');
    final messenger = tester.binding.defaultBinaryMessenger;
    final budgets = <int>[];
    final cancelled = <int>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'cancel') {
        cancelled.add(call.arguments as int);
        return null;
      }
      final args = call.arguments as Map;
      budgets.add(args['timeoutMs'] as int);
      throw PlatformException(code: 'navigation_failed');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await expectLater(
      IosWebViewResolver().resolve(
        'https://next.xifanacg.com/anime/3322/play/48082',
        timeout: const Duration(seconds: 5),
      ),
      throwsA(isA<ResolveException>()),
    );
    expect(budgets, hasLength(2));
    expect(budgets.last, lessThanOrEqualTo(budgets.first));
    expect(cancelled.toSet(), hasLength(2));
  });

  testWidgets('替换过期播放地址并保留新签名地址的有效期和编码', (tester) async {
    const channel = MethodChannel('me.koyome.kchan/ios_resolver');
    const page = 'https://next.xifanacg.com/anime/3322/play/48082';
    const media = 'https://cdn.example.test/media?file=part%252F39';
    final messenger = tester.binding.defaultBinaryMessenger;
    final now = DateTime.now().millisecondsSinceEpoch;
    final expiry = now + 5 * 60 * 1000;
    var attempts = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'cancel') return null;
      return {
        'url': media,
        'type': 'video/mp4',
        'verified': true,
        'referer': page,
        'expiresAtMs': ++attempts == 1 ? now - 10 : expiry,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final result =
        await PlayResolver(
          webview: IosWebViewResolver(),
          iosPlayback: true,
        ).resolveEpisode(
          episodeUrl: page,
          rule: const KazumiRule(
            api: '8',
            name: 'xfdmnext',
            baseURL: 'https://next.xifanacg.com/',
          ),
        );

    expect(attempts, 2);
    expect(result.expiresAtMs, expiry);
    expect(result.mediaUrl, media);
  });

  testWidgets(
    'MoonCI keeps its own player when its configuration references Xfdm',
    (tester) async {
      const channel = MethodChannel('me.koyome.kchan/ios_resolver');
      const moonPage = 'https://www.moonci.com/anime/757/play/1-1.html';
      const nextPage =
          'https://next.xifanacg.com/anime/2726/play/39613?source=X_1';
      final messenger = tester.binding.defaultBinaryMessenger;
      final opened = <Uri>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'cancel') return null;
        opened.add(Uri.parse((call.arguments as Map)['url'] as String));
        return {
          'url': 'https://media.test/moonci.mp4',
          'referer': 'https://www.moonci.com/player/',
          'type': 'video/mp4',
          'verified': true,
        };
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final client = MockClient(
        (_) async => http.Response(
          '<script>var player_aaaa={"from":"X_1","url":"$nextPage","url_next":"/anime/757/play/1-2.html"};</script>',
          200,
        ),
      );
      addTearDown(client.close);
      final resolver = PlayResolver(
        webview: IosWebViewResolver(),
        iosPlayback: true,
        httpClient: client,
      );

      final stream = await resolver.resolveEpisode(
        episodeUrl: moonPage,
        rule: const KazumiRule(
          api: '9',
          name: 'moonci',
          baseURL: 'https://www.moonci.com/',
        ),
      );
      expect(stream.url, 'https://media.test/moonci.mp4');
      expect(opened.single.host, 'www.moonci.com');
      expect(opened.single.path, '/player/');
      expect(opened.single.queryParameters['url'], nextPage);
    },
  );
}

class _RecordedWebView implements WebViewResolver {
  _RecordedWebView(this.respond);

  final ResolvedStream Function(String) respond;
  final calls = <({String url, String referer, Duration timeout})>[];

  @override
  bool get available => true;

  @override
  Future<ResolvedStream> resolve(
    String url, {
    String referer = '',
    bool legacy = false,
    Duration timeout = const Duration(seconds: 25),
  }) async {
    calls.add((url: url, referer: referer, timeout: timeout));
    return respond(url);
  }
}
