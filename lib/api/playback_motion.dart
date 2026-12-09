import 'dart:async';

import 'package:flutter/foundation.dart';

/// Time spent at one position while the user expects playback to continue.
class PlaybackStallCheck {
  Duration? _position;
  Duration? _unchangedSince;

  bool observe(Duration position, Duration elapsed, {required bool active}) {
    if (!active || position != _position || _unchangedSince == null) {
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
