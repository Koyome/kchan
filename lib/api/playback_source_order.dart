import 'dart:math';

final _random = Random();
final _otherRanks = <String, int>{};
final _resolvedMp4 = <String, bool>{};

bool isMp4MediaUrl(String url) =>
    Uri.tryParse(url)?.path.toLowerCase().endsWith('.mp4') ?? false;

void rememberPlaybackFormat(String source, {required bool mp4}) {
  _resolvedMp4[source.toLowerCase()] = mp4;
}

bool isMp4PlaybackSource(
  String source, [
  Iterable<String> episodeUrls = const [],
]) =>
    episodeUrls.any(isMp4MediaUrl) ||
    (_resolvedMp4[source.toLowerCase()] ?? false);

int _menuRank(String name, bool mp4) {
  final source = name.toLowerCase();
  return switch (source) {
    '7sefun' => 0,
    'moonci' || 'moonic' => 1,
    'xfdmnext' || 'xfnmnext' || 'xfmnext' => 2,
    'mxdm' => 4,
    _ when mp4 => 3,
    // Keep the shuffled order stable while probe results arrive.
    _ => _otherRanks.putIfAbsent(source, () => 5 + _random.nextInt(1 << 30)),
  };
}

List<T> orderPlaybackSources<T>(
  Iterable<T> sources,
  String Function(T) name, {
  bool Function(T)? ready,
  bool Function(T)? needsAccess,
  int Function(T)? episodeCount,
  bool Function(T)? mp4,
}) {
  final ranked =
      [
        for (final source in sources)
          (
            source: source,
            name: name(source),
            status: (ready?.call(source) ?? true)
                ? 0
                : ((needsAccess?.call(source) ?? false) ? 1 : 2),
            episodes: episodeCount?.call(source) ?? 0,
            rank: _menuRank(
              name(source),
              mp4?.call(source) ?? isMp4PlaybackSource(name(source)),
            ),
          ),
      ]..sort((a, b) {
        final status = a.status.compareTo(b.status);
        if (status != 0) return status;
        final episodes = b.episodes.compareTo(a.episodes);
        if (episodes != 0) return episodes;
        final rank = a.rank.compareTo(b.rank);
        return rank == 0 ? a.name.compareTo(b.name) : rank;
      });
  return ranked.map((entry) => entry.source).toList();
}
