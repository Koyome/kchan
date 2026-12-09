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
