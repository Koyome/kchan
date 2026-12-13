import 'dart:io';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kchan/api/js_gate.dart';
import 'package:kchan/api/kazumi_rules.dart';
import 'package:kchan/api/play_resolver.dart';
import 'package:kchan/api/source_access.dart';
import 'package:kchan/api/video_sources.dart';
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
  test('CycAni uses the rendered search and filters exact episode paths', () async {
    final r = rule('ciyuancheng');
    expect(r.buildSearchUrl('A'), 'https://www.cycani.org/category?q=A');
    final original = jsGateHook;
    addTearDown(() => jsGateHook = original);
    jsGateHook = (String url, {String referer = ''}) async {
      final body = url.contains('/category')
          ? '<a href="/anime/2964"><span>8.5</span><div class="line-clamp-2">葬送的芙莉莲</div></a>'
          : '<a href="/anime/2964/play/1">开始观看</a><a href="/anime/2964/play/1" title="第01集">1</a>'
                '<a href="/anime/9999/play/2" title="第02集">2</a>';
      return '$body<!--${'x' * 512}-->';
    };
    final source = RuleVideoSource(
      r,
      client: MockClient((_) async => throw StateError('No shell GET needed')),
    );
    final hits = await source.search('葬送的芙莉莲');
    expect(hits.single.title, '葬送的芙莉莲');
    final detail = await source.bangumiDetail(
      fallbackTitle: hits.single.title,
      seeds: hits,
    );
    expect(
      detail.episodes.single.pageUrl,
      'https://www.cycani.org/anime/2964/play/1',
    );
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
}
