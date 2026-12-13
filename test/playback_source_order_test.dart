import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/playback_source_order.dart';
import 'package:kchan/api/source_health.dart';

void main() {
  test('both menus pin 7sefun and MXdm without prioritizing moonci or xfdmnext', () {
    const sources = [
      'AGE',
      'MXdm',
      '7sefun',
      'moonci',
      'DM84',
      'xfdmnext',
      'sorani',
    ];
    final order = orderPlaybackSources(sources, (name) => name);
    expect(order.take(2), ['7sefun', 'MXdm']);
    expect(
      order.skip(2),
      unorderedEquals(['AGE', 'DM84', 'moonci', 'xfdmnext', 'sorani']),
    );
    expect(orderPlaybackSources(sources.reversed, (name) => name), order);
    expect(
      orderPlaybackSources(['mxdm', 'xfnmnext', 'moonci'], (name) => name).first,
      'mxdm',
    );
    expect(SourceHealth.probePriority('xfdmnext'), 2);
    expect(SourceHealth.priorityRank('moonci'), 80);
  });

  test('successful sources take the front slots and MP4 is ahead of MXdm', () {
    const sources = [
      (name: '7sefun', ready: false, mp4: false),
      (name: 'mxdm', ready: true, mp4: false),
      (name: 'moonci', ready: true, mp4: true),
      (name: 'xfdmnext', ready: true, mp4: true),
      (name: 'someMp4', ready: true, mp4: true),
      (name: 'anotherHls', ready: true, mp4: false),
      (name: 'down', ready: false, mp4: true),
    ];
    final order = orderPlaybackSources(
      sources,
      (source) => source.name,
      ready: (source) => source.ready,
      mp4: (source) => source.mp4,
    );
    expect(
      order.take(3).map((source) => source.name),
      ['moonci', 'someMp4', 'xfdmnext'],
    );
    expect(order.skip(3).map((source) => source.name), [
      'mxdm',
      'anotherHls',
      '7sefun',
      'down',
    ]);
  });

  test('sorts by playable episode count within each probe result', () {
    const sources = [
      (name: '7sefun', ready: true, episodes: 12),
      (name: 'moonci', ready: true, episodes: 13),
      (name: 'xfdmnext', ready: true, episodes: 12),
      (name: 'DM84', ready: false, episodes: 24),
    ];
    final ordered = orderPlaybackSources(
      sources,
      (item) => item.name,
      ready: (item) => item.ready,
      episodeCount: (item) => item.episodes,
    );
    expect(ordered.map((item) => item.name), [
      'moonci',
      '7sefun',
      'xfdmnext',
      'DM84',
    ]);
  });

  test('uses direct media paths and the format of resolved streams', () {
    expect(isMp4MediaUrl('https://media.example/video.MP4?name=hls'), isTrue);
    expect(
      isMp4MediaUrl('https://media.example/signed?name=video.mp4'),
      isFalse,
    );
    expect(isMp4PlaybackSource('sample'), isFalse);
    rememberPlaybackFormat('sample', mp4: true);
    expect(isMp4PlaybackSource('SAMPLE'), isTrue);
  });
}
