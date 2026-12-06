import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/hls_ad_signals.dart';

void main() {
  final base = Uri.parse('https://media.test/program/');
  test('reads a scheduled inline break before the closing marker arrives', () {
    const lines = [
      '#EXTM3U',
      '#EXT-X-PROGRAM-DATE-TIME:2026-12-06T00:00:00Z',
      '#EXT-X-DATERANGE:ID="break,1",CLASS="provider.midroll",'
          'START-DATE="2026-12-06T00:00:12Z",PLANNED-DURATION=12',
      '#EXTINF:6,',
      '000.ts',
      '#EXTINF:6,',
      '001.ts',
      '#EXTINF:6,',
      '002.ts',
      '#EXTINF:6,',
      '003.ts',
      '#EXTINF:6,',
      '004.ts',
      '#EXT-X-ENDLIST',
    ];
    final planned = inspectHlsAdSignals(lines, base);
    expect(planned.evidence.keys.map((i) => lines[i]), ['002.ts', '003.ts']);
    expect(planned.lines, contains(2));
    expect(planned.unmappedAdBreak, isFalse);
    final noClock = inspectHlsAdSignals(
      lines.where((l) => !l.contains('PROGRAM-DATE')).toList(),
      base,
    );
    expect(noClock.unmappedAdBreak, isTrue);
  });

  test(
    'removes an fMP4 insert with a different initialization, including its map',
    () {
      const lines = [
        '#EXTM3U',
        '#EXT-X-MAP:URI="main-init.mp4?token=old"',
        '#EXTINF:6,',
        'one.m4s',
        '#EXTINF:6,',
        'two.m4s',
        '#EXT-X-MAP:URI="other-init.mp4"',
        '#EXTINF:6,',
        'three.m4s',
        '#EXT-X-MAP:URI="main-init.mp4?token=new"',
        '#EXTINF:6,',
        'four.m4s',
        '#EXTINF:6,',
        'five.m4s',
        '#EXT-X-ENDLIST',
      ];
      final plan = inspectHlsAdSignals(lines, base);
      expect(plan.evidence.keys.map((i) => lines[i]), ['three.m4s']);
      expect(plan.lines, {6, 7, 8});
    },
  );
}
