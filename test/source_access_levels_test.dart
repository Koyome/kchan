import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kchan/api/giri_range_cache.dart';
import 'package:kchan/api/js_gate.dart';
import 'package:kchan/api/kazumi_rules.dart';
import 'package:kchan/api/play_resolver.dart';
import 'package:kchan/api/playback_source_order.dart';
import 'package:kchan/api/resolve_gate.dart';
import 'package:kchan/api/source_access.dart';
import 'package:kchan/api/video_sources.dart';
import 'package:kchan/pages/source_access_page.dart';
import 'package:kchan/store/local_store.dart';
import 'package:kchan/widgets/playback_levels.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final rules = RuleRegistry.fromJsonList(
    File('assets/rules/kazumi_rules.json').readAsStringSync(),
  );
  KazumiRule rule(String name) => rules.singleWhere((r) => r.name == name);

  test('login is scoped to site and episode, not a generic page or error', () {
    expect(loginSiteForEpisode('https://milimili.moe/watch?ep=47'), 'milimili');
    expect(
      loginSiteForEpisode('https://www.cycani.org/anime/2964/play/2'),
      'ciyuancheng',
    );
    expect(loginSiteForEpisode('https://www.cycani.org/anime/2964'), isNull);
    expect(
      loginSiteForEpisode('https://milimili.moe.evil.invalid/watch?ep=4'),
      isNull,
    );
    expect(milimiliSignInMessage, contains('线路大类'));
    expect(
      accessForResponse(
        rule('milimili'),
        'https://milimili.moe/api',
        '',
        status: 401,
      )?.action,
      SiteAction.signIn,
    );
    expect(
      accessForResponse(
        rule('milimili'),
        'https://milimili.moe/api',
        '',
        status: 503,
      ),
      isNull,
    );
    for (final bad in [
      'http://www.mutedm.com/search',
      'https://www.mutedm.com:8443/search',
      'https://someone@www.mutedm.com/search',
      'https://www.mutedm.com.example.com/search',
      'file:///search',
    ]) {
      expect(trustedSite('mutefun', Uri.parse(bad)), isFalse);
    }
  });
  test('image challenges retain their own query and detail request', () {
    for (final name in ['ciyuancheng', 'xfdm', 'aowu', 'qifun']) {
      final r = rule(name);
      final url = r.buildSearchUrl('测试 三');
      final access = accessForResponse(
        r,
        url,
        '<img class="ds-verify-img"><input name="verify">',
      );
      expect(access?.action, SiteAction.image);
      expect(access?.entry.toString(), url);
      expect(
        accessForResponse(r, url, '<h1>搜索</h1><a href="/help">验证码帮助</a>'),
        isNull,
      );
    }
  });
  test(
    'LMM interactive gate stops search variations and leaves an actionable result',
    () async {
      var attempts = 0;
      final source = RuleVideoSource(
        rule('LMM'),
        client: MockClient((req) async {
          attempts++;
          return http.Response.bytes(
            utf8.encode('<title>搜索验证 - 路漫漫在线动漫</title>'),
            403,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        }),
      );
      await expectLater(
        source.search('葬送的芙莉莲 第二季'),
        throwsA(
          isA<SourceAccessRequired>().having(
            (e) => e.action,
            'action',
            SiteAction.verify,
          ),
        ),
      );
      expect(attempts, 1);
    },
  );
  test(
    'MuteFun image challenge stays manual and reuses a verified search in the same tab',
    () async {
      final r = rule('mutefun');
      final seen = <String>[];
      const title = '葬送的芙莉莲';
      final source = RuleVideoSource(
        r,
        client: MockClient((req) async {
          seen.add(req.url.path);
          return http.Response.bytes(
            utf8.encode(
              req.url.path == '/search'
                  ? '<title>安全验证 - MuteFun动漫</title><form action="https://www.mutedm.com/captcha/verify"></form>'
                  : '''<a href="/video/123/play/2/1"><span>第171集</span></a>
             <a href="/video/123/play/2/2"><span>第172集</span></a>
             <a href="/video/123/play/1/1"><span>第171集</span></a>
             <a href="/video/124/play/2/1">第1集</a>
             <a href="https://invalid.invalid/video/123/play/2/3">第3集</a>''',
            ),
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        }),
      );
      try {
        await source.search(title);
        fail('Expected an interactive challenge');
      } on SourceAccessRequired catch (challenge) {
        expect(challenge.entry.host, 'www.mutedm.com');
        expect(challenge.entry.queryParameters['q'], title);
        expect(challenge.action, SiteAction.image);
        expect(
          source.acceptSiteResult(challenge, '<title>安全验证</title>'),
          isFalse,
        );
        expect(
          source.acceptSiteResult(challenge, '''
        <a href="/video/123"><span>更新至11集</span><span class="video-card-title">葬送的芙莉莲</span></a>
        <a href="/video/123">重复</a><a href="javascript:void(0)">忽略</a>'''),
          isTrue,
        );
      }
      final hits = await source.search(title);
      expect(hits.single.title, title);
      final detail = await source.bangumiDetail(
        fallbackTitle: title,
        seeds: hits,
      );
      expect(seen, ['/search', '/video/123']);
      expect(detail.roads.length, 2);
      expect(detail.episodes.map((e) => e.sort), [171, 172]);
      expect(
        detail.roads.last.episodes.single.pageUrl,
        'https://www.mutedm.com/video/123/play/1/1',
      );
      final previous = jsGateHook;
      addTearDown(() => jsGateHook = previous);
      jsGateHook = (String url, {String referer = ''}) async =>
          '<a href="/video/456"><span class="video-card-title">测试动画</span></a><!--${'x' * 512}-->';
      final next = await source.search('测试动画');
      expect(next.single.url, 'https://www.mutedm.com/video/456');
      expect(seen, ['/search', '/video/123']);
      jsGateHook = (String url, {String referer = ''}) async =>
          '<title>安全验证</title>';
      await expectLater(
        source.search('会话过期'),
        throwsA(isA<SourceAccessRequired>()),
      );
    },
  );
  test('CycAni uses direct JSON search and sections API without opening the website', () async {
    final r = rule('ciyuancheng');
    final seen = <String>[];
    final source = RuleVideoSource(
      r,
      client: MockClient((req) async {
        seen.add('${req.url.path}?${req.url.query}');
        expect(req.headers['x-app-name'], 'cyc_web');
        expect(req.headers['x-app-version'], 'cycweb');
        if (req.url.path == '/api/videos/search') {
          expect(req.url.queryParameters['q'], '葬送的芙莉莲');
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'code': 0,
                'msg': '',
                'data': {
                  'list': [
                    {'video_id': 2964, 'title': '葬送的芙莉莲'},
                  ],
                },
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        if (req.url.path == '/api/videos/2964') {
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'code': 0,
                'msg': '',
                'data': {
                  'id': 2964,
                  'title': '葬送的芙莉莲',
                  'play_from': [
                    {'code': 'cychub', 'title': 'CYC_Main', 'count': 2},
                  ],
                },
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        if (req.url.path == '/api/videos/2964/sections') {
          expect(req.url.queryParameters['player_code'], 'cychub');
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'code': 0,
                'msg': '',
                'data': {
                  'list': [
                    {'id': 40100, 'title': '第01集'},
                    {'id': 40101, 'title': '第02集'},
                  ],
                  'pager': {'page': 1, 'page_size': 100, 'total': 2},
                },
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        throw StateError('Unexpected CycAni URL: ${req.url}');
      }),
    );
    final hits = await source.search('葬送的芙莉莲');
    expect(hits.single.title, '葬送的芙莉莲');
    expect(hits.single.url, 'https://www.cycani.org/anime/2964');
    final detail = await source.bangumiDetail(
      fallbackTitle: hits.single.title,
      seeds: hits,
    );
    expect(detail.roads.single.name, 'CYC_Main');
    expect(detail.episodes.map((e) => e.pageUrl).toList(), [
      'https://www.cycani.org/anime/2964/play/1?from=cychub',
      'https://www.cycani.org/anime/2964/play/2?from=cychub',
    ]);
    expect(
      loginSiteForEpisode(detail.episodes.first.pageUrl),
      'ciyuancheng',
    );
    expect(seen.length, 3);
  });

  test('CycAni falls back to rendered search and filters exact episode paths', () async {
    final r = rule('ciyuancheng');
    expect(r.buildSearchUrl('A'), 'https://www.cycani.org/category?q=A');
    final original = jsGateHook;
    addTearDown(() => jsGateHook = original);
    jsGateHook = (String url, {String referer = ''}) async {
      final body = url.contains('/category')
          ? '<a href="/anime/2964"><span>8.5</span><div class="line-clamp-2">间谍过家家</div></a>'
          : '<a href="/anime/2964/play/1">开始观看</a><a href="/anime/2964/play/1" title="第01集">1</a>'
                '<a href="/anime/9999/play/2" title="第02集">2</a>';
      return '$body<!--${'x' * 512}-->';
    };
    final source = RuleVideoSource(
      r,
      client: MockClient((_) async => throw StateError('API unavailable')),
    );
    final hits = await source.search('间谍过家家');
    expect(hits.single.title, '间谍过家家');
    final detail = await source.bangumiDetail(
      fallbackTitle: hits.single.title,
      seeds: hits,
    );
    expect(
      detail.episodes.single.pageUrl,
      'https://www.cycani.org/anime/2964/play/1',
    );
  });

  test('parseSetCookies preserves multi-cookie headers containing Expires commas', () {
    const raw =
        'cmspro_captcha_browser=abc123; expires=Tue, 12 Jan 2027 08:39:48 GMT; Max-Age=2592000; path=/; secure; httponly; samesite=lax,'
        'XSRF-TOKEN=tok456%3D; expires=Sun, 13 Dec 2026 10:39:48 GMT; Max-Age=7200; path=/; secure; samesite=lax,'
        'cms-session=sess789%3D; expires=Sun, 13 Dec 2026 10:39:48 GMT; Max-Age=7200; path=/; secure; httponly; samesite=lax';
    final parsed = parseSetCookies(raw);
    expect(parsed, {
      'cmspro_captcha_browser': 'abc123',
      'XSRF-TOKEN': 'tok456%3D',
      'cms-session': 'sess789%3D',
    });
  });

  test('MuteFun inline captcha verifies inside Kchan and auto-retries HTTP search with cookies', () async {
    // 1x1 transparent PNG
    const tinyPngB64 =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';
    const gateHtml = '''<!DOCTYPE html><html><head>
      <title>安全验证 - MuteFun动漫</title>
      <meta name="csrf-token" content="csrf-token-1">
    </head><body>
      <form method="post" action="https://www.mutedm.com/captcha/verify" data-captcha-gate-form>
        <input type="hidden" name="_token" value="csrf-token-1">
        <input type="hidden" name="scene" value="search">
        <input type="hidden" name="id" value="cid-1">
        <img src="data:image/png;base64,$tinyPngB64" width="190" height="66">
        <input id="gate-answer" name="answer" maxlength="5">
      </form>
    </body></html>''';
    const setCookieHeader =
        'cmspro_captcha_browser=b1; expires=Tue, 12 Jan 2027 08:39:48 GMT; path=/; httponly,'
        'cms-session=s1; expires=Sun, 13 Dec 2026 10:39:48 GMT; path=/; httponly';

    final originalCookieFn = gateCookieFor;
    gateCookieFor = GateCookies.forUrl;
    addTearDown(() {
      gateCookieFor = originalCookieFn;
      GateCookies.clear('https://www.mutedm.com/');
    });

    var verified = false;
    final mockClient = MockClient((req) async {
      if (req.url.path == '/search') {
        if (verified && (req.headers['cookie'] ?? '').contains('cms-session=s2')) {
          return http.Response.bytes(
            utf8.encode(
              '<a href="/video/3130"><span class="video-card-title">胆大党</span></a><!--${'x' * 512}-->',
            ),
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        }
        return http.Response.bytes(
          utf8.encode(gateHtml),
          403,
          headers: {
            'content-type': 'text/html; charset=utf-8',
            'set-cookie': setCookieHeader,
          },
        );
      }
      if (req.url.path == '/captcha/verify') {
        expect(req.headers['x-csrf-token'], 'csrf-token-1');
        expect(req.headers['cookie'], contains('cmspro_captcha_browser=b1'));
        final payload = jsonDecode(req.body) as Map<String, dynamic>;
        if (payload['answer'] == '00000') {
          return http.Response.bytes(
            utf8.encode(jsonEncode({'message': '验证码错误，请重新输入。'})),
            422,
            headers: {'content-type': 'application/json'},
          );
        }
        expect(payload, {'scene': 'search', 'id': 'cid-2', 'answer': '54321'});
        verified = true;
        return http.Response.bytes(
          utf8.encode(jsonEncode({'passed': true})),
          200,
          headers: {
            'content-type': 'application/json',
            'set-cookie': 'cms-session=s2; expires=Sun, 13 Dec 2026 10:59:48 GMT; path=/; httponly',
          },
        );
      }
      if (req.url.path == '/captcha/challenge') {
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'passed': false,
              'scene': 'search',
              'id': 'cid-2',
              'image': 'data:image/png;base64,$tinyPngB64',
            }),
          ),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      throw StateError('Unexpected MuteFun URL: ${req.url}');
    });

    final source = RuleVideoSource(rule('mutefun'), client: mockClient);
    late InlineCaptchaChallenge inline;
    try {
      await source.search('胆大党');
      fail('Expected inline captcha challenge');
    } on SourceAccessRequired catch (access) {
      expect(access.action, SiteAction.image);
      expect(access.inlineCaptcha, isNotNull);
      inline = access.inlineCaptcha!;
      expect(inline.keyword, '胆大党');
      expect(inline.challengeId, 'cid-1');
      expect(inline.csrfToken, 'csrf-token-1');
      expect(inline.cookies['cmspro_captcha_browser'], 'b1');
      expect(inline.cookies['cms-session'], 's1');
    }

    final session = InlineCaptchaSession(inline, client: mockClient);
    final wrong = await session.submit('00000');
    expect(wrong.ok, isFalse);
    expect(wrong.message, contains('验证码错误'));
    expect(wrong.refreshed, isTrue);
    expect(session.challengeId, 'cid-2');

    final right = await session.submit('54321');
    expect(right.ok, isTrue);
    expect(GateCookies.forUrl('https://www.mutedm.com/search?q=test'), contains('cms-session=s2'));

    final hits = await source.search('胆大党');
    expect(hits.single.title, '胆大党');
    expect(hits.single.url, 'https://www.mutedm.com/video/3130');
  });

  testWidgets('InlineCaptchaDialog displays in-app captcha and submits without opening WebView', (tester) async {
    const tinyPngB64 =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=';
    final challenge = InlineCaptchaChallenge(
      source: 'mutefun',
      entry: Uri.parse('https://www.mutedm.com/search?q=%E8%91%AC%E9%80%81%E7%9A%84%E8%8A%99%E8%8E%89%E8%8E%B2'),
      verifyUri: Uri.parse('https://www.mutedm.com/captcha/verify'),
      refreshUri: Uri.parse('https://www.mutedm.com/captcha/challenge?scene=search'),
      csrfToken: 'tok-ui',
      scene: 'search',
      challengeId: 'ui-cid-1',
      imageBytes: decodeDataUriImage('data:image/png;base64,$tinyPngB64')!,
      cookies: const {'cms-session': 'ui-s1'},
      keyword: '葬送的芙莉莲',
    );
    addTearDown(() => GateCookies.clear('https://www.mutedm.com/'));
    final client = MockClient((req) async {
      if (req.url.path == '/captcha/verify') {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        if (body['answer'] != '98765') {
          return http.Response.bytes(
            utf8.encode(jsonEncode({'message': '验证码不正确'})),
            422,
          );
        }
        return http.Response.bytes(utf8.encode(jsonEncode({'passed': true})), 200);
      }
      return http.Response.bytes(
        utf8.encode(jsonEncode({
          'passed': false,
          'id': 'ui-cid-2',
          'image': 'data:image/png;base64,$tinyPngB64',
        })),
        200,
      );
    });

    bool? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                result = await openSourceAccess(
                  context,
                  'mutefun',
                  challenge.entry.toString(),
                  challenge: SourceAccessRequired(
                    'mutefun',
                    challenge.entry,
                    SiteAction.image,
                    inlineCaptcha: challenge,
                    keyword: challenge.keyword,
                  ),
                  captchaClient: client,
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('mutefun · 安全验证'), findsOneWidget);
    expect(find.textContaining('葬送的芙莉莲'), findsOneWidget);
    expect(find.text('换一张'), findsOneWidget);

    await tester.enterText(find.byType(TextField), '11111');
    await tester.tap(find.text('验证并继续'));
    await tester.pumpAndSettle();
    expect(find.text('验证码不正确'), findsOneWidget);

    await tester.enterText(find.byType(TextField), '98765');
    await tester.tap(find.text('验证并继续'));
    await tester.pumpAndSettle();
    expect(result, isTrue);
    expect(find.text('mutefun · 安全验证'), findsNothing);
  });

  test('verified session is attached only to same HTTPS origin', () async {
    const base = 'https://milimili.moe/';
    GateCookies.store(base, 'test=ok');
    addTearDown(() => GateCookies.clear(base));
    expect(GateCookies.forUrl('https://milimili.moe/watch?ep=1'), 'test=ok');
    expect(GateCookies.forUrl('http://milimili.moe/'), isNull);
    expect(GateCookies.forUrl('https://milimili.moe:8443/'), isNull);
    expect(GateCookies.forUrl('https://other.test/'), isNull);
    final original = gateCookieFor;
    gateCookieFor = GateCookies.forUrl;
    addTearDown(() => gateCookieFor = original);
    final source = RuleVideoSource(
      rule('milimili'),
      client: MockClient((req) async {
        expect(req.headers['cookie'], 'test=ok');
        return http.Response.bytes(
          utf8.encode('{"code":"unauthenticated"}'),
          401,
        );
      }),
    );
    await expectLater(
      source.search('test'),
      throwsA(
        isA<SourceAccessRequired>().having(
          (e) => e.action,
          'action',
          SiteAction.signIn,
        ),
      ),
    );
  });
  test(
    'system is the default, persisted custom levels and independent reset preserve speed',
    () async {
      SharedPreferences.setMockInitialValues({});
      final store = SettingsStore();
      await store.init();
      expect(store.playerBrightness, isNull);
      expect(store.playerVolume, isNull);
      await store.setPlaybackSpeed(1.5);
      await store.setPlayerBrightness(38);
      await store.setPlayerVolume(0);
      final saved = SettingsStore();
      await saved.init();
      expect(saved.playerVolume, 0);
      expect(saved.playerBrightness, 38);
      await saved.setPlayerVolume(null);
      expect(saved.playerBrightness, 38);
      await saved.setPlayerBrightness(null);
      final cleared = SettingsStore();
      await cleared.init();
      expect(cleared.playerBrightness, isNull);
      expect(cleared.playerVolume, isNull);
      expect(cleared.playbackSpeed, 1.5);
    },
  );
  testWidgets(
    'player panel previews each control and restores system values separately',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await Store.settings.init();
      double? light, gain;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              child: PlaybackLevels(
                currentBrightness: 36,
                onBrightness: (v) => light = v,
                onVolume: (v) => gain = v,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('跟随系统'), findsNWidgets(2));
      expect(tester.widget<Slider>(find.byType(Slider).first).value, 36);
      await tester.tap(find.byType(Slider).first);
      await tester.tap(find.byType(Slider).last);
      await tester.pumpAndSettle();
      expect(light, isNotNull);
      expect(gain, isNotNull);
      await tester.tap(find.text('跟随系统').first);
      await tester.pumpAndSettle();
      expect(light, isNull);
      expect(gain, isNotNull);
      await tester.tap(find.text('跟随系统').last);
      await tester.pumpAndSettle();
      expect(gain, isNull);
      expect(tester.takeException(), isNull);
    },
  );

  test(
    'mutefun is enabled by default while ciyuancheng stays opt-in and migrates once',
    () async {
      expect(RuleRegistry.defaultEnabledNames.contains('mutefun'), isTrue);
      expect(RuleRegistry.defaultEnabledNames.contains('giriGiriLove'), isTrue);
      expect(RuleRegistry.defaultEnabledNames.contains('milimili'), isTrue);
      expect(RuleRegistry.defaultEnabledNames.contains('LMM'), isTrue);
      expect(RuleRegistry.defaultEnabledNames.contains('ciyuancheng'), isFalse);

      SharedPreferences.setMockInitialValues({});
      final store = SettingsStore();
      await store.init();
      expect(store.sourceOverrides['mutefun'], isTrue);
      expect(store.sourceOverrides['giriGiriLove'], isTrue);
      expect(store.sourceOverrides['milimili'], isTrue);
      expect(store.sourceOverrides['LMM'], isTrue);

      await store.setSourceOverrides({
        ...store.sourceOverrides,
        'mutefun': false,
        'giriGiriLove': false,
      });
      final reloaded = SettingsStore();
      await reloaded.init();
      expect(reloaded.sourceOverrides['mutefun'], isFalse);
      expect(reloaded.sourceOverrides['giriGiriLove'], isFalse);
      expect(reloaded.sourceOverrides['milimili'], isTrue);
      expect(reloaded.sourceOverrides['LMM'], isTrue);
    },
  );

  test(
    'MuteFun HTTP 200 with zero hits does not invoke browser jsGate fallback',
    () async {
      final prevHook = jsGateHook;
      var browserCalls = 0;
      jsGateHook = (url, {String referer = ''}) async {
        browserCalls++;
        return null;
      };
      addTearDown(() => jsGateHook = prevHook);

      final emptyPage =
          '<html><head><title>搜索结果 - MuteFun</title></head><body>'
          '<div class="module-items">没有找到相关影片</div>'
          '<!-- ${'padding ' * 80} --></body></html>';
      final source = RuleVideoSource(
        rule('mutefun'),
        client: MockClient((req) async {
          return http.Response(
            emptyPage,
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        }),
      );

      final hits = await source.search('不存在的冷门番剧标题xyz');
      expect(hits, isEmpty);
      expect(browserCalls, 0);
    },
  );

  test('ResolveGate timeout does not leak active slot', () async {
    final gate = ResolveGate.instance;
    gate.resetForTest();
    addTearDown(gate.resetForTest);

    final g1 = gate.acquire(foreground: true);
    expect(g1, isNotNull);
    await g1;
    expect(gate.busy, isTrue);

    await expectLater(
      gate.acquire(foreground: true, wait: const Duration(milliseconds: 25)),
      throwsA(isA<TimeoutException>()),
    );

    gate.release();
    expect(gate.busy, isFalse);

    final bg = gate.acquire(foreground: false);
    expect(bg, isNotNull);
    await bg;
    gate.release();
    expect(gate.busy, isFalse);
  });

  testWidgets(
    'PlaybackLevels clamps zero brightness without slider assertion',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await Store.settings.init();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              child: PlaybackLevels(
                currentBrightness: 0,
                onBrightness: (_) {},
                onVolume: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(tester.widget<Slider>(find.byType(Slider).first).value, 1.0);
    },
  );

  test('orderPlaybackSources ranks ready before needsAccess before failed', () {
    final items = [
      (name: 'failedSrc', ready: false, access: false, eps: 0),
      (name: 'mutefun', ready: false, access: true, eps: 0),
      (name: 'moonci', ready: true, access: false, eps: 12),
    ];
    final ordered = orderPlaybackSources(
      items,
      (x) => x.name,
      ready: (x) => x.ready,
      needsAccess: (x) => x.access,
      episodeCount: (x) => x.eps,
    );
    expect(ordered.map((x) => x.name).toList(), ['moonci', 'mutefun', 'failedSrc']);
  });

  test('normalizeMediaUrl encodes raw UTF-8 paths without double-encoding %20', () {
    const raw =
        'https://r2.31dm.com/sda2/2022年番/骨王第四季/OVERLORD%20第四季第01集.mp4';
    final normalized = normalizeMediaUrl(raw);
    expect(normalized.codeUnits.every((c) => c <= 0x7E && c > 0x20), isTrue);
    expect(normalized, contains('OVERLORD%20'));
    expect(normalized, isNot(contains('%2520')));
    expect(GiriRangeCache.supports(normalized), isTrue);
    expect(
      GiriRangeCache.supports('https://r2s.31dm.com/sda1/ep01.mp4'),
      isTrue,
    );
  });

  test('DirectHttpResolver parses MuteFun MXPRO_DPLAYER_CONFIG directly', () {
    const html = r'''
      <script>
      window.MXPRO_DPLAYER_CONFIG = {
        id: "1145",
        source: "https:\/\/r2.31dm.com\/sda2\/2022\u5e74\u756a\/OVERLORD%20\u7b2c01\u96c6.mp4",
        playerFrom: "m2"
      };
      </script>
    ''';
    final url = DirectHttpResolver.parseMuteFunDplayerUrl(
      html,
      'https://www.mutedm.com/video/1145/play/3/1',
    );
    expect(url, isNotNull);
    expect(url!, startsWith('https://r2.31dm.com/sda2/2022%E5%B9%B4%E7%95%AA/OVERLORD%20'));
    expect(url.codeUnits.every((c) => c <= 0x7E && c > 0x20), isTrue);
  });
}
