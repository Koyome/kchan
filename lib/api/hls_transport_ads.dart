import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'hls_ad_signals.dart';

const _packetBytes = 188;
const _probeBytes = 8192;
const _ptsPeriod = 1 << 33;
const _ticksPerSecond = 90000;
const _probeBudget = Duration(seconds: 3);
const _clockTolerance = 1.25;
const _maximumBreak = 90.0;
const _maxProbes = 22;

typedef _Piece = ({int line, double time, Uri uri});
typedef _KnownBreak = ({List<String> paths, DateTime expires});

final _knownBreaks = <String, _KnownBreak>{};
final _stableSegmentPath = RegExp(
  r'/[0-9a-f]{16,}\.(?:ts|m2ts)$',
  caseSensitive: false,
);

String _pieceKey(_Piece piece) => piece.uri.origin + piece.uri.path;

/// Look for insertions on a different video clock before the player or
/// downloader receives the manifest. A matching break can recur under
/// refreshed signatures or at a different time in the same catalog.
Future<Set<int>> findHlsTransportAds(
  List<String> lines,
  Uri base,
  Map<String, String> headers, {
  Future<int?> Function(Uri)? probe,
}) async {
  if (lines.any((raw) {
    final line = raw.trim();
    return line.startsWith('#EXT-X-MAP:') ||
        line.startsWith('#EXT-X-BYTERANGE:') ||
        (line.startsWith('#EXT-X-KEY:') && line != '#EXT-X-KEY:METHOD=NONE');
  })) {
    return const {};
  }

  final pieces = <_Piece>[];
  final groups = <int>[];
  var time = 0.0;
  double? duration;
  var boundary = true;
  for (final (index, raw) in lines.indexed) {
    final line = raw.trim();
    if (line == '#EXT-X-DISCONTINUITY') {
      boundary = true;
    } else if (line.startsWith('#EXTINF:')) {
      duration = double.tryParse(line.substring(8).split(',').first);
    } else if (line.isNotEmpty && !line.startsWith('#') && duration != null) {
      if (!duration.isFinite || duration <= 0) return const {};
      final reference = Uri.tryParse(line);
      if (reference == null) return const {};
      final uri = base.resolveUri(reference);
      if (!const {'http', 'https'}.contains(uri.scheme) ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty) {
        return const {};
      }
      if (boundary) {
        groups.add(pieces.length);
        boundary = false;
      }
      pieces.add((line: index, time: time, uri: uri));
      time += duration;
      duration = null;
    }
  }
  if (pieces.length < 3) return const {};

  final removed = <int>{};
  final now = DateTime.now();
  _knownBreaks.removeWhere((_, entry) => !entry.expires.isAfter(now));
  for (var i = 0; i < pieces.length; i++) {
    final piece = pieces[i];
    if (!_stableSegmentPath.hasMatch(piece.uri.path)) continue;
    final remembered = _knownBreaks[_pieceKey(piece)];
    if (remembered == null || i + remembered.paths.length > pieces.length)
      continue;
    var match = true;
    for (var j = 1; j < remembered.paths.length; j++) {
      if (remembered.paths[j] != _pieceKey(pieces[i + j])) {
        match = false;
        break;
      }
    }
    if (!match) continue;
    for (var j = 0; j < remembered.paths.length; j++) {
      removed.add(pieces[i + j].line);
    }
    i += remembered.paths.length - 1;
  }
  void remember(int start, int end) {
    final ad = pieces.getRange(start, end);
    removed.addAll(ad.map((piece) => piece.line));
    if (ad.length >= 2 &&
        ad.every((piece) => _stableSegmentPath.hasMatch(piece.uri.path))) {
      final paths = ad.map(_pieceKey).toList();
      if (_knownBreaks.length >= 64)
        _knownBreaks.remove(_knownBreaks.keys.first);
      _knownBreaks[paths.first] = (
        paths: paths,
        expires: now.add(const Duration(hours: 12)),
      );
    }
  }

  final known = inspectHlsAdSignals(lines, base).evidence;
  final marked = {...removed, ...known.keys};
  final windows = _discontinuityWindows(pieces, groups, marked);
  final allowSparseTimeline =
      lines.any((line) => line.trim() == '#EXT-X-ENDLIST') &&
      pieces.length >= 32 &&
      time >= 120 &&
      (groups.length < 3 || groups.length > 12);
  if (windows.isEmpty && (!allowSparseTimeline || marked.isNotEmpty))
    return removed;

  final client = probe == null
      ? (HttpClient()..connectionTimeout = _probeBudget)
      : null;
  final readings = <Uri, Future<int?>>{};
  var timedOut = false;
  Future<int?> clock(int index) {
    if (timedOut) return Future.value();
    final uri = pieces[index].uri;
    final known = readings[uri];
    if (known != null) return known;
    if (readings.length >= _maxProbes) return Future.value();
    return readings[uri] = () async {
      try {
        return await (probe?.call(uri) ?? _readClock(client!, uri, headers));
      } on Exception {
        return null;
      }
    }();
  }

  Future<void> inspect() async {
    final queue = windows.iterator;
    Future<void> worker() async {
      while (!timedOut && queue.moveNext()) {
        final (before, start, end) = queue.current;
        if (await _joinsProgram(pieces, clock, before, start, end) &&
            !timedOut) {
          remember(start, end);
        }
      }
    }

    await Future.wait(List.generate(3, (_) => worker()));

    // The group check cannot see a clean-looking timeline with no ad markers.
    // Space the first reads through the program, then locate a cut only when
    // two distant video clocks differ from the manifest by a plausible break.
    if (!timedOut &&
        allowSparseTimeline &&
        (groups.length < 3 || removed.isEmpty)) {
      await _seekUnmarkedBreaks(pieces, clock, (start, end) {
        if (!timedOut &&
            !pieces
                .getRange(start, end)
                .any((piece) => marked.contains(piece.line))) {
          remember(start, end);
        }
      });
    }
  }

  try {
    await inspect().timeout(_probeBudget);
  } on TimeoutException {
    timedOut = true;
  } finally {
    client?.close(force: true);
  }
  return removed;
}

