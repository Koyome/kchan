import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/playback_source_order.dart';

void main() {
  test('both menus pin the preferred sources and keep other ranks stable', () {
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
    expect(order.take(4), ['7sefun', 'moonci', 'xfdmnext', 'MXdm']);
    expect(order.skip(4), unorderedEquals(['AGE', 'DM84', 'sorani']));
    expect(orderPlaybackSources(sources.reversed, (name) => name), order);
    expect(
      orderPlaybackSources(['mxdm', 'xfnmnext', 'moonci'], (name) => name),
      ['moonci', 'xfnmnext', 'mxdm'],
    );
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
    expect(order.map((source) => source.name), [
      'moonci',
      'xfdmnext',
      'someMp4',
      'mxdm',
      'anotherHls',
      '7sefun',
      'down',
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
