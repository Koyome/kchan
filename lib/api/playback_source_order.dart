import 'dart:math';

final _random = Random();
final _otherRanks = <String, int>{};

int _menuRank(String name) {
  final source = name.toLowerCase();
  return switch (source) {
    '7sefun' => 0,
    'xfdmnext' || 'xfnmnext' => 1,
    'moonci' => 2,
    'mxdm' => 3,
    // Keep the shuffled order stable while probe results arrive.
    _ => _otherRanks.putIfAbsent(source, () => 4 + _random.nextInt(1 << 30)),
  };
}

List<T> orderPlaybackSources<T>(Iterable<T> sources, String Function(T) name) =>
    sources.toList()..sort((a, b) {
      final first = name(a);
      final second = name(b);
      final rank = _menuRank(first).compareTo(_menuRank(second));
      return rank == 0 ? first.compareTo(second) : rank;
    });
