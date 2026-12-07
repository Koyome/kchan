import 'dart:async';

import 'package:flutter/foundation.dart';

/// A decoded video must advance after the first eligible sample. A seek,
/// decoder initialization or a single frame at a fixed position is not enough.
class PlaybackStartCheck {
  int? _positionMs;

  void reset(Duration position) => _positionMs = position.inMilliseconds;

  bool observe(Duration position, {required bool canAdvance}) {
    final previous = _positionMs;
    reset(position);
    if (!canAdvance || previous == null) return false;
    final delta = position.inMilliseconds - previous;
    return delta > 0 && delta <= 2000;
  }
}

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
/// The timer caps stalled attempts and is outside the successful playback path.
Future<bool> waitForPlaybackSignal(
  Listenable updates,
  bool? Function() sample, {
  Future<void> Function()? request,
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
    if (!result.isCompleted && request != null) {
      unawaited(
        Future<void>.sync(request).then<void>(
          (_) {
            check();
          },
          onError: (Object error) {
            finish(false);
          },
        ),
      );
    }
    return await result.future;
  } finally {
    deadline.cancel();
    updates.removeListener(check);
  }
}
