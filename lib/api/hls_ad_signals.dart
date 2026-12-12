typedef HlsAdRange = ({int startMs, int endMs});

class HlsAdSignals {
  const HlsAdSignals(
    this.lines,
    this.evidence,
    this.segmentCount, {
    this.unmappedAdBreak = false,
  });

  final Set<int> lines;
  final Map<int, String> evidence;
  final int segmentCount;
  final bool unmappedAdBreak;

  bool get removesAllMedia =>
      segmentCount > 0 && evidence.length == segmentCount;
}

class HlsAdFilterException implements Exception {
  const HlsAdFilterException(this.message);
  final String message;

  @override
  String toString() => message;
}

typedef _Segment = ({
  int durationLine,
  int uriLine,
  double startMs,
  double endMs,
  bool discontinuity,
  bool cue,
  Uri? uri,
  int? mapLine,
  String? mapUri,
  int? programDateLine,
});

final _adPath = RegExp(
  r'(^|[/_.-])(ads?\d*|adv|advideo|advert\w*|sponsor\w*|ggad|gg|adjump|preroll|midroll|postroll)([/_.-]|$)',
  caseSensitive: false,
);

final _adHost = RegExp(
  r'(^|[.-])(adkwai|admaster|doubleclick|googlesyndication)([.-]|$)',
  caseSensitive: false,
);

final _cueDuration = RegExp(
  r'(?:^|,)\s*(?:DURATION|Duration)="?([\d.]+)"?(?:,|$)',
  caseSensitive: false,
);
final _cueElapsed = RegExp(
  r'(?:^|,)\s*(?:ElapsedTime|Elapsed)="?([\d.]+)"?(?:,|$)',
  caseSensitive: false,
);

final _attribute = RegExp(r'(?:^|,)\s*([A-Z0-9-]+)=("[^"]*"|[^,"]*)');
final _adClass = RegExp(
  r'(^|[._-])(ad|ads|advertisement|advertising|adbreak|preroll|midroll|postroll)([._-]|$)',
  caseSensitive: false,
);

Map<String, String> _attributes(String value) => {
  for (final entry in _attribute.allMatches(value))
    entry[1]!: entry[2]!.replaceAll(RegExp(r'^"|"$'), '').trim(),
};

bool hasLinkedHlsTracks(List<String> lines) => lines.any((raw) {
  final line = raw.trim();
  return line.startsWith('#EXT-X-I-FRAME-STREAM-INF:') ||
      (line.startsWith('#EXT-X-MEDIA:') && line.contains('URI='));
});

bool overlapsHlsAd(Iterable<HlsAdRange> ranges, double startMs, double endMs) {
  final start = startMs.round();
  final end = endMs.round();
  return end > start &&
      ranges.any((range) => start < range.endMs && end > range.startMs);
}

