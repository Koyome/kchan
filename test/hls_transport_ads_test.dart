import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/hls_ad_signals.dart';
import 'package:kchan/api/hls_transport_ads.dart';

Uint8List _ts(int milliseconds) {
  final pts = milliseconds * 90;
  final bytes = Uint8List(188 * 2);
  bytes[0] = bytes[188] = 0x47;
  bytes[1] = 0x40;
  bytes[3] = 0x10;
  bytes.setRange(4, 13, [0, 0, 1, 0xe0, 0, 0, 0x80, 0x80, 5]);
  bytes.setRange(13, 18, [
    0x21 | ((pts >> 29) & 0x0e),
    (pts >> 22) & 0xff,
    1 | ((pts >> 14) & 0xfe),
    (pts >> 7) & 0xff,
    1 | ((pts << 1) & 0xfe),
  ]);
  return bytes;
}

List<String> _playlist() {
  final result = <String>['#EXTM3U', '#EXT-X-TARGETDURATION:8'];
  for (var i = 0; i < 18; i++) {
    if (i != 0) result.add('#EXT-X-DISCONTINUITY');
    final count = i == 9
        ? 3
        : i == 10
        ? 2
        : 5;
    for (var j = 0; j < count; j++) {
      result.addAll(['#EXTINF:4,', '/same/${i}_$j.ts?token=a%252Fb']);
    }
  }
  return [...result, '#EXT-X-ENDLIST'];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('reads the 33-bit video PES PTS and rejects non-transport input', () {
    expect(firstHlsVideoClock(_ts(50000000)), 4500000000);
    expect(firstHlsVideoClock([0, 0, 1, 0xe0]), isNull);
  });

  test(
    'cuts adjacent same-directory groups only when the original clock resumes',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final base = Uri.http('127.0.0.1:${server.port}', '/');
      var ad = true;
      final requested = <int>{};
      server.listen((request) {
        final index = int.parse(request.uri.pathSegments.last.split('_').first);
        requested.add(index);
        expect(request.headers.value(HttpHeaders.rangeHeader), 'bytes=0-8191');
        expect(request.headers.value('Referer'), 'https://site.test/');
        expect(request.uri.query, 'token=a%252Fb');
        final timestamp = index < 9
            ? (index * 20 + 1) * 1000
            : ad
            ? (index == 9
                      ? 1
                      : index == 10
                      ? 13
                      : 181 + (index - 11) * 20) *
                  1000
            : (index == 9
                      ? 181
                      : index == 10
                      ? 193
                      : 201 + (index - 11) * 20) *
                  1000;
        request.response.statusCode = HttpStatus.partialContent;
        request.response.add(_ts(timestamp));
        request.response.close();
      });

      final lines = _playlist();
      final detected = await findHlsTransportAds(lines, base, {
        'Referer': 'https://site.test/',
      });
      expect(detected.map((i) => lines[i]).map((l) => l.split('?').first), [
        '/same/9_0.ts',
        '/same/9_1.ts',
        '/same/9_2.ts',
        '/same/10_0.ts',
        '/same/10_1.ts',
      ]);
      expect(requested, {8, 9, 10, 11});
      final signals = inspectHlsAdSignals(
        lines,
        base,
        transportLines: detected,
      );
      expect(signals.evidence.length, 5);
      expect(signals.removesAllMedia, isFalse);

      ad = false;
      expect(
        await findHlsTransportAds(lines, base, {
          'Referer': 'https://site.test/',
        }),
        isEmpty,
      );
    },
  );

  test(
    'finds an insertion in an otherwise uniform playlist without ad tags',
    () async {
      final base = Uri.parse('https://retimed.test/season/');
      String path(int index) =>
          '/season/${(10000000 + index).toRadixString(16).padLeft(24, '0')}.ts';
      final indices = <String, int>{for (var i = 0; i < 80; i++) path(i): i};
      final requests = <Uri>[];
      Future<int?> clock(Uri uri) async {
        requests.add(uri);
        final i = indices[uri.path]!;
        final time = i < 36
            ? i * 4 + 1
            : i < 41
            ? (i - 36) * 4 + 1
            : (i - 5) * 4 + 1;
        return time * 90000;
      }

      final lines = [
        '#EXTM3U',
        for (var i = 0; i < 80; i++) ...[
          '#EXTINF:4,',
          '${path(i)}?token=initial',
        ],
        '#EXT-X-ENDLIST',
      ];
      final detected = await findHlsTransportAds(
        lines,
        base,
        const {},
        probe: clock,
      );
      expect(detected.map((i) => lines[i].split('?').first), [
        for (var i = 36; i < 41; i++) path(i),
      ]);
      expect(requests.length, lessThanOrEqualTo(18));

      requests.clear();
      final replay = [
        '#EXTM3U',
        for (final i in [0, 1, 36, 37, 38, 39, 40, 2, 3]) ...[
          '#EXTINF:4,',
          '${path(i)}?token=rotated',
        ],
        '#EXT-X-ENDLIST',
      ];
      final recurring = await findHlsTransportAds(
        replay,
        base,
        const {},
        probe: clock,
      );
      expect(
        recurring.map((i) => replay[i].split('?').first),
        detected.map((i) => lines[i].split('?').first),
      );
      expect(requests, isEmpty);
    },
  );

  test('preserves a uniform unmarked stream with a continuous clock', () async {
    final base = Uri.parse('https://clean.test/');
    final lines = [
      '#EXTM3U',
      for (var i = 0; i < 60; i++) ...['#EXTINF:4,', '$i.ts'],
      '#EXT-X-ENDLIST',
    ];
    final detected = await findHlsTransportAds(
      lines,
      base,
      const {},
      probe: (uri) async =>
          int.parse(uri.pathSegments.last.split('.').first) * 360000,
    );
    expect(detected, isEmpty);
  });
}
