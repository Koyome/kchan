import 'dart:async';

/// Belongs to one controller only. New drags replace earlier queued jumps.
/// A rate change never restarts playback or changes the saved default.
class PlaybackInput {
  PlaybackInput({required this.changeRate, required this.seek});

  final Future<void> Function(double) changeRate;
  final Future<void> Function(Duration) seek;
  Future<void> _rates = Future.value();
  Future<void> _seeks = Future.value();
  int _rateRevision = 0;
  int _seekRevision = 0;
  bool _closed = false;
  double? _requestedRate;
  double? _restore;
  int? _anchorMs;
  bool _hasProgress = false;

  // A seek acknowledgement can precede the first decoded samples. Wait for
  // forward progress before changing the audio tempo on a fresh stream.
  bool get hasProgress => _hasProgress;
  void notePosition(int ms, {required bool playing}) {
    if (_closed) return;
    final previous = _anchorMs;
    if (!playing || previous == null || ms < previous || ms - previous > 2000) {
      _anchorMs = playing ? ms : null;
      _hasProgress = false;
    } else if (ms - previous >= 120) {
      _hasProgress = true;
      _anchorMs = ms;
    }
  }

  double? get restoreRate => _restore;
  bool get boosting => _restore != null;

  void cancelSeeks() => _seekRevision++;

  void close() {
    _closed = true;
    _restore = null;
    cancelSeeks();
  }

  Future<void> jump(Duration target) {
    final revision = ++_seekRevision;
    final job = _seeks.then((_) async {
      if (_closed || revision != _seekRevision) return;
      _anchorMs = null;
      _hasProgress = false;
      await seek(target).timeout(const Duration(seconds: 4));
    });
    _seeks = job.catchError((Object _) {});
    return job;
  }

  Future<void> setRate(double value) {
    if (_closed || _requestedRate == value) return _rates;
    _requestedRate = value;
    final revision = ++_rateRevision;
    final job = _rates.then((_) async {
      if (value == 2 && !_closed && revision == _rateRevision) await _seeks;
      if (_closed || revision != _rateRevision) return;
      try {
        await changeRate(value).timeout(const Duration(seconds: 2));
      } catch (_) {
        if (_rateRevision == revision) _requestedRate = null;
        rethrow;
      }
    });
    _rates = job.catchError((Object _) {});
    return job;
  }

  Future<void> boost(double current) {
    final original = _requestedRate ?? current;
    if (_closed || boosting || original == 2) return Future.value();
    _restore = original;
    return setRate(2);
  }

  Future<void> release() {
    final rate = _restore;
    _restore = null;
    return rate == null ? Future.value() : setRate(rate);
  }

  static int durationMs(int reported, int known) =>
      reported > 0 ? reported : known;

  static int recoveryTarget({
    required int? queued,
    required int? pending,
    required int? resuming,
    required int reported,
    required int lastGood,
  }) => queued ?? pending ?? resuming ?? (reported > 0 ? reported : lastGood);
}
