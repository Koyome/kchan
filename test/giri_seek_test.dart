import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/giri_range_cache.dart';
import 'package:kchan/api/media_cache.dart';

Future<({int status, String? range, List<int> bytes})> get(
  HttpClient c,
  Uri url, [
  String? range,
  String method = 'GET',
]) async {
  final req = await c.openUrl(method, url);
  req.followRedirects = false;
  if (range != null) req.headers.set('range', 'bytes=$range');
  final res = await req.close().timeout(const Duration(seconds: 4));
  return (
    status: res.statusCode,
    range: res.headers.value('content-range'),
    bytes: await res.fold<List<int>>([], (v, b) => v..addAll(b)),
  );
}

void main() {
  test(
    'MP4 box sizes locate the tail index only when verified by the header',
    () {
      final prefix = ByteData(128)
        ..setUint32(0, 32)
        ..setUint32(4, 0x66747970)
        ..setUint32(32, 8)
        ..setUint32(36, 0x66726565)
        ..setUint32(40, 294841605)
        ..setUint32(44, 0x6d646174);
      final bytes = prefix.buffer.asUint8List();
      expect(GiriRangeCache.trailingIndex(bytes, 295836667), 294841645);
      prefix.setUint32(40, 1);
      prefix.setUint64(48, 294841605);
      expect(GiriRangeCache.trailingIndex(bytes, 295836667), 294841645);
      expect(GiriRangeCache.trailingIndex(bytes, 44000), isNull);
      prefix.setUint32(44, 0x6d6f6f76);
      expect(GiriRangeCache.trailingIndex(bytes, 295836667), isNull);
      prefix.setUint32(44, 0x6d646174);
      prefix.setUint32(40, 0);
      expect(GiriRangeCache.trailingIndex(bytes, 295836667), isNull);
    },
  );

  late HttpServer origin;
  late HttpServer local;
  late GiriRangeCache session;
  late Uri url;
  late HttpClient client;
  final data = List.generate(12593, (i) => i % 251);
  final reads = <int>[];
  final segments = <String>[];
  var failed = false;
  var cutAfter = 0;
  var unavailableAt = -1;
  Completer<void>? holdFirst;
  Completer<void>? delayedRepair;
  Completer<void>? repairStarted;
  var holdHeader = false;
  var dribble = false;
  late Directory dir;
  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('kchan-giri-');
    MediaCache.overrideDir = dir;
    MediaCache.enabled = true;
    MediaCache.autoPrefetch = true;
    origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin.listen((req) async {
      final out = req.response;
      if (req.uri.path == '/root.m3u8') {
        out.write('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=500000\nvod.m3u8\n');
      } else if (req.uri.path == '/vod.m3u8') {
        out.write('#EXTM3U\n#EXT-X-TARGETDURATION:4\n');
        for (var i = 0; i < 40; i++) {
          out.write('#EXTINF:4.0,\nseg$i.ts\n');
        }
        out.write('#EXT-X-ENDLIST\n');
      } else if (req.uri.path.endsWith('.ts')) {
        segments.add(req.uri.path);
        out.contentLength = 1024;
        out.add(data.sublist(0, 1024));
      } else {
        final values = req.headers.value('range')!.substring(6).split('-');
        final start = int.parse(values[0]);
        final end = min(int.parse(values[1]), data.length - 1);
        reads.add(start);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        if (dribble && start > 0) {
          // The original stream drips more bytes while the repair is opening.
          await Future<void>.delayed(const Duration(milliseconds: 180));
        }
        if (start == 64 && delayedRepair != null) {
          if (!repairStarted!.isCompleted) repairStarted!.complete();
          await delayedRepair!.future;
        }
        final wait = holdFirst;
        if (start == 0 && wait != null) {
          holdFirst = null;
          if (holdHeader) await wait.future;
          out.statusCode = 206;
          out.bufferOutput = false;
          out.contentLength = end + 1;
          out.headers.set('content-range', 'bytes 0-$end/${data.length}');
          try {
            out.add(data.sublist(0, 64));
            await out.flush();
            var n = 64;
            while (dribble && !wait.isCompleted) {
              await Future<void>.delayed(const Duration(milliseconds: 120));
              out.add([data[n++]]);
              await out.flush();
            }
            await wait.future;
            out.add(data.sublist(n, end + 1));
            await out.close();
          } on IOException {
            // Old episode was released while the response was pending.
          }
          return;
        }
        if (start == unavailableAt) {
          unavailableAt = -1;
          out.statusCode = 503;
        } else if (start > end) {
          out.statusCode = 416;
        } else {
          out.statusCode = 206;
          out.headers.set(
            'content-range',
            'bytes ${failed ? start + 1 : start}-$end/${data.length}',
          );
          if (cutAfter > 0) {
            // A chunked 206 ends before the promised Content-Range.
            final count = cutAfter;
            cutAfter = 0;
            out.add(data.sublist(start, start + count));
            await out.flush();
            await Future<void>.delayed(const Duration(milliseconds: 35));
            await out.close();
            return;
          }
          out.contentLength = end - start + 1;
          out.add(data.sublist(start, end + 1));
        }
      }
      await out.close();
    });
  });
  tearDownAll(() async {
    await origin.close(force: true);
    await MediaCache.instance.clear();
    if (await dir.list().isEmpty) await dir.delete();
  });
  setUp(() async {
    failed = false;
    cutAfter = 0;
    unavailableAt = -1;
    holdFirst = null;
    delayedRepair = null;
    repairStarted = null;
    dribble = false;
    holdHeader = false;
    reads.clear();
    segments.clear();
    client = HttpClient();
    local = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    url = Uri.parse('http://127.0.0.1:${local.port}/range.mp4');
    session = GiriRangeCache(
      Uri.parse('http://127.0.0.1:${origin.port}/origin.mp4'),
      {},
      blockSize: 1024,
    );
    local.listen(session.serve);
  });
  tearDown(() async {
    client.close(force: true);
    session.close();
    await local.close(force: true);
  });

  test(
    'Giri direct policy excludes unrelated CDNs, playlists and init segments',
    () {
      expect(
        GiriRangeCache.supports(
          'https://ana.girigirilove.com/full.mp4?token=1',
        ),
        isTrue,
      );
      for (final url in [
        'http://ana.girigirilove.com/1.mp4',
        'https://notgirigirilove.com/1.mp4',
        'https://ana.girigirilove.com/init.mp4',
        'https://ana.girigirilove.com/1.m3u8',
        'https://ana.girigirilove.com.evil.invalid/clip.mp4',
      ]) {
        expect(GiriRangeCache.supports(url), isFalse);
      }
    },
  );
  test(
    'MP4 two-byte probe, metadata, arbitrary seeks and backtracking reuse actual bytes',
    () async {
      final probe = await get(client, url, '0-1');
      expect(probe.status, 206);
      expect(probe.range, 'bytes 0-1/12593');
      expect(probe.bytes, [0, 1]);
      expect(
        (await get(client, url, '-100')).bytes,
        data.sublist(data.length - 100),
      );
      expect(
        (await get(client, url, '3180-6201')).bytes,
        data.sublist(3180, 6202),
      );
      final hits = reads.length;
      expect(
        (await get(client, url, '3190-6099')).bytes,
        data.sublist(3190, 6100),
      );
      expect((await get(client, url, '2-256')).bytes, data.sublist(2, 257));
      expect(reads.length, hits);
      expect((await get(client, url, '13500-')).status, 416);
      expect((await get(client, url, '20-10')).status, 416);
      expect((await get(client, url, '0-1', 'HEAD')).bytes, isEmpty);
    },
  );
  test(
    'MP4 duplicate simultaneous seeks share upstream and window is bounded',
    () async {
      final results = await Future.wait(
        List.generate(3, (_) => get(client, url, '991-1450')),
      );
      expect(reads, [991]);
      for (final result in results) {
        expect(result.bytes, data.sublist(991, 1451));
      }
      expect((await get(client, url)).bytes, data);
      expect(session.bufferedBytes, lessThanOrEqualTo(48 * 1024));
      expect((await get(client, url, '12340-')).bytes, data.sublist(12340));
    },
  );
  test('新集前缀可用即送到播放器，后续响应不阻塞首包', () async {
    final gate = holdFirst = Completer<void>();
    try {
      final req = await client.getUrl(url);
      req.headers.set('range', 'bytes=0-899');
      final res = await req.close().timeout(const Duration(seconds: 1));
      final chunks = StreamIterator<List<int>>(res);
      expect(
        await chunks.moveNext().timeout(const Duration(seconds: 1)),
        isTrue,
      );
      expect(chunks.current, data.sublist(0, 64));
      gate.complete();
      final bytes = [...chunks.current];
      while (await chunks.moveNext()) {
        bytes.addAll(chunks.current);
      }
      expect(bytes, data.sublist(0, 900));
      expect(reads, [0]);
    } finally {
      if (!gate.isCompleted) gate.complete();
    }
  });

  test('切到下一集时 0-1 探测成功，首块随后停住，原响应从准确断点继续', () async {
    final gate = holdFirst = Completer<void>();
    try {
      expect((await get(client, url, '0-1')).bytes, [0, 1]);
      final result = await get(
        client,
        url,
        '0-899',
      ).timeout(const Duration(seconds: 4));
      expect(result.range, 'bytes 0-899/12593');
      expect(result.bytes, data.sublist(0, 900));
      expect(reads, [0, 64]);
    } finally {
      gate.complete();
    }
  });

  test('索引所在分块零星到达时，并发请求不必等它从头下载，也不重复补读', () async {
    final gate = holdFirst = Completer<void>();
    dribble = true;
    try {
      expect((await get(client, url, '0-1')).bytes, [0, 1]);
      final requests = await Future.wait([
        get(client, url, '890-980'),
        get(client, url, '890-980'),
      ]).timeout(const Duration(seconds: 4));
      for (final result in requests) {
        expect(result.bytes, data.sublist(890, 981));
      }
      expect(reads, [0, 890]);
    } finally {
      gate.complete();
    }
  });

  test('连续读取首帧时零星字节不能一直重置等待时间', () async {
    final gate = holdFirst = Completer<void>();
    dribble = true;
    try {
      final result = await get(
        client,
        url,
        '0-899',
      ).timeout(const Duration(seconds: 4));
      expect(result.bytes, data.sublist(0, 900));
      expect(reads, hasLength(2));
      expect(reads.last, inInclusiveRange(65, 110));
    } finally {
      gate.complete();
    }
  });

  test('首块截断后补读临时失败，仍可从相同断点继续', () async {
    cutAfter = 337;
    unavailableAt = 337;
    final result = await get(client, url, '0-897');
    expect(result.bytes, data.sublist(0, 898));
    expect(reads, [0, 337, 337]);
  });

  test('新集首个请求收不到响应头时快速重连，迟到的旧响应不覆盖新缓存', () async {
    final gate = holdFirst = Completer<void>();
    holdHeader = true;
    try {
      final result = await get(
        client,
        url,
        '0-800',
      ).timeout(const Duration(seconds: 4));
      expect(result.bytes, data.sublist(0, 801));
      expect(reads, [0, 0]);
    } finally {
      gate.complete();
    }
    expect((await get(client, url, '90-240')).bytes, data.sublist(90, 241));
    expect(reads, [0, 0]);
  });

  test('补读较慢时仍然立即采用已恢复的原连接，不重复发送前缀', () async {
    final original = holdFirst = Completer<void>();
    final other = delayedRepair = Completer<void>();
    final started = repairStarted = Completer<void>();
    try {
      final response = get(client, url, '0-899');
      await started.future.timeout(const Duration(seconds: 4));
      original.complete();
      final result = await response.timeout(const Duration(seconds: 1));
      expect(result.bytes, data.sublist(0, 900));
      expect(reads, [0, 64]);
    } finally {
      if (!original.isCompleted) original.complete();
      other.complete();
    }
  });

  test('切集释放停住的请求，旧集不会再补读或占用新集的连接', () async {
    final gate = holdFirst = Completer<void>();
    try {
      final req = await client.getUrl(url);
      req.headers.set('range', 'bytes=0-899');
      final response = await req.close().timeout(const Duration(seconds: 1));
      final chunks = StreamIterator<List<int>>(response);
      expect(await chunks.moveNext(), isTrue);
      expect(chunks.current, data.sublist(0, 64));
      session.close();
      try {
        expect(
          await chunks.moveNext().timeout(const Duration(seconds: 1)),
          isFalse,
        );
      } on IOException {
        // An interrupted response with Content-Length may signal early EOF.
      }
      expect(session.bufferedBytes, 0);
      expect(reads, [0]);
    } finally {
      gate.complete();
    }
  });

  test('首块临时 503 时重试一次，避免把异常地址交还播放器', () async {
    unavailableAt = 0;
    final result = await get(client, url, '0-900');
    expect(result.status, 206);
    expect(result.bytes, data.sublist(0, 901));
    expect(reads, [0, 0]);
  });

  test('Giri 切集后首块中断，从已交付的最后一个字节继续，保留尾部索引', () async {
    cutAfter = 337;
    final result = await get(
      client,
      url,
      '0-897',
    ).timeout(const Duration(seconds: 4));
    expect(result.range, 'bytes 0-897/12593');
    expect(result.bytes, data.sublist(0, 898));
    expect(reads, [0, 337]);
    expect(
      (await get(client, url, '-97')).bytes,
      data.sublist(data.length - 97),
    );
  });

  test('MP4 正在播放时下一个分块瞬时 503 不截断当前响应', () async {
    unavailableAt = 1024;
    final result = await get(
      client,
      url,
      '0-1500',
    ).timeout(const Duration(seconds: 4));
    expect(result.bytes, data.sublist(0, 1501));
    expect(reads.where((offset) => offset == 1024).length, 2);
    expect(reads.where((offset) => offset == 0).length, 1);
  });

  test(
    'malformed upstream range redirects without storing incorrect bytes',
    () async {
      failed = true;
      final result = await get(client, url, '330-450');
      expect(result.status, 307);
      expect(session.bufferedBytes, 0);
    },
  );
  test(
    'VOD demand at episode midpoint warms nearby segments and serves byte ranges locally',
    () async {
      final cache = MediaCache.instance;
      final h = await cache.prepare(
        'http://127.0.0.1:${origin.port}/root.m3u8',
        {},
        isHls: true,
        followPlayback: true,
      );
      expect(h.proxied, isTrue);
      addTearDown(() => cache.releasePlayback(h));
      final top = Uri.parse(h.playUrl);
      Future<List<Uri>> entries(Uri uri) async {
        final text = utf8.decode((await get(client, uri)).bytes);
        return text
            .split('\n')
            .where((x) => x.isNotEmpty && !x.startsWith('#'))
            .map(uri.resolve)
            .toList();
      }

      final listed = await entries((await entries(top)).first);
      expect(listed.length, 40);
      segments.clear();
      expect((await get(client, listed[24])).bytes, data.sublist(0, 1024));
      for (var i = 0; i < 60 && !segments.contains('/seg28.ts'); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(segments, containsAll(['/seg24.ts', '/seg25.ts', '/seg28.ts']));
      expect(segments, isNot(contains('/seg0.ts')));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final part = await get(client, listed[25], '17-220');
      expect(part.status, 206);
      expect(part.range, 'bytes 17-220/1024');
      expect(part.bytes, data.sublist(17, 221));
      expect(segments.where((s) => s == '/seg25.ts').length, 1);
      expect((await get(client, listed[25], '2048-')).status, 416);
      cache.cancelReadAhead(h.playlistId);
      await get(client, listed[4]);
      for (var i = 0; i < 60 && !segments.contains('/seg6.ts'); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(segments, contains('/seg6.ts'));
    },
  );
}
