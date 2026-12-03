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
    expect(order.take(4), ['7sefun', 'xfdmnext', 'moonci', 'MXdm']);
    expect(order.skip(4), unorderedEquals(['AGE', 'DM84', 'sorani']));
    expect(orderPlaybackSources(sources.reversed, (name) => name), order);
    expect(
      orderPlaybackSources(['mxdm', 'xfnmnext', 'moonci'], (name) => name),
      ['xfnmnext', 'moonci', 'mxdm'],
    );
  });
}
