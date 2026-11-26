part of 'local_store.dart';

typedef WatchSpan = ({int startMs, int endMs});

/// Compares the video clock with monotonic time to reject seeks and stalled time.
class WatchCoverageSampler {
  ({int position, int duration, int elapsed, double rate, int revision})? _last;

  WatchSpan? observe({
    required int positionMs,
    required int durationMs,
    required int elapsedMs,
    required double rate,
    required int revision,
    required bool eligible,
  }) {
    if (!eligible || durationMs <= 0 || !rate.isFinite || rate <= 0) {
      _last = null;
      return null;
    }
    final previous = _last;
    final current = (
      position: positionMs,
      duration: durationMs,
      elapsed: elapsedMs,
      rate: rate,
      revision: revision,
    );
    if (previous == null ||
        previous.revision != revision ||
        previous.rate != rate ||
        previous.duration != durationMs) {
      _last = current;
      return null;
    }
    final wall = elapsedMs - previous.elapsed;
    final advanced = positionMs - previous.position;
    if (advanced < 0 ||
        wall < 0 ||
        wall > 2500 ||
        advanced > wall * rate + 200) {
      _last = current;
      return null;
    }
    if (wall < 250 || advanced == 0) return null;
    _last = current;
    return (startMs: previous.position, endMs: positionMs);
  }
}

class WatchFootprintTitle {
  WatchFootprintTitle(this.subject, this._episodes, this.lastCountedAt);
  final Subject subject;
  final Set<double> _episodes;
  int lastCountedAt;
  int get episodeCount => _episodes.length;
}

typedef _CoverageKey = ({
  int subjectId,
  double episode,
  String timeline,
  int durationMs,
});

class WatchFootprintStore extends _JsonFileStore {
  static const requiredPercent = 80;
  final _titles = <int, WatchFootprintTitle>{};
  final _coverage = <_CoverageKey, List<WatchSpan>>{};
  bool _dirty = false;
  Future<void>? _writes;

  @override
  String get fileName => 'watch_footprint.json';

  int get titleCount => _titles.length;
  int get episodeCount =>
      _titles.values.fold(0, (n, title) => n + title.episodeCount);
  List<WatchFootprintTitle> get titles =>
      _titles.values.toList()
        ..sort((a, b) => b.lastCountedAt.compareTo(a.lastCountedAt));

  bool hasEpisode(int subjectId, double episode) =>
      _titles[subjectId]?._episodes.contains(episode) ?? false;

  void recordSpan({
    required Subject subject,
    required double episode,
    required String timeline,
    required int durationMs,
    required WatchSpan span,
  }) {
    if (subject.id <= 0 ||
        !episode.isFinite ||
        episode <= 0 ||
        timeline.isEmpty ||
        durationMs <= 0 ||
        hasEpisode(subject.id, episode)) {
      return;
    }
    final start = span.startMs.clamp(0, durationMs);
    final end = span.endMs.clamp(0, durationMs);
    if (end <= start) return;
    final key = (
      subjectId: subject.id,
      episode: episode,
      timeline: timeline,
      durationMs: durationMs,
    );
    final spans = _coverage.putIfAbsent(key, () => []);
    if (spans.any((range) => range.startMs <= start && range.endMs >= end)) {
      return;
    }
    _mergeSpan(spans, (startMs: start, endMs: end));
    _dirty = true;
    final covered = spans.fold<int>(
      0,
      (n, range) => n + range.endMs - range.startMs,
    );
    if (covered * 100 < durationMs * requiredPercent) return;

    _coverage.removeWhere(
      (record, _) =>
          record.subjectId == subject.id && record.episode == episode,
    );
    final now = DateTime.now().millisecondsSinceEpoch;
    final title = _titles.putIfAbsent(
      subject.id,
      () => WatchFootprintTitle(
        Subject.fromSnapshot(subject.toSnapshot()),
        {},
        now,
      ),
    );
    title._episodes.add(episode);
    title.lastCountedAt = now;
    unawaited(flush());
    notifyListeners();
  }

