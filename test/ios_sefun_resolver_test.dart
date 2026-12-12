import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/ios_webview_resolver.dart';
import 'package:kchan/api/kazumi_rules.dart';
import 'package:kchan/api/play_resolver.dart';
import 'package:kchan/api/resolve_gate.dart';
import 'package:kchan/api/sefun_playback.dart';
import 'package:kchan/api/video_sources.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  const channel = MethodChannel('me.koyome.kchan/ios_resolver');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const page = 'https://www.7sefun.top/vodplay/27092-1-1.html';
  const referer = 'https://dp.no3acg.com/';
  const rule = KazumiRule(
    api: '4',
    name: '7sefun',
    baseURL: 'https://www.7sefun.top/',
  );
  late HttpServer cdn;
  late Uri base;
  late int loads;

  Map<String, Object> result(String path, {String playerReferer = referer}) => {
    'url': base.resolve(path).toString(),
    'type': 'video/mp4',
    'referer': playerReferer,
    'userAgent': 'Kchan WKWebView fixture',
  };

  setUp(() async {
    ResolveGate.instance.resetForTest();
    loads = 0;
    cdn = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = Uri.http('127.0.0.1:${cdn.port}', '/');
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(channel, null);
    ResolveGate.instance.resetForTest();
    await cdn.close(force: true);
  });

  test('history uses the catalog link from the main document once', () async {
    const alternate = 'https://www.7sefun.top/vodplay/27092-2-1.html';
    const video = 'https://cloudcube.telecomjs.com/episode.mp4?sign=ab%252Fc+d';
    final pages = <String>[];
    final plan = SefunEpisodePlan(page, []);
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'cancel') return null;
      pages.add(call.arguments['url'] as String);
      if (pages.length == 1) {
        throw PlatformException(code: 'sefun_player_error', details: alternate);
      }
      return {
        'url': video, 'type': 'video/mp4', 'referer': 'https://www.7sefun.top/',
        'siteVideoElement': true,
      };
    });
    final stream = await PlayResolver(
      webview: IosWebViewResolver(sefunPlan: plan),
      iosPlayback: true,
      sefunPlan: plan,
    ).resolveEpisode(episodeUrl: page, rule: rule);
    expect(pages, [page, alternate]);
    expect(plan.selected, alternate);
    expect(stream.url, video);
  });

  test('no nested WKWebView retries and no fallback on HTTP 429', () async {
    const alternate = 'https://www.7sefun.top/vodplay/27092-2-1.html';
    for (final limited in [false, true]) {
      final plan = SefunEpisodePlan(page, [alternate]);
      final pages = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'cancel') return null;
        pages.add(call.arguments['url'] as String);
        if (limited) throw PlatformException(code:'source_http_error',details:429);
        throw PlatformException(code:'timeout');
      });
      final resolution = PlayResolver(
        webview: IosWebViewResolver(sefunPlan: plan),
        iosPlayback: true,
        sefunPlan: plan,
      ).resolveEpisode(episodeUrl: page, rule: rule);
      await expectLater(resolution, throwsA(isA<ResolveException>()));
      expect(pages, [page, if (!limited) alternate]);
    }
  });

  test(
    'refreshes a reported player error and verifies the signed media address',
    () async {
      final requests = <String>[];
      cdn.listen((request) async {
        requests.add(request.uri.toString());
        expect(request.headers.value('range'), 'bytes=0-63');
        expect(request.headers.value('referer'), referer);
        expect(request.headers.value('user-agent'), 'Kchan WKWebView fixture');
        request.response
          ..statusCode = HttpStatus.partialContent
          ..headers.contentType = ContentType('video', 'mp4')
          ..add(const [0, 0, 0, 8, 102, 116, 121, 112]);
        await request.response.close();
      });
      const media = '/ad/media?token=keep%252Fexact&preview=sample.m3u8';
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'cancel') return null;
        expect(call.arguments['url'], page);
        if (++loads == 1) throw PlatformException(code: 'sefun_player_error');
        return result(media);
      });
      final stream = await PlayResolver(
        webview: IosWebViewResolver(),
        iosPlayback: true,
      ).resolveEpisode(episodeUrl: page, rule: rule, download: true);
      expect(loads, 2);
      expect(requests, [media]);
      expect(stream.url, base.resolve(media).toString());
      expect(stream.type, 'video/mp4');
      expect(stream.isHls, isFalse);
    },
  );

  test(
    'refreshes a rejected CDN link and recognizes an extensionless HLS response',
    () async {
      final requests = <String>[];
      cdn.listen((request) async {
        requests.add(request.uri.path);
        if (request.uri.path == '/expired') {
          request.response.statusCode = HttpStatus.forbidden;
        } else {
          request.response
            ..headers.contentType = ContentType.binary
            ..write('#EXTM3U\n#EXT-X-ENDLIST\n');
        }
        await request.response.close();
      });
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'cancel') return null;
        return result(++loads == 1 ? '/expired' : '/fresh');
      });
      final stream = await IosWebViewResolver().resolve(page, referer: referer);
      expect(loads, 2);
      expect(requests, ['/expired', '/fresh']);
      expect(stream.url, base.resolve('/fresh').toString());
      expect(stream.isHls, isTrue);
    },
  );

  test('reports a visible MiliMili login screen instead of waiting for media', () async {
    const watch = 'https://milimili.moe/watch?ep=42';
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'cancel') return null;
      expect(call.arguments['url'], watch);
      expect(call.arguments['signInProbe'], contains('player-login-gate'));
      loads++;
      throw PlatformException(code: 'source_login_required');
    });
    await expectLater(
      IosWebViewResolver().resolve(watch),
      throwsA(isA<SourcePageException>().having(
        (error) => error.message, 'message', milimiliSignInMessage,
      )),
    );
    expect(loads, 1);
  });

  test('refreshes a missing Xfdm issue once and avoids probing a signed MP4', () async {
    const episode = 'https://next.xifanacg.com/anime/26/play/329';
    const media = '/show.mp4?sig=take%252Fone+two';
    final requests = <String>[];
    cdn.listen((request) async {
      requests.add(request.uri.path);
      await request.response.close();
    });
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'cancel') return null;
      expect(call.arguments['url'], episode);
      if (++loads == 1) throw PlatformException(code: 'direct_media_error');
      return {...result(media, playerReferer: episode), 'issued': true};
    });
    final stream = await IosWebViewResolver().resolve(episode);
    expect(loads, 2);
    expect(requests, isEmpty);
    expect(stream.url, base.resolve(media).toString());
    expect(stream.isHls, isFalse);
  });

  test('surfaces a rate limit without reopening the player', () async {
    cdn.listen((request) async {
      request.response.statusCode = HttpStatus.tooManyRequests;
      await request.response.close();
    });
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'cancel') return null;
      loads++;
      return result('/throttled');
    });
    await expectLater(
      PlayResolver(
        webview: IosWebViewResolver(),
        iosPlayback: true,
      ).resolveEpisode(episodeUrl: page, rule: rule),
      throwsA(
        isA<ResolveException>().having(
          (e) => e.message,
          'message',
          contains('429'),
        ),
      ),
    );
    expect(loads, 1);
  });

  test('keeps the selected episode and never probes an ad as media', () async {
    const sitePlayer = 'https://www.7sefun.top/';
    final requests = <String>[];
    cdn.listen((request) async {
      requests.add(request.uri.path);
      expect(request.headers.value('referer'), sitePlayer);
      request.response.headers.contentType = ContentType('video', 'mp4');
      await request.response.close();
    });
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'cancel') return null;
      expect(call.arguments['url'], page);
      expect(call.arguments['scanScript'], isEmpty);
      expect(call.arguments['adUrlMarkers'], contains('adkwai'));
      return result(
        ++loads == 1 ? '/adVideoLp/sample' : '/episode',
        playerReferer: sitePlayer,
      );
    });

    final stream = await IosWebViewResolver().resolve(page, referer: referer);
    expect(requests, ['/episode']);
    expect(stream.url, base.resolve('/episode').toString());
    expect(stream.headers['Referer'], sitePlayer);
  });

  test(
    'rejects a JSON error and plays the verified final MoonCI CDN URL directly',
    () async {
      const moon = 'https://www.moonci.com/player/';
      const from = 'https://www.moonci.com/anime/757/play/1-1.html';
      const signed = '/signed?token=a%252Fb';
      const media = '/media?signature=cdn%252Fvalue';
      final requests = <String>[];
      cdn.listen((request) async {
        requests.add(request.uri.toString());
        expect(request.headers.value('referer'), from);
        if (request.uri.path == '/invalid') {
          request.response.headers.contentType = ContentType.json;
          request.response.write('{"code":401}');
        } else if (request.uri.path == '/signed') {
          request.response
            ..statusCode = HttpStatus.found
            ..headers.set(HttpHeaders.locationHeader, media);
        } else {
          expect(request.headers.value(HttpHeaders.rangeHeader), 'bytes=0-63');
          request.response.statusCode = HttpStatus.partialContent;
          request.response.headers.contentType = ContentType('video', 'mp4');
          request.response.headers.set('Content-Range', 'bytes 0-7/700');
          request.response.add(const [0, 0, 0, 8, 102, 116, 121, 112]);
        }
        await request.response.close();
      });
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'cancel') return null;
        expect(call.arguments['url'], moon);
        expect(call.arguments['scanScript'], isEmpty);
        return result(++loads == 1 ? '/invalid' : signed, playerReferer: from);
      });

      final stream = await IosWebViewResolver().resolve(moon, referer: from);
      expect(loads, 2);
      expect(requests, ['/invalid', signed, media]);
      expect(stream.mediaUrl, base.resolve(media).toString());
      expect(stream.type, 'video/mp4');
      expect(stream.expiresAtMs, isNotNull);
    },
  );

  test('probes without a Range when the CDN rejects a tiny range', () async {
    final ranges = <String?>[];
    cdn.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      ranges.add(range);
      if (range != null) {
        request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      } else {
        request.response.headers.contentType = ContentType.binary;
        request.response.add(const [0, 0, 0, 8, 102, 116, 121, 112]);
      }
      await request.response.close();
    });
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'cancel') return null;
      loads++;
      return result('/opaque');
    });
    final stream = await IosWebViewResolver().resolve(page);
    expect(stream.type, 'video/mp4');
    expect(ranges, ['bytes=0-63', null]);
    expect(loads, 1);
  });

  test(
    'uses a verified browser stream immediately and preserves its URL',
    () async {
      const signed = 'https://media.example.test/opaque?token=abc%252Fxyz';
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'cancel') return null;
        loads++;
        return {
          'url': signed,
          'type': 'video/mp4',
          'verified': true,
          'referer': referer,
        };
      });
      final stream = await IosWebViewResolver().resolve(page);
      expect(loads, 1);
      expect(stream.mediaUrl, signed);
      expect(stream.urlForRule(rule), signed);
    },
  );

  test(
    'keeps the verified Tencent video URL with its CDN-compatible headers',
    () async {
      const cdnUrl =
          'https://groupvideo.photo.qq.com/media/episode?token=p%252Fq';
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'cancel') return null;
        return {
          'url': cdnUrl,
          'type': 'video/mp4',
          'verified': true,
          'referer': referer,
          'userAgent': 'fixture-browser',
        };
      });
      final stream = await IosWebViewResolver().resolve(page);
      expect(stream.mediaUrl, cdnUrl);
      expect(stream.headers, {'User-Agent': 'fixture-browser'});
    },
  );

  test(
    'keeps the actual non-HLS format and resolves MOV API results directly',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'cancel') return null;
        return {...result('/video'), 'verified': true, 'type': 'video/webm'};
      });
      final stream = await IosWebViewResolver().resolve(page);
      expect(stream.type, 'video/webm');
      expect(
        PlayInfo(url: stream.url, type: stream.type).isProgressiveMp4,
        isFalse,
      );
      expect(
        const PlayInfo(
          url: 'https://media.example.test/file.FLv',
        ).isProgressiveMp4,
        isFalse,
      );
      expect(
        const PlayInfo(
          url: 'https://media.example.test/opaque?sign=a%252F',
        ).isProgressiveMp4,
        isTrue,
      );
      final clip = base.resolve('/clip.MOV?token=p%252Fq').toString();
      final resolved =
          await PlayResolver(
            webview: IosWebViewResolver(),
            iosPlayback: true,
          ).resolveEpisode(
            episodeUrl: clip,
            rule: const KazumiRule(
              api: '4',
              name: 'fixture-api',
              baseURL: 'https://media.example.test/',
              chapterMode: 'api',
            ),
          );
      expect(resolved.mediaUrl, clip);
      expect(resolved.type, 'video/quicktime');
    },
  );
}
