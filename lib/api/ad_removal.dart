import 'ad_detect.dart' show hlsInterstitialLines;

typedef AdRemovalBlock = ({int startMs, int endMs, int segments});

/// A summary of what was omitted from the HLS playlist presented to the
/// player. Signed paths, query parameters, response headers, and cookies
/// never enter this record.
class AdRemoval {
  const AdRemoval(
    this.host,
    this.blocks,
    this.interstitials, {
    this.rejectedMedia = 0,
  });

  final String host;
  final List<AdRemovalBlock> blocks;
  final int interstitials;
  final int rejectedMedia;

  static AdRemoval? fromPlaylist(
    List<String> lines,
    Uri base,
    Set<int> removed,
  ) {
    if (removed.isEmpty) return null;
    final blocks = <AdRemovalBlock>[];
    var timeMs = 0.0;
    var pendingMs = 0.0;
    for (final (index, raw) in lines.indexed) {
      final line = raw.trim();
      if (line.startsWith('#EXTINF:')) {
        final seconds = double.tryParse(line.substring(8).split(',').first);
        pendingMs = seconds != null && seconds.isFinite && seconds > 0
            ? seconds * 1000
            : 0;
      } else if (line.isNotEmpty && !line.startsWith('#')) {
        final start = timeMs.round();
        timeMs += pendingMs;
        final end = timeMs.round();
        if (pendingMs > 0 && removed.contains(index)) {
          final previous = blocks.lastOrNull;
          if (previous != null && previous.endMs == start) {
            blocks[blocks.length - 1] = (
              startMs: previous.startMs,
              endMs: end,
              segments: previous.segments + 1,
            );
          } else {
            blocks.add((startMs: start, endMs: end, segments: 1));
          }
        }
        pendingMs = 0;
      }
    }

    final interstitials = hlsInterstitialLines(lines)
        .where(
          (index) =>
              removed.contains(index) &&
              lines[index].contains('CLASS="com.apple.hls.interstitial"'),
        )
        .length;
    if (blocks.isEmpty && interstitials == 0) return null;
    return AdRemoval(base.host, List.unmodifiable(blocks), interstitials);
  }

  Map<String, dynamic> toJson() => {
    'host': host,
    'blocks': [
      for (final block in blocks) [block.startMs, block.endMs, block.segments],
    ],
    'interstitials': interstitials,
    if (rejectedMedia > 0) 'rejected': rejectedMedia,
  };

  factory AdRemoval.fromJson(Map<String, dynamic> json) => AdRemoval(
    json['host'] as String,
    [
      for (final block in (json['blocks'] as List).cast<List<dynamic>>())
        (
          startMs: block[0] as int,
          endMs: block[1] as int,
          segments: block[2] as int,
        ),
    ],
    json['interstitials'] as int,
    rejectedMedia: (json['rejected'] as int?) ?? 0,
  );
}