  static void _mergeSpan(List<WatchSpan> spans, WatchSpan span) {
    var start = span.startMs;
    var end = span.endMs;
    var first = 0;
    while (first < spans.length && spans[first].endMs < start) {
      first++;
    }
    var next = first;
    while (next < spans.length && spans[next].startMs <= end) {
      final existing = spans[next++];
      if (existing.startMs < start) start = existing.startMs;
      if (existing.endMs > end) end = existing.endMs;
    }
    spans.replaceRange(first, next, [(startMs: start, endMs: end)]);
  }

  @override
  void load(dynamic json) {
    if (json is! Map) return;
    for (final row in (json['titles'] as List? ?? const [])) {
      if (row is! Map || row['subject'] is! Map || row['episodes'] is! List) {
        continue;
      }
      try {
        final subject = Subject.fromSnapshot(
          Map<String, dynamic>.from(row['subject'] as Map),
        );
        final episodes = (row['episodes'] as List)
            .whereType<num>()
            .map((value) => value.toDouble())
            .where((value) => value.isFinite && value > 0)
            .toSet();
        if (subject.id > 0 && episodes.isNotEmpty) {
          _titles[subject.id] = WatchFootprintTitle(
            subject,
            episodes,
            (row['last'] as int?) ?? 0,
          );
        }
      } catch (_) {}
    }
    for (final row in (json['partial'] as List? ?? const [])) {
      if (row is! Map ||
          row['id'] is! int ||
          row['episode'] is! num ||
          row['timeline'] is! String ||
          row['duration'] is! int ||
          row['spans'] is! List) {
        continue;
      }
      final id = row['id'] as int;
      final episode = (row['episode'] as num).toDouble();
      final timeline = row['timeline'] as String;
      final duration = row['duration'] as int;
      if (id <= 0 ||
          !episode.isFinite ||
          episode <= 0 ||
          timeline.isEmpty ||
          duration <= 0 ||
          hasEpisode(id, episode)) {
        continue;
      }
      final spans = <WatchSpan>[];
      for (final range in row['spans'] as List) {
        if (range is! List ||
            range.length != 2 ||
            range[0] is! int ||
            range[1] is! int) {
          continue;
        }
        final start = range[0] as int;
        final end = range[1] as int;
        if (start >= 0 && end > start && end <= duration) {
          _mergeSpan(spans, (startMs: start, endMs: end));
        }
      }
      if (spans.isNotEmpty) {
        _coverage[(
              subjectId: id,
              episode: episode,
              timeline: timeline,
              durationMs: duration,
            )] =
            spans;
      }
    }
  }

  @override
  Map<String, Object> dump() => {
    'titles': [
      for (final title in _titles.values)
        {
          'subject': title.subject.toSnapshot(),
          'episodes': title._episodes.toList(),
          'last': title.lastCountedAt,
        },
    ],
    'partial': [
      for (final entry in _coverage.entries)
        {
          'id': entry.key.subjectId,
          'episode': entry.key.episode,
          'timeline': entry.key.timeline,
          'duration': entry.key.durationMs,
          'spans': [
            for (final span in entry.value) [span.startMs, span.endMs],
          ],
        },
    ],
  };

  Future<void> flush() {
    if (!_loaded || !_dirty) return _writes ?? Future<void>.value();
    final snapshot = jsonEncode(dump());
    _dirty = false;
    return _writes = (_writes ?? Future<void>.value()).then((_) async {
      try {
        final temp = File('${_file.path}.tmp');
        await temp.writeAsString(snapshot, flush: true);
        await temp.rename(_file.path);
      } catch (_) {
        _dirty = true;
      }
    });
  }

  Future<void> clear() {
    _titles.clear();
    _coverage.clear();
    _dirty = true;
    notifyListeners();
    return flush();
  }
}