List<(int, int, int)> _discontinuityWindows(
  List<_Piece> pieces,
  List<int> starts,
  Set<int> marked,
) {
  if (starts.length < 3) return const [];
  final boundaries = [...starts, pieces.length];
  int size(int group) => boundaries[group + 1] - boundaries[group];
  final sizes = <int, int>{};
  for (var i = 0; i < starts.length; i++) {
    sizes.update(size(i), (count) => count + 1, ifAbsent: () => 1);
  }
  final common = sizes.entries.reduce((a, b) => a.value >= b.value ? a : b);
  final regularCuts =
      starts.length > 12 &&
      common.key >= 3 &&
      common.value * 2 >= starts.length;
  bool unusual(int i) => size(i) % common.key != 0;
  final known = [
    for (var i = 0; i < starts.length; i++)
      pieces
          .getRange(starts[i], boundaries[i + 1])
          .every((piece) => marked.contains(piece.line)),
  ];

  final windows = <(int, int, int)>[];
  for (var start = 1; start + 1 < starts.length; start++) {
    if (known[start] || (regularCuts && !unusual(start))) continue;
    for (var end = start + 1; end < starts.length; end++) {
      final span = pieces[starts[end]].time - pieces[starts[start]].time;
      if (span > _maximumBreak ||
          known[end] ||
          (regularCuts && end > start + 1 && !unusual(end - 1)))
        break;
      if (span >= 2)
        windows.add((starts[start - 1], starts[start], starts[end]));
    }
  }
  if (starts.length > 12) {
    windows.sort((a, b) {
      final aSpan = pieces[a.$3].time - pieces[a.$2].time;
      final bSpan = pieces[b.$3].time - pieces[b.$2].time;
      return aSpan.compareTo(bSpan);
    });
  }

  final selected = <(int, int, int)>[];
  final indices = <int>{};
  for (final window in windows) {
    final required = {window.$1, window.$2, window.$3};
    if (indices.length + required.difference(indices).length > 12) continue;
    indices.addAll(required);
    selected.add(window);
  }
  return selected;
}

