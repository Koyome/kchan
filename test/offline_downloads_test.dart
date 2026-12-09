import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/danmaku_source.dart';
import 'package:kchan/api/kazumi_rules.dart';
import 'package:kchan/api/media_cache.dart';
import 'package:kchan/api/offline_downloads.dart';
import 'package:kchan/api/offline_media.dart';
import 'package:kchan/api/play_resolver.dart';
import 'package:kchan/models.dart';

void main() {
  late Directory storage;
  late HttpServer upstream;
  late Future<void> Function(HttpRequest) serve;
  late Uri base;
  late HttpClient client;

  setUp(() async {
    storage = await Directory.systemTemp.createTemp('kchan-offline-test-');
    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = Uri.parse('http://127.0.0.1:${upstream.port}/');
    client = HttpClient();
    upstream.listen((request) => unawaited(serve(request)));
  });

  tearDown(() async {
    client.close(force: true);
    await upstream.close(force: true);
    await storage.delete(recursive: true);
  });

  test('saves a complete local timeline without marked ads', () async {
    final hits = <String>[];
    serve = (r) async {
      hits.add(r.uri.path);
      if (r.uri.path == '/index.m3u8') {
        await _send(
          r,
          utf8.encode('''
#EXTM3U
#EXT-X-TARGETDURATION:5
#EXT-X-DATERANGE:ID="ad",CLASS="com.apple.hls.interstitial",START-DATE="2026-01-01T00:00:00Z",X-ASSET-URI="separate-ad.m3u8"
#EXTINF:5.0,
start.ts
#EXT-X-DISCONTINUITY
#EXT-X-CUE-OUT:5
#EXTINF:5.0,
commercial.ts
#EXT-X-CUE-IN
#EXT-X-DISCONTINUITY
#EXTINF:5.0,
finish.ts
#EXT-X-ENDLIST
'''),
        );
      } else {
        await _send(r, utf8.encode(r.uri.path));
      }
    };
    final progress = <OfflineProgress>[];
    final pack = await OfflineMedia(
      progress.add,
    ).save(base.resolve('index.m3u8'), const {}, storage, hls: true);
    expect(pack.removedAds, 1);
    expect(hits, unorderedEquals(['/index.m3u8', '/start.ts', '/finish.ts']));
    expect(progress.map((p) => p.completed), [0, 1, 2]);
    expect(progress.map((p) => p.total), [2, 2, 2]);
    final manifest = await File('${storage.path}/index.m3u8').readAsString();
    expect(manifest, contains('#EXT-X-ENDLIST'));
    expect(manifest, isNot(contains('commercial')));
    expect(manifest, isNot(contains('ASSET-URI')));
    expect(manifest, isNot(contains('CUE')));
    expect(
      pack.files.keys,
      unorderedEquals(['index.m3u8', 'media0.ts', 'media1.ts']),
    );
  });

  test('saves fMP4 with the original decoder setup across a removed insert', () async {
    final hits = <String>[];
    serve = (r) async {
      hits.add(r.uri.path);
      if (r.uri.path == '/index.m3u8') {
        await _send(r, utf8.encode('''
#EXTM3U
#EXT-X-TARGETDURATION:6
#EXT-X-MAP:URI="original-init.mp4"
#EXTINF:6,
begin1.m4s
#EXTINF:6,
begin2.m4s
#EXT-X-MAP:URI="insert-init.mp4"
#EXTINF:6,
insert.m4s
#EXT-X-MAP:URI="original-init.mp4"
#EXTINF:6,
finish1.m4s
#EXTINF:6,
finish2.m4s
#EXT-X-ENDLIST
'''));
      } else {
        await _send(r, utf8.encode(r.uri.path));
      }
    };
    final pack = await OfflineMedia((_) {}).save(
      base.resolve('index.m3u8'), const {}, storage, hls: true,
    );
    expect(pack.removedAds, 1);
    expect(hits, unorderedEquals([
      '/index.m3u8', '/original-init.mp4', '/begin1.m4s', '/begin2.m4s',
      '/finish1.m4s', '/finish2.m4s',
    ]));
    final manifest = await File('${storage.path}/index.m3u8').readAsString();
    expect('#EXT-X-MAP:'.allMatches(manifest), hasLength(2));
    expect(manifest, isNot(contains('insert')));
    expect('#EXTINF:'.allMatches(manifest), hasLength(4));
  });

  test('cuts a dated ad whose start and end align with segments', () async {
    final seen = <String>[];
    serve = (r) async {
      seen.add(r.uri.path);
      await _send(
        r,
        utf8.encode(
          r.uri.path == '/dated.m3u8'
              ? '''
#EXTM3U
#EXT-X-TARGETDURATION:5
#EXT-X-PROGRAM-DATE-TIME:2026-01-01T00:00:00.000Z
#EXTINF:5.0,
start.ts
#EXT-X-DATERANGE:ID="scte",START-DATE="2026-01-01T00:00:05.000Z",SCTE35-OUT=0x1234
#EXTINF:5.0,
commercial.ts
#EXT-X-DATERANGE:ID="scte",END-DATE="2026-01-01T00:00:10.000Z",SCTE35-IN=0x5678
#EXTINF:5.0,
finish.ts
#EXT-X-ENDLIST
'''
              : r.uri.path,
        ),
      );
    };
    final pack = await OfflineMedia(
      (_) {},
    ).save(base.resolve('dated.m3u8'), const {}, storage, hls: true);
    expect(pack.removedAds, 1);
    expect(seen, unorderedEquals(['/dated.m3u8', '/start.ts', '/finish.ts']));
  });

  test('cuts a fragment crossing an ad boundary and still rejects a live download', () async {
    final seen = <String>[];
    serve = (r) async {
      seen.add(r.uri.path);
      if (!r.uri.path.endsWith('.m3u8')) {
        await _send(r, utf8.encode(r.uri.path));
        return;
      }
      await _send(r, utf8.encode('''
#EXTM3U
#EXT-X-TARGETDURATION:5
#EXT-X-CUE-OUT:3
#EXTINF:5.0,
mixed.ts
#EXTINF:5.0,
finish.ts
${r.uri.path == '/mixed.m3u8' ? '#EXT-X-ENDLIST' : ''}
'''));
    };
    final pack = await OfflineMedia((_) {}).save(
      base.resolve('mixed.m3u8'), const {}, storage, hls: true,
    );
    expect(pack.removedAds, 1);
    expect(pack.adRemovals.single.blocks.single.endMs, 5000);
    expect(seen, ['/mixed.m3u8', '/finish.ts']);
    await expectLater(
      OfflineMedia((_) {}).save(base.resolve('live.m3u8'), const {}, storage, hls: true),
      throwsA(isA<OfflineMediaException>()),
    );
  });

  test(
    'stores HLS initialization, byte ranges, keys and linked audio locally',
    () async {
      final blob = List.generate(30, (i) => i);
      final ranges = <String>[];
      serve = (r) async {
        final manifest = switch (r.uri.path) {
          '/master.m3u8' =>
            '''
#EXTM3U
#EXT-X-VERSION:7
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="Original",DEFAULT=YES,URI="audio.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=500,AUDIO="audio"
video.m3u8
''',
          '/audio.m3u8' =>
            '''
#EXTM3U
#EXT-X-TARGETDURATION:4
#EXTINF:4.0,
audio.aac
#EXT-X-ENDLIST
''',
          '/video.m3u8' =>
            '''
#EXTM3U
#EXT-X-VERSION:7
#EXT-X-TARGETDURATION:2
#EXT-X-KEY:METHOD=AES-128,URI="key",IV=0x00000000000000000000000000000000
#EXT-X-MAP:URI="container.mp4",BYTERANGE="8@0"
#EXTINF:2.0,
#EXT-X-BYTERANGE:6@8
container.mp4
#EXTINF:2.0,
#EXT-X-BYTERANGE:6
container.mp4
#EXT-X-ENDLIST
''',
          _ => null,
        };
        if (manifest != null) {
          await _send(r, utf8.encode(manifest));
        } else if (r.uri.path == '/container.mp4') {
          final header = r.headers.value(HttpHeaders.rangeHeader)!;
          ranges.add(header);
          final parts = header.substring(6).split('-').map(int.parse).toList();
          r.response.statusCode = 206;
          r.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes ${parts[0]}-${parts[1]}/${blob.length}',
          );
          await _send(r, blob.sublist(parts[0], parts[1] + 1));
        } else {
          await _send(r, r.uri.path == '/key' ? List.filled(16, 1) : [1, 2, 3]);
        }
      };
      final pack = await OfflineMedia(
        (_) {},
      ).save(base.resolve('master.m3u8'), const {}, storage, hls: true);
      expect(
        ranges,
        unorderedEquals(['bytes=0-7', 'bytes=8-13', 'bytes=14-19']),
      );
      final master = await File('${storage.path}/index.m3u8').readAsString();
      final video = await File(
        '${storage.path}/index-video.m3u8',
      ).readAsString();
      expect(master, contains('AUDIO="audio"'));
      expect(master, isNot(contains('URI="audio.m3u8"')));
      expect(video, contains('#EXT-X-KEY:METHOD=AES-128,URI="media'));
      expect(video, isNot(contains('BYTERANGE')));
      expect(pack.files.values, containsAll([16, 8, 6, 3]));
    },
  );

  test(
    'MP4 reconnects at the validated offset and can be read and seeked offline',
    () async {
      final bytes = _movie();
      var calls = 0;
      serve = (r) async {
        calls++;
        r.response.headers.set(HttpHeaders.etagHeader, '"sample"');
        if (calls == 1) {
          final socket = await r.response.detachSocket(writeHeaders: false);
          socket.add(
            ascii.encode(
              'HTTP/1.1 200 OK\r\n'
              'Content-Length: ${bytes.length}\r\nETag: "sample"\r\nConnection: close\r\n\r\n',
            ),
          );
          socket.add(bytes.sublist(0, 24));
          await socket.flush();
          await socket.close();
        } else {
          expect(r.headers.value(HttpHeaders.rangeHeader), 'bytes=24-');
          expect(r.headers.value(HttpHeaders.ifRangeHeader), '"sample"');
          r.response.statusCode = 206;
          r.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes 24-${bytes.length - 1}/${bytes.length}',
          );
          await _send(r, bytes.sublist(24));
        }
      };
      final url = base.resolve('ad/direct.mp4?preview=sample.m3u8&token=a%252Fb');
      final stream = ResolvedStream(url: url.toString());
      expect(stream.isHls, isFalse);
      final progress = <OfflineProgress>[];
      final pack = await OfflineMedia(
        progress.add,
      ).save(url, const {}, storage, hls: stream.isHls);
      expect(pack.removedAds, 0);
      expect(calls, 2);
      expect(progress.last.bytes, bytes.length);
      expect(progress.last.totalBytes, bytes.length);
      expect(await File('${storage.path}/video.mp4').readAsBytes(), bytes);
      await upstream.close(force: true);

      final playback = await OfflinePlayback.start(
        storage,
        pack.entry,
        pack.files,
      );
      addTearDown(playback.close);
      final uri = Uri.parse(playback.url);
      final get = await client.getUrl(uri);
      get.headers.set(HttpHeaders.rangeHeader, 'bytes=-8');
      final response = await get.close();
      expect(response.statusCode, 206);
      expect(
        response.headers.value(HttpHeaders.contentRangeHeader),
        'bytes ${bytes.length - 8}-${bytes.length - 1}/${bytes.length}',
      );
      expect(
        await response.expand((bytes) => bytes).toList(),
        bytes.sublist(bytes.length - 8),
      );

      final head = await (await client.headUrl(uri)).close();
      expect(head.contentLength, bytes.length);
      await head.drain<void>();
      final wrongPath = await (await client.getUrl(
        uri.resolve('complete.json'),
      )).close();
      expect(wrongPath.statusCode, 404);
      await wrongPath.drain<void>();
    },
  );

  test(
    'downloads a CDN-capped MP4 concurrently with correct byte ordering',
    () async {
      const cap = 128 * 1024;
      final bytes = _movie(cap * 9);
      var active = 0;
      var peak = 0;
      final ranges = <(int, int)>[];
      serve = (request) async {
        final raw = request.headers.value(HttpHeaders.rangeHeader)!;
        final interval = raw.substring(6).split('-').map(int.parse).toList();
        final start = interval[0];
        final end = min(bytes.length - 1, min(start + cap - 1, interval[1]));
        ranges.add((start, end));
        active++;
        peak = max(peak, active);
        await Future<void>.delayed(const Duration(milliseconds: 35));
        final response = request.response;
        response.statusCode = 206;
        response.headers.contentType = ContentType('video', 'mp4');
        response.headers.set(HttpHeaders.etagHeader, '"vod"');
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${bytes.length}',
        );
        await _send(request, bytes.sublist(start, end + 1));
        active--;
      };
      final progress = <OfflineProgress>[];
      final pack = await OfflineMedia(
        progress.add,
      ).save(base.resolve('signed'), const {}, storage, hls: false);
      expect(peak, greaterThan(1));
      expect(ranges.length, 10);
      expect(pack.files[pack.entry], bytes.length);
      expect(progress.last.bytes, bytes.length);
      expect(progress.last.totalBytes, bytes.length);
      final file = File('${storage.path}/video.mp4');
      expect(await sha256.bind(file.openRead()).first, sha256.convert(bytes));
    },
  );

  for (final rangeStatus in [HttpStatus.ok, HttpStatus.forbidden]) {
    test(
      'restarts with a full response after HTTP $rangeStatus on later ranges',
      () async {
        final bytes = _movie(256 * 1024);
        var ordinary = 0;
        serve = (request) async {
          final range = request.headers.value(HttpHeaders.rangeHeader);
          if (range?.startsWith('bytes=0-') == true) {
            request.response.statusCode = HttpStatus.partialContent;
            request.response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes 0-65535/${bytes.length}',
            );
            await _send(request, bytes.sublist(0, 65536));
          } else if (range == null) {
            ordinary++;
            await _send(request, bytes);
          } else if (rangeStatus == HttpStatus.ok) {
            await _send(request, bytes);
          } else {
            request.response.statusCode = rangeStatus;
            await request.response.close();
          }
        };
        await OfflineMedia(
          (_) {},
        ).save(base.resolve('video.mp4'), const {}, storage, hls: false);
        expect(ordinary, 1);
        final file = File('${storage.path}/video.mp4');
        expect(await sha256.bind(file.openRead()).first, sha256.convert(bytes));
      },
    );
  }

  test(
    'refreshes a rejected media URL and restores its independently saved danmaku',
    () async {
      final comments = Completer<List<DanmakuItem>>();
      final offline = OfflineDownloads(
        storage: () async => storage,
        fetchDanmaku: (request) {
          expect(request.danmakuSort, 1);
          return comments.future;
        },
      );
      final request = OfflineRequest(
        subject: Subject.fromJson({'id': 1, 'name': '测试'}),
        rule: KazumiRule.fromJson({'name': 'moonci'}),
        line: '线路 2',
        page: '/episode',
        title: '第一集',
        sort: 13,
        danmakuSort: 1,
      );
      final calls = <bool>[];
      serve = (r) async {
        if (r.uri.path == '/expired.mp4') {
          r.response.statusCode = 401;
          await r.response.close();
        } else {
          expect(r.uri.pathSegments.single, '番.mp4');
          expect(r.uri.queryParameters['value'], '=');
          await _send(r, _movie());
        }
      };
      offline.setResolver((req, stop) async {
        expect(req.page, '/episode');
        calls.add(stop.refreshSource);
        return ResolvedStream(
          url: base
              .resolve(
                stop.refreshSource
                    ? '%25E7%2595%25AA.mp4?value=%253D'
                    : 'expired.mp4',
              )
              .toString(),
        );
      });
      expect(await offline.enqueue([request]), 1);
      final item = offline.items.single;
      await _until(() => item.state == OfflineState.ready);
      expect(calls, [false, true]);
      expect(item.danmakuSaved, isFalse);
      comments.complete(const [
        DanmakuItem(
          timeMs: 1234,
          text: '看到了',
          mode: DanmakuMode.top,
          color: 0x3366ff,
          source: 'fixture',
        ),
      ]);
      await _until(() => item.danmakuSaved);

      final restored = OfflineDownloads(storage: () async => storage);
      await restored.load();
      final saved = restored.items.single;
      expect(saved.state, OfflineState.ready);
      expect(saved.danmakuSaved, isTrue);
      final danmaku = (await restored.danmakuFor(saved)).single;
      expect(
        (
          danmaku.timeMs,
          danmaku.text,
          danmaku.mode,
          danmaku.color,
          danmaku.source,
        ),
        (1234, '看到了', DanmakuMode.top, 0x3366ff, 'fixture'),
      );
    },
  );

  test('truncated MP4 is rejected even with a clean HTTP response', () async {
    final bytes = _movie();
    serve = (r) async => _send(r, bytes.sublist(0, bytes.length - 3));
    await expectLater(
      OfflineMedia(
        (_) {},
      ).save(base.resolve('direct.mp4'), const {}, storage, hls: false),
      throwsA(isA<OfflineMediaException>()),
    );
    expect(await File('${storage.path}/video.mp4').exists(), isFalse);
  });

  test(
    'keeps selected lines distinct and never restores missing files as ready',
    () async {
      const good = SourceFixture('好线路', '/good.mp4');
      const broken = SourceFixture('坏线路', '/broken.m3u8');
      final goodRequest = _request(good);
      final badRequest = _request(broken);
      final calls = <String>[];
      serve = (r) async {
        if (r.uri.path == good.path) {
          await _send(r, _movie());
        } else if (r.uri.path == broken.path) {
          await _send(
            r,
            utf8.encode('''
#EXTM3U
#EXT-X-TARGETDURATION:4
#EXTINF:4.0,
missing.ts
#EXT-X-ENDLIST
'''),
          );
        } else {
          r.response.statusCode = 404;
          await r.response.close();
        }
      };
      final manager = OfflineDownloads(storage: () async => storage);
      manager.setResolver((request, _) async {
        calls.add(request.line);
        return ResolvedStream(url: base.resolve(request.page).toString());
      });
      expect(await manager.enqueue([badRequest, goodRequest, goodRequest]), 2);
      final goodItem = manager.items.firstWhere(
        (i) => i.request.line == good.name,
      );
      final badItem = manager.items.firstWhere(
        (i) => i.request.line == broken.name,
      );
      await _until(
        () =>
            goodItem.state == OfflineState.ready &&
            badItem.state == OfflineState.failed,
      );
      expect(calls, [broken.name, good.name]);
      expect(goodItem.fraction, 1);
      expect(badItem.state, OfflineState.failed);
      expect(badItem.fraction, isNot(1));
      await expectLater(
        manager.open(badItem),
        throwsA(isA<OfflineMediaException>()),
      );

      final restored = OfflineDownloads(storage: () async => storage);
      await restored.load();
      final local = restored.items.firstWhere(
        (i) => i.request.line == good.name,
      );
      expect(local.state, OfflineState.ready);
      final file = File(
        '${storage.path}/offline-v1/${goodRequest.id}/content/video.mp4',
      );
      await file.writeAsBytes([0]);
      await expectLater(
        restored.open(local),
        throwsA(isA<OfflineMediaException>()),
      );
      expect(local.state, OfflineState.failed);
    },
  );
  test(
    'three media transfers overlap and paused or deleted tasks free a slot',
    () async {
      final release = Completer<void>();
      final requested = <String>{};
      serve = (request) async {
        requested.add(request.uri.path);
        await release.future;
        try {
          await _send(request, _movie());
        } on HttpException {
          // The client can close a paused or deleted request.
        } on SocketException {
          // The client can close a paused or deleted request.
        }
      };
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final offline = OfflineDownloads(storage: () async => storage);
      offline.setResolver(
        (request, _) async =>
            ResolvedStream(url: base.resolve(request.page).toString()),
      );
      final entries = [
        for (var i = 1; i <= 5; i++)
          _request(SourceFixture('线路 $i', '/$i.mp4')),
      ];
      expect(await offline.enqueue(entries), 5);
      final items = offline.items.reversed.toList();
      await _until(() => requested.length >= 3);
      expect(requested, unorderedEquals(['/1.mp4', '/2.mp4', '/3.mp4']));
      expect(
        items.take(3).map((item) => item.state),
        everyElement(OfflineState.downloading),
      );
      expect(
        items.skip(3).map((item) => item.state),
        everyElement(OfflineState.queued),
      );

      offline.pause(items[0]);
      await _until(() => requested.contains('/4.mp4'));
      expect(items[0].state, OfflineState.paused);
      await offline.delete(items[1]);
      await _until(() => requested.contains('/5.mp4'));
      expect(offline.items, isNot(contains(items[1])));
      expect(
        items.skip(2).map((item) => item.state),
        everyElement(OfflineState.downloading),
      );
      release.complete();
      await _until(
        () => items.skip(2).every((item) => item.state == OfflineState.ready),
      );
      offline.retry(items[0]);
      await _until(() => items[0].state == OfflineState.ready);
    },
  );

  test('only complete playable extensionless MP4s become cache hits', () async {
    final cache = MediaCache.instance;
    MediaCache.overrideDir = Directory('${storage.path}/cache');
    MediaCache.enabled = true;
    addTearDown(() async {
      await cache.clear();
      MediaCache.overrideDir = null;
      MediaCache.enabled = false;
    });
    final movie = _movie();
    serve = (request) => _send(
      request,
      request.uri.path == '/media' ? movie : utf8.encode('broken'),
    );
    final good = base.resolve('/media?preview=sample.m3u8&tag=advert').toString();
    final broken = base.resolve('/broken').toString();

    final first = await cache.prepare(good, const {}, isMp4: true);
    expect(first.playUrl, good);
    expect(first.fileCacheKey, isNotNull);
    await cache.prewarmFile(broken, const {}, isMp4: true);
    expect(
      (await cache.prepare(broken, const {}, isMp4: true)).playUrl,
      broken,
    );
    await cache.prewarmFile(good, const {}, isMp4: true);
    final cached = await cache.prepare(good, const {}, isMp4: true);
    expect(await File(cached.playUrl).readAsBytes(), movie);
  });
}

class SourceFixture {
  const SourceFixture(this.name, this.path);
  final String name;
  final String path;
}

OfflineRequest _request(SourceFixture source) => OfflineRequest(
  subject: Subject.fromJson({'id': 1, 'name': '示例'}),
  rule: KazumiRule.fromJson({'name': '测试源'}),
  line: source.name,
  page: source.path,
  title: '第 1 集',
  sort: 1,
);

Future<void> _send(HttpRequest request, List<int> bytes) async {
  request.response.contentLength = bytes.length;
  request.response.add(bytes);
  await request.response.close();
}

List<int> _movie([int mediaLength = 32]) => [
  ..._atom('ftyp', ascii.encode('mp42')),
  ..._atom('moov', List.filled(12, 0)),
  ..._atom('mdat', List.generate(mediaLength, (i) => i % 251)),
];

List<int> _atom(String type, List<int> bytes) => [
  ...(ByteData(4)..setUint32(0, bytes.length + 8)).buffer.asUint8List(),
  ...ascii.encode(type),
  ...bytes,
];

Future<void> _until(bool Function() condition) async {
  for (var attempt = 0; !condition() && attempt < 100; attempt++) {
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }
  expect(condition(), isTrue);
}
