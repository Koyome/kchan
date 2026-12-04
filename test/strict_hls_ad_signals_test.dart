import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/hls_ad_signals.dart';

void main() {
  final base = Uri.parse('https://example.test/episode/stream.m3u8');

  test(
    'the same filter catches an isolated midroll after its path changes',
    () {
      final lines = [
        '#EXTM3U',
        for (var i = 0; i < 24; i++) ...['#EXTINF:4,', 'episode/before-$i.ts'],
        '#EXT-X-DISCONTINUITY',
        '#EXTINF:5,',
        'opaque/new-0.ts',
        '#EXTINF:3,',
        'opaque/new-1.ts',
        '#EXT-X-DISCONTINUITY',
        for (var i = 0; i < 24; i++) ...['#EXTINF:4,', 'episode/after-$i.ts'],
        '#EXT-X-ENDLIST',
      ];
      final ad = inspectHlsAdSignals(lines, base);
      expect(ad.evidence.keys.map((i) => lines[i]), [
        'opaque/new-0.ts',
        'opaque/new-1.ts',
      ]);
      expect(
        ad.lines.map((i) => lines[i]),
        unorderedEquals([
          '#EXTINF:5,',
          'opaque/new-0.ts',
          '#EXTINF:3,',
          'opaque/new-1.ts',
        ]),
      );
    },
  );

  test('routine repeated segment boundaries stay playable', () {
    final lines = [
      '#EXTM3U',
      for (var i = 0; i < 40; i++) ...[
        '#EXT-X-DISCONTINUITY',
        for (var j = 0; j < 18; j++) ...['#EXTINF:2,', 'episode/s-$i-$j.ts'],
      ],
      '#EXT-X-ENDLIST',
    ];
    final analysis = inspectHlsAdSignals(lines, base);
    expect(analysis.segmentCount, 720);
    expect(analysis.evidence, isEmpty);
    expect(analysis.lines, isEmpty);
  });

  test(
    'URL signals still remove the ad fragments past one minute in total',
    () {
      final lines = [
        '#EXTM3U',
        '#EXTINF:6,',
        'start.ts',
        for (var i = 0; i < 18; i++) ...['#EXTINF:4,', 'ads/promo-$i.ts'],
        '#EXTINF:6,',
        'finish.ts',
        '#EXT-X-ENDLIST',
      ];
      final analysis = inspectHlsAdSignals(lines, base);
      expect(analysis.evidence, hasLength(18));
      expect(analysis.removesAllMedia, isFalse);
    },
  );
}
