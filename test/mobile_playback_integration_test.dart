import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kchan/api/bangumi_api.dart';
import 'package:kchan/api/cast/cast_media_server.dart';
import 'package:kchan/api/cover_cache.dart';
import 'package:kchan/api/media_cache.dart';
import 'package:kchan/api/playback_artwork.dart';
import 'package:kchan/models.dart';
import 'package:kchan/store/local_store.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.directory);
  final Directory directory;
  @override
  Future<String?> getTemporaryPath() async => directory.path;
  @override
  Future<String?> getApplicationDocumentsPath() async => directory.path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late HttpServer server;
  late Directory temp;
  late String base;
  final original = PathProviderPlatform.instance;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('kchan-integration-');
    PathProviderPlatform.instance = _Paths(temp);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    BangumiApi.debugForceMobile = true;
  });
  tearDown(() async {
    BangumiApi.debugForceMobile = null;
    PathProviderPlatform.instance = original;
    await server.close(force: true);
    await temp.delete(recursive: true);
  });

  test(
    'an immediate background save keeps the newest playback position',
    () async {
      const series = Subject(id: 5688, nameCn: '番剧');
      final progress = ProgressStore();
      await progress.init(temp);
      addTearDown(progress.dispose);
      progress.updatePosition(series, 3, 44, 53000);
      final pending = progress.flush();
      progress.updatePosition(series, 3, 44, 54976);
      await Future.wait([pending, progress.flush()]);
      final restored = ProgressStore();
      await restored.init(temp);
      addTearDown(restored.dispose);
      expect(restored.of(series).lastPositionMs, 54976);
      expect(restored.of(series).lastEpSort, 3);
    },
  );

  test('an old HLS prefetch cannot repopulate a cleared cache', () async {
    final dir = await Directory('${temp.path}/segments').create();
    final cache = MediaCache.instance;
    final filtering = Store.settings.adFilterEnabled;
    final enabled = MediaCache.enabled;
    MediaCache.overrideDir = dir;
    MediaCache.enabled = true;
    Store.settings.adFilterEnabled = false;
    final began = Completer<void>();
    final release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
      Store.settings.adFilterEnabled = filtering;
      MediaCache.enabled = enabled;
      MediaCache.overrideDir = null;
    });
    server.listen((req) async {
      if (req.uri.path == '/index.m3u8') {
        req.response.write(
          '#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\nold.ts\n#EXT-X-ENDLIST\n',
        );
      } else {
        if (!began.isCompleted) began.complete();
        await release.future;
        req.response.write('old segment');
      }
      await req.response.close();
    });
    final download = cache.prefetch('$base/index.m3u8', const {});
    await began.future.timeout(const Duration(seconds: 5));
    final first = cache.clear();
    final second = cache.clear();
    release.complete();
    expect(await download, 0);
    await Future.wait([first, second]);
    expect(await dir.list().toList(), isEmpty);
  });

  test(
    'thumbnail, hero and system artwork decode from a single response',
    () async {
      final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
      );
      final requests = <String>[];
      server.listen((request) async {
        requests.add(request.method);
        request.response.headers.contentType = ContentType('image', 'png');
        request.response.add(png);
        await request.response.close();
      });
      final image = CoverImage('$base/pic/same.png', subjectId: 11);
      final pictures = await Future.wait([
        for (final size in [24, 48, 96])
          readPlaybackArtwork(ResizeImage(image, width: size, height: size)),
      ]);
      for (final photo in pictures) {
        expect(photo, isNotNull);
        expect(photo!.length, greaterThan(10));
      }
      expect(requests, ['GET']);
      await CoverStore.shared.flush();
    },
  );

  test(
    'disk calendar keeps its timestamp, and simultaneous forced refreshes share a request',
    () async {
      final oldTime = DateTime.now().subtract(const Duration(minutes: 9));
      final data = [
        {
          'weekday': 1,
          'weekdayCn': '一',
          'items': [
            {'id': 5671, 'name': 'cached'},
          ],
        },
      ];
      await File('${temp.path}/bgm_cache.json').writeAsString(
        jsonEncode({
          '_v': 2,
          'calendar:result': {
            'at': oldTime.millisecondsSinceEpoch,
            'data': data,
          },
        }),
      );
      await BangumiApi.warmDiskCache();
      var calls = 0;
      var failFirst = false;
      final paths = <String>[];
      final api = BangumiApi(
        client: MockClient((request) async {
          calls++;
          paths.add(request.url.path);
          if (failFirst) {
            failFirst = false;
            return http.Response('temporary failure', 503);
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
          return http.Response(
            jsonEncode([
              {
                'weekday': {'id': 1, 'cn': 'Mon'},
                'items': [
                  {
                    'id': 42,
                    'name': 'current',
                    'air_date': DateTime.now().toIso8601String().substring(
                      0,
                      10,
                    ),
                  },
                ],
              },
            ]),
            200,
          );
        }),
      );
      final cached = await api.calendar();
      expect(cached.first.items.first.id, 5671);
      expect(calls, 0);
      expect(
        BangumiApi.calendarUpdatedAt!.difference(oldTime).inSeconds.abs(),
        lessThan(2),
      );
      addTearDown(BangumiApi.flushDiskCache);
      final fresh = await Future.wait([
        for (var i = 0; i < 10; i++) api.calendar(force: true),
      ]);
      expect(fresh.first.first.items.first.id, 42);
      expect(calls, 1);
      await api.calendar();
      expect(calls, 1);
      failFirst = true;
      final fallback = await api.calendar(force: true);
      expect(fallback.first.items.first.id, 42);
      expect(calls, 3);
      expect(paths[1], isNot(paths[2]));
      await BangumiApi.flushDiskCache();
    },
  );

  test(
    'MP4 cast shares header warmup, sends exact ranges and rejects old episodes',
    () async {
      final hit = <String>[];
      final bytes = List.generate(550000, (i) => i % 251);
      server.listen((request) async {
        final range = request.headers.value('range')!;
        hit.add(range);
        await Future<void>.delayed(const Duration(milliseconds: 35));
        final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)!;
        final from = int.parse(match[1]!);
        final to = int.parse(match[2]!);
        request.response.statusCode = 206;
        request.response.headers.set(
          'Content-Range',
          'bytes $from-$to/${bytes.length}',
        );
        request.response.add(bytes.sublist(from, to + 1));
        await request.response.close();
      });
      final relay = CastMediaServer(
        lanIpOverride: '127.0.0.1',
        bindAddress: InternetAddress.loopbackIPv4,
      );
      addTearDown(relay.stop);
      final url = Uri.parse(
        (await relay.prepare(url: '$base/video.mp4', isHls: false))!,
      );
      final one = await http.get(url, headers: {'Range': 'bytes=0-2'});
      expect(one.statusCode, 206);
      expect(one.bodyBytes, bytes.sublist(0, 3));
      expect(hit, ['bytes=0-524287']);
      final slice = await http.get(
        url,
        headers: {'Range': 'bytes=524285-524302'},
      );
      expect(slice.bodyBytes, bytes.sublist(524285, 524303));
      expect(hit.last, 'bytes=524288-524302');
      final invalid = await http.get(
        url,
        headers: {'Range': 'bytes=800000-900000'},
      );
      expect(invalid.statusCode, 416);
      final next = Uri.parse(
        (await relay.prepare(url: '$base/next.mp4', isHls: false))!,
      );
      expect((await http.get(url)).statusCode, 404);
      expect(
        (await http.get(next, headers: {'Range': 'bytes=0-2'})).statusCode,
        206,
      );
    },
  );

  test(
    'upstream ignoring Range is streamed without duplicating the prefix',
    () async {
      final bytes = List.generate(550000, (i) => i % 251);
      server.listen((request) async {
        try {
          request.response.contentLength = bytes.length;
          request.response.add(bytes);
          await request.response.close();
        } catch (_) {}
      });
      final relay = CastMediaServer(
        lanIpOverride: '127.0.0.1',
        bindAddress: InternetAddress.loopbackIPv4,
      );
      addTearDown(relay.stop);
      final url = Uri.parse(
        (await relay.prepare(url: '$base/movie.mp4', isHls: false))!,
      );
      final movie = await http.get(url, headers: {'Range': 'bytes=0-'});
      expect(movie.statusCode, 200);
      expect(movie.bodyBytes.length, bytes.length);
      expect(movie.bodyBytes.last, bytes.last);
    },
  );
}