/// Work on the original media sequence. A suspected segment has the same
/// effect as an exact hit. Ordinary repeated encoder discontinuities alone
/// are not an ad signal.
HlsAdSignals inspectHlsAdSignals(
  List<String> lines,
  Uri base, {
  Iterable<HlsAdRange> ranges = const [],
  Set<int> knownLines = const {},
  Set<int> suspectedLines = const {},
  Set<int> transportLines = const {},
  List<HlsAdRange>? detectedRanges,
}) {
  final segments = <_Segment>[];
  final evidence = <int, String>{};
  final dropped = <int>{};
  var time = 0.0;
  var duration = 0.0;
  var durationLine = -1;
  var discontinuity = false;
  var cueActive = false;
  double? cueEnd;
  int? mapLine;
  String? mapUri;
  int? programOrigin;
  int? programDateLine;
  var conflictingClock = false;
  final dated = <String, ({Map<String, String> attrs, List<int> tags})>{};

  for (final (index, raw) in lines.indexed) {
    final line = raw.trim();
    if (line == '#EXT-X-DISCONTINUITY') {
      discontinuity = true;
    } else if (line.startsWith('#EXT-X-MAP:')) {
      final attributes = _attributes(line.substring('#EXT-X-MAP:'.length));
      final uri = attributes['URI'];
      final reference = uri == null ? null : Uri.tryParse(uri);
      final resolved = reference == null ? null : base.resolveUri(reference);
      mapUri =
          resolved == null || !const {'http', 'https'}.contains(resolved.scheme)
          ? null
          : '${resolved.origin}${resolved.path}|${attributes['BYTERANGE'] ?? ''}';
      mapLine = index;
    } else if (line.startsWith('#EXT-X-PROGRAM-DATE-TIME:')) {
      programDateLine = index;
      final date = DateTime.tryParse(
        line.substring('#EXT-X-PROGRAM-DATE-TIME:'.length),
      );
      if (date != null && date.isUtc) {
        final clock = date.millisecondsSinceEpoch - time.round();
        if (programOrigin != null && (clock - programOrigin).abs() > 250) {
          conflictingClock = true;
        }
        programOrigin ??= clock;
      }
    } else if (line.startsWith('#EXT-X-DATERANGE:')) {
      final attrs = _attributes(line.substring('#EXT-X-DATERANGE:'.length));
      final id = attrs['ID'];
      if (id != null && id.isNotEmpty) {
        final entry = dated.putIfAbsent(id, () => (attrs: {}, tags: []));
        entry.attrs.addAll(attrs);
        entry.tags.add(index);
      }
    } else if (line == '#EXT-X-CUE-OUT' || line.startsWith('#EXT-X-CUE-OUT:')) {
      cueActive = true;
      final value = line.contains(':')
          ? line.substring(line.indexOf(':') + 1)
          : '';
      final length = double.tryParse(
        _cueDuration.firstMatch(value)?.group(1) ?? value,
      );
      cueEnd = length != null && length.isFinite && length > 0
          ? time + length * 1000
          : null;
      dropped.add(index);
    } else if (line.startsWith('#EXT-X-CUE-OUT-CONT:')) {
      final value = line.substring('#EXT-X-CUE-OUT-CONT:'.length);
      final split = value.split('/');
      final length = double.tryParse(
        _cueDuration.firstMatch(value)?.group(1) ??
            (split.length == 2 ? split.last : ''),
      );
      final elapsed = double.tryParse(
        _cueElapsed.firstMatch(value)?.group(1) ??
            (split.length == 2 ? split.first : ''),
      );
      cueActive = true;
      if (length != null &&
          length.isFinite &&
          elapsed != null &&
          elapsed.isFinite &&
          length > elapsed) {
        cueEnd = time + (length - elapsed) * 1000;
      }
      dropped.add(index);
    } else if (line == '#EXT-X-CUE-IN' || line.startsWith('#EXT-X-CUE-IN:')) {
      cueActive = false;
      cueEnd = null;
      dropped.add(index);
    } else if (line.startsWith('#EXTINF:')) {
      final value = double.tryParse(line.substring(8).split(',').first);
      duration = value != null && value.isFinite && value > 0
          ? value * 1000
          : 0;
      durationLine = index;
    } else if (line.isNotEmpty && !line.startsWith('#') && durationLine >= 0) {
      if (duration > 0) {
        final end = time + duration;
        final rawUri = Uri.tryParse(line);
        segments.add((
          durationLine: durationLine,
          uriLine: index,
          startMs: time,
          endMs: end,
          discontinuity: discontinuity,
          cue: cueActive && (cueEnd == null || time.round() < cueEnd.round()),
          uri: rawUri == null ? null : base.resolveUri(rawUri),
          mapLine: mapLine,
          mapUri: mapUri,
          programDateLine: programDateLine,
        ));
        time = end;
      }
      durationLine = -1;
      discontinuity = false;
      programDateLine = null;
    }
  }

  void mark(_Segment segment, String reason) {
    evidence.putIfAbsent(segment.uriLine, () => reason);
    dropped.addAll([
      segment.durationLine,
      segment.uriLine,
      if (segment.programDateLine case final date?) date,
    ]);
  }

  var unmappedAdBreak = false;
  final scheduled = <HlsAdRange>[];
  for (final entry in dated.values) {
    final attrs = entry.attrs;
    final category = attrs['CLASS'] ?? '';
    final interstitial = category == 'com.apple.hls.interstitial';
    final advertised = _adClass.hasMatch(category);
    if (interstitial ||
        (advertised &&
            (attrs.containsKey('X-ASSET-URI') ||
                attrs.containsKey('X-ASSET-LIST')))) {
      dropped.addAll(entry.tags);
      continue;
    }
    if (!advertised || segments.isEmpty) continue;

    final start = DateTime.tryParse(attrs['START-DATE'] ?? '');
    final end = DateTime.tryParse(attrs['END-DATE'] ?? '');
    final length = double.tryParse(
      attrs['DURATION'] ?? attrs['PLANNED-DURATION'] ?? '',
    );
    if (start == null ||
        !start.isUtc ||
        conflictingClock ||
        programOrigin == null ||
        (end != null && !end.isUtc) ||
        (end == null &&
            (length == null ||
                !length.isFinite ||
                length <= 0 ||
                length > 86400))) {
      unmappedAdBreak = true;
      continue;
    }
    final first = start.millisecondsSinceEpoch - programOrigin;
    final last = end == null
        ? first + (length! * 1000).round()
        : end.millisecondsSinceEpoch - programOrigin;
    if (last <= first) {
      unmappedAdBreak = true;
      continue;
    }
    dropped.addAll(entry.tags);
    scheduled.add((startMs: first, endMs: last));
  }
  for (final segment in segments) {
    final uri = segment.uri;
    if (knownLines.contains(segment.uriLine)) {
      mark(segment, '已识别的广告素材');
    } else if (transportLines.contains(segment.uriLine)) {
      mark(segment, '中插传输时间戳与正片不连续');
    } else if (suspectedLines.contains(segment.uriLine)) {
      mark(segment, '疑似广告素材');
    } else if (overlapsHlsAd(scheduled, segment.startMs, segment.endMs)) {
      mark(segment, '播放清单标记的广告时段');
    } else if (segment.cue ||
        overlapsHlsAd(ranges, segment.startMs, segment.endMs)) {
      mark(segment, '广告时段');
    } else if (uri != null &&
        (_adHost.hasMatch(uri.host) || _adPath.hasMatch(uri.path))) {
      mark(segment, '广告地址特征');
    }
  }

  double groupDuration(int from, int to) =>
      segments[to - 1].endMs - segments[from].startMs;

  void markGroup(int from, int to, String reason) {
    for (var index = from; index < to; index++) {
      mark(segments[index], reason);
    }
  }

  final boundaries = [
    0,
    for (var i = 1; i < segments.length; i++)
      if (segments[i].discontinuity) i,
    segments.length,
  ];
  for (var i = 1; i + 2 < boundaries.length; i++) {
    final start = boundaries[i];
    final end = boundaries[i + 1];
    final span = groupDuration(start, end);
    final before = groupDuration(boundaries[i - 1], start);
    final after = groupDuration(end, boundaries[i + 2]);
    if (span <= 60000 &&
        end - start <= 20 &&
        before >= 60000 &&
        after >= 60000) {
      markGroup(start, end, '正片之间的孤立短中插');
    }
  }

  String? directory(_Segment segment) {
    final uri = segment.uri;
    if (uri == null || uri.host.isEmpty) return null;
    final path = uri.path;
    final end = path.lastIndexOf('/');
    return uri.host + (end < 0 ? '' : path.substring(0, end));
  }

  // A short run from a different directory or CDN between two runs from the
  // same directory is also suspicious, even if the source omitted cues.
  var start = 0;
  var previousStart = 0;
  while (start < segments.length) {
    final current = directory(segments[start]);
    var end = start + 1;
    while (end < segments.length && directory(segments[end]) == current) {
      end++;
    }
    if (start > 0 && end < segments.length && current != null) {
      final before = directory(segments[start - 1]);
      if (before != null &&
          before == directory(segments[end]) &&
          end - start <= 20 &&
          groupDuration(start, end) <= 60000 &&
          groupDuration(previousStart, start) >= 12000) {
        var nextEnd = end + 1;
        while (nextEnd < segments.length &&
            directory(segments[nextEnd]) == before) {
          nextEnd++;
        }
        if (groupDuration(end, nextEnd) >= 12000) {
          markGroup(start, end, '中插分片来源异常');
        }
      }
    }
    previousStart = start;
    start = end;
  }

  // A fragmented MP4 insertion can use the same URLs as the episode. Its
  // initialization segment often changes only for the inserted run.
  for (var start = 1; start < segments.length; start++) {
    final current = segments[start].mapUri;
    final before = segments[start - 1].mapUri;
    if (before == null || current == null || before == current) continue;
    var end = start + 1;
    while (end < segments.length && segments[end].mapUri == current) {
      end++;
    }
    if (end < segments.length &&
        segments[end].mapUri == before &&
        groupDuration(start, end) <= 90000 &&
        segments[start].startMs >= 12000 &&
        time - segments[end].startMs >= 12000) {
      markGroup(start, end, '中插使用独立的初始化分片');
    }
    start = end - 1;
  }
  final retainedMaps = <int>{};
  for (final segment in segments) {
    final map = segment.mapLine;
    if (map != null && !evidence.containsKey(segment.uriLine)) {
      retainedMaps.add(map);
    }
  }
  for (final segment in segments) {
    final map = segment.mapLine;
    if (map != null && !retainedMaps.contains(map)) dropped.add(map);
  }
  // The optional legacy timeline uses the same evidence as the proxy, with
  // no extra playlist requests or work on the normal playback path.
  if (detectedRanges != null) {
    for (final segment in segments) {
      if (!evidence.containsKey(segment.uriLine)) continue;
      var start = segment.startMs.round();
      if (detectedRanges.isNotEmpty && detectedRanges.last.endMs == start) {
        start = detectedRanges.removeLast().startMs;
      }
      detectedRanges.add((startMs: start, endMs: segment.endMs.round()));
    }
  }
  return HlsAdSignals(
    dropped,
    evidence,
    segments.length,
    unmappedAdBreak: unmappedAdBreak,
  );
}
