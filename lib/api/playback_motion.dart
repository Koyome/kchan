import 'dart:async';

import 'package:flutter/foundation.dart';

/// Time spent at one position while the user expects playback to continue.
class PlaybackStallCheck {
  Duration? _position;
  Duration? _unchangedSince;

  bool observe(Duration position, Duration elapsed, {required bool active}) {
    // Native decoders can oscillate between adjacent timestamps while
    // showing one frame. User seeks & pauses already clear the anchor.
    final anchor = _position;
    if (!active || anchor == null || _unchangedSince == null ||
        position - anchor >= const Duration(milliseconds: 120)) {
      _position = active ? position : null;
      _unchangedSince = active ? elapsed : null;
      return false;
    }
    return elapsed - _unchangedSince! >= const Duration(seconds: 12);
  }
}

/// Allows another refresh after the replacement stream has played normally.
class SameSourceRetry {
  bool _used = false;
  Duration? _position;
  Duration _advance = Duration.zero;

  bool get used => _used;

  bool consume() {
    if (_used) return false;
    _used = true;
    return true;
  }

  void reset() {
    _used = false;
    _position = null;
    _advance = Duration.zero;
  }

  void observe(Duration position, {required bool active}) {
    if (!_used) return;
    final previous = _position;
    _position = active ? position : null;
    if (!active || previous == null) return;
    final step = position - previous;
    if (step <= Duration.zero || step > const Duration(seconds: 3)) return;
    _advance += step;
    if (_advance >= const Duration(seconds: 30)) reset();
  }
}

bool playbackEndedEarly(Duration position, Duration duration) =>
    duration - position > const Duration(seconds: 10);

/// React to a playback event immediately. Null means another update is needed.
/// Use this for a background seek without delaying the video surface.
Future<bool> waitForPlaybackSignal(
  Listenable updates,
  bool? Function() sample, {
  required Duration timeout,
}) async {
  final result = Completer<bool>();
  void finish(bool value) {
    if (!result.isCompleted) result.complete(value);
  }

  void check() {
    if (result.isCompleted) return;
    final state = sample();
    if (state != null) finish(state);
  }

  updates.addListener(check);
  final deadline = Timer(timeout, () => finish(false));
  try {
    check();
    return await result.future;
  } finally {
    deadline.cancel();
    updates.removeListener(check);
  }
}

/// One short observation window after returning to the foreground. No polling
/// during normal playback and no wait before the first play command.
class ForegroundPlaybackRecovery {
  Timer? _timer;
  int _revision = 0;

  void cancel() {
    _revision++;
    _timer?.cancel();
    _timer = null;
  }

  void watch({
    required bool Function() active,
    required Duration Function() position,
    required bool Function() buffering,
    required Future<void> Function() seek,
    required Future<void> Function() play,
    required void Function() restart,
  }) {
    cancel();
    final revision = _revision;
    var initial = position();
    bool stuck() => revision == _revision && active() &&
        position() <= initial + const Duration(milliseconds: 100);

    Future<void> nudge() async {
      if (!stuck()) return;
      // Allow a slow connection to fill its buffer. A stuck native seek must
      // not prevent the final check from running.
      _timer = Timer(Duration(seconds: buffering() ? 6 : 4), () {
        if (stuck()) restart();
      });
      if (!buffering()) {
        try {
          await seek().timeout(const Duration(seconds: 1));
          // A seek may restore the saved position after a native reset to 0.
          // Only movement after that seek proves playback actually resumed.
          if (revision == _revision && active()) initial = position();
        } catch (_) {}
      }
      if (revision == _revision && active()) {
        try {
          await play();
        } catch (_) {}
      }
    }

    _timer = Timer(const Duration(milliseconds: 1500), () {
      if (!stuck()) return;
      if (buffering()) {
        _timer = Timer(const Duration(seconds: 2), nudge);
      } else {
        unawaited(nudge());
      }
    });
  }
}