Future<void> _seekUnmarkedBreaks(
  List<_Piece> pieces,
  Future<int?> Function(int) clock,
  void Function(int start, int end) found,
) async {
  final last = pieces.length - 1;
  final anchors = [for (var i = 0; i <= 5; i++) last * i ~/ 5];
  final stamps = await Future.wait(anchors.map(clock));
  var previousEnd = -1;
  for (var a = 0; a + 1 < anchors.length; a++) {
    final previous = stamps[a];
    final before = anchors[a];
    if (previous == null || before < previousEnd) continue;
    for (var b = a + 1; b < anchors.length && b <= a + 2; b++) {
      final later = stamps[b];
      final after = anchors[b];
      if (later == null) continue;
      final span = pieces[after].time - pieces[before].time;
      final seconds = span - _elapsed(previous, later);
      if (seconds < 2 || seconds > _maximumBreak) continue;

      var low = before + 1;
      var high = after;
      while (low < high) {
        final mid = (low + high) ~/ 2;
        final current = await clock(mid);
        if (current == null) break;
        final expected = pieces[mid].time - pieces[before].time;
        if ((_elapsed(previous, current) - expected).abs() > _clockTolerance) {
          high = mid;
        } else {
          low = mid + 1;
        }
      }
      if (low != high) continue;
      final start = low;
      final endTime = pieces[start].time + seconds;
      final end = pieces.indexWhere(
        (piece) => piece.time >= endTime - _clockTolerance,
        start + 1,
      );
      if (end < 0 ||
          end > after ||
          (pieces[end].time - endTime).abs() > _clockTolerance)
        continue;

      // The first inserted fragment must be on a separate clock from both
      // the preceding video and the resumed video.
      final content = await clock(end);
      final inserted = await clock(start);
      if (content == null ||
          inserted == null ||
          _elapsed(inserted, content).abs() <= seconds + _clockTolerance ||
          !await _joinsProgram(pieces, clock, start - 1, start, end))
        continue;
      found(start, end);
      previousEnd = end;
      break;
    }
  }
}

Future<bool> _joinsProgram(
  List<_Piece> pieces,
  Future<int?> Function(int) clock,
  int before,
  int start,
  int end,
) async {
  final [previous, inserted, after] = await Future.wait([
    clock(before),
    clock(start),
    clock(end),
  ]);
  if (previous == null || inserted == null || after == null) return false;
  final expected = pieces[start].time - pieces[before].time;
  final insertionJump = (_elapsed(previous, inserted) - expected).abs();
  final resumeError = (_elapsed(previous, after) - expected).abs();
  return insertionJump >= 3 && resumeError <= _clockTolerance;
}

double _elapsed(int before, int after) =>
    ((after - before + _ptsPeriod ~/ 2) % _ptsPeriod - _ptsPeriod ~/ 2) /
    _ticksPerSecond;

Future<int?> _readClock(
  HttpClient client,
  Uri uri,
  Map<String, String> headers,
) async {
  final request = await client.getUrl(uri);
  headers.forEach(request.headers.set);
  request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${_probeBytes - 1}');
  request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
  final response = await request.close();
  if (response.statusCode != HttpStatus.partialContent &&
      response.statusCode != HttpStatus.ok) {
    final subscription = response.listen(null);
    await subscription.cancel();
    return null;
  }
  final data = BytesBuilder(copy: false);
  await for (final chunk in response) {
    data.add(
      chunk.length <= _probeBytes - data.length
          ? chunk
          : chunk.sublist(0, _probeBytes - data.length),
    );
    if (data.length >= _probeBytes) break;
  }
  return firstHlsVideoClock(data.takeBytes());
}

int? firstHlsVideoClock(List<int> bytes) {
  var sync = 0;
  while (sync + _packetBytes < bytes.length) {
    if (bytes[sync] == 0x47 && bytes[sync + _packetBytes] == 0x47) break;
    sync++;
  }
  for (var i = sync; i + _packetBytes <= bytes.length; i += _packetBytes) {
    if (bytes[i] != 0x47 || (bytes[i + 1] & 0xc0) != 0x40) continue;
    final control = (bytes[i + 3] >> 4) & 3;
    if ((control & 1) == 0) continue;
    var p = i + 4;
    if ((control & 2) != 0) p += 1 + bytes[p];
    if (p + 14 > i + _packetBytes ||
        bytes[p] != 0 ||
        bytes[p + 1] != 0 ||
        bytes[p + 2] != 1 ||
        (bytes[p + 3] & 0xf0) != 0xe0 ||
        (bytes[p + 7] & 0x80) == 0 ||
        bytes[p + 8] < 5) {
      continue;
    }
    final a = bytes[p + 9];
    final b = bytes[p + 10];
    final c = bytes[p + 11];
    final d = bytes[p + 12];
    final e = bytes[p + 13];
    if ((a & c & e & 1) == 0) continue;
    return ((a & 0x0e) << 29) |
        (b << 22) |
        ((c & 0xfe) << 14) |
        (d << 7) |
        (e >> 1);
  }
  return null;
}
