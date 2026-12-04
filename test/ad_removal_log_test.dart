import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/ad_removal.dart';
import 'package:kchan/store/local_store.dart';

void main() {
  test('logs only removed segments and separate ad assets', () {
    final removal = AdRemoval.fromPlaylist(
      [
        '#EXTM3U',
        '#EXTINF:5.5,',
        'start.ts?signature=private-value',
        '#EXTINF:3.25,',
        'advert-1.ts?signature=private-value',
        '#EXTINF:4.0,',
        'advert-2.ts',
        '#EXTINF:10.0,',
        'regular.ts',
        '#EXT-X-DATERANGE:ID="ad",CLASS="com.apple.hls.interstitial",X-ASSET-URI="https://ad.example/secret"',
        '#EXT-X-ENDLIST',
      ],
      Uri.parse('https://media.example/secret/index.m3u8?key=private-value'),
      {3, 4, 5, 6, 9},
    )!;
    expect(removal.blocks, [(startMs: 5500, endMs: 12750, segments: 2)]);
    expect(removal.interstitials, 1);
    final encoded = jsonEncode(removal.toJson());
    expect(encoded, contains('media.example'));
    expect(encoded, isNot(contains('private-value')));
    expect(encoded, isNot(contains('secret')));
  });

  test(
    'playback and download log items survive reopening without duplicates',
    () async {
      final dir = await Directory.systemTemp.createTemp('kchan-ad-log-');
      addTearDown(() => dir.delete(recursive: true));
      final store = AdRemovalStore();
      addTearDown(store.dispose);
      await store.init(dir);
      const ads = AdRemoval('media.example', [
        (startMs: 5000, endMs: 8000, segments: 1),
      ], 0);
      store.record('番剧 · 第 1 集 · MXdm', ads);
      store.record('番剧 · 第 1 集 · MXdm', ads);
      store.record('番剧 · 第 1 集 · MXdm', ads, offline: true);
      await store.flush();
      final copy = AdRemovalStore();
      addTearDown(copy.dispose);
      await copy.init(dir);
      expect(copy.events.map((event) => event.offline), [true, false]);
      expect(copy.events.first.removal.blocks, ads.blocks);
      expect(copy.events.first.label, '番剧 · 第 1 集 · MXdm');
    },
  );
}
