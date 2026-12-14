import 'dart:async';

/// Filters transient and stuck `buffering=true` states from native backends
/// (AVPlayer / ExoPlayer / libmpv) using actual playback position progress as
/// the ground truth.
///
/// Why this exists:
/// - iOS `AVPlayer` (`video_player`) and `libmpv` (`media_kit`) can emit
///   `buffering=true` while frames and `position` keep advancing smoothly, or
///   miss the matching `buffering=false` event after a brief dip / seek.
/// - Exposing raw `buffering` directly causes the loading indicator to stay
///   visible and danmaku to stay paused while the video plays normally.
class BufferingStabilizer {
  BufferingStabilizer({
    required this.onChanged,
    this.confirmDelay = const Duration(milliseconds: 420),
    this.seekConfirmDelay = const Duration(milliseconds: 260),
    this.stallTimeout = const Duration(milliseconds: 950),
    this.minForwardProgressMs = 120,
    this.maxSmoothTickDeltaMs = 2500,
    this.staleSeekIgnoreWindow = const Duration(milliseconds: 600),
  });

  final void Function() onChanged;
  final Duration confirmDelay;
  final Duration seekConfirmDelay;
  final Duration stallTimeout;
  final int minForwardProgressMs;
  final int maxSmoothTickDeltaMs;
  final Duration staleSeekIgnoreWindow;

  bool _effectiveBuffering = false;
  bool _rawBuffering = false;
  bool _playing = false;
  bool _completed = false;
  bool _pausedByUser = false;
  bool _awaitingPauseAck = false;
  bool _seeking = false;
  bool _disposed = false;

  Duration? _lastPos;
  Duration? _seekTarget;
  DateTime? _seekAt;
  int _forwardAccumMs = 0;

  Timer? _confirmTimer;
  Timer? _stallTimer;

  bool get isBuffering => _effectiveBuffering;

  void notePlay() {
    if (_disposed) return;
    _pausedByUser = false;
    _awaitingPauseAck = false;
  }

  void notePause() {
    if (_disposed) return;
    _pausedByUser = true;
    // Ignore queued pre-pause native `playing=true` callbacks until the
    // backend actually reports `playing=false` (or `notePlay()` is called).
    _awaitingPauseAck = _playing;
    _seeking = false;
    _seekTarget = null;
    _seekAt = null;
    _cancelTimers();
    _setEffective(false);
  }

  void noteSeek(Duration target) {
    if (_disposed) return;
    _seeking = true;
    _seekTarget = target;
    _seekAt = DateTime.now();
    _lastPos = target;
    _forwardAccumMs = 0;
    _stallTimer?.cancel();
    _stallTimer = null;
  }

  void update({
    required bool rawBuffering,
    required bool playing,
    required bool completed,
    required Duration position,
  }) {
    if (_disposed) return;
    _rawBuffering = rawBuffering;
    _playing = playing;
    _completed = completed;
    if (!playing) {
      _awaitingPauseAck = false;
    } else if (!_awaitingPauseAck) {
      // External resume (e.g. Lock Screen / Control Center / audio route).
      _pausedByUser = false;
    }

    // Drop stale pre-seek position ticks that were queued on the native stream
    // before the backend actually jumped to `_seekTarget`.
    final seekTarget = _seekTarget;
    final seekAt = _seekAt;
    final stalePreSeek = _seeking &&
        seekTarget != null &&
        seekAt != null &&
        DateTime.now().difference(seekAt) < staleSeekIgnoreWindow &&
        (position.inMilliseconds - seekTarget.inMilliseconds).abs() > 4000;

    var confirmedForward = false;
    if (!stalePreSeek) {
      final prev = _lastPos;
      _lastPos = position;
      if (prev != null && playing && !completed && !_pausedByUser) {
        final deltaMs = position.inMilliseconds - prev.inMilliseconds;
        if (deltaMs > 0 && deltaMs <= maxSmoothTickDeltaMs) {
          _forwardAccumMs += deltaMs;
          if (_forwardAccumMs >= minForwardProgressMs) {
            confirmedForward = true;
            _forwardAccumMs = 0;
            _seeking = false;
            _seekTarget = null;
            _seekAt = null;
          }
        } else if (deltaMs < 0 || deltaMs > maxSmoothTickDeltaMs) {
          // Seek jump or timeline discontinuity: wait for genuine playback ticks.
          _forwardAccumMs = 0;
        }
      } else if (!playing || completed || _pausedByUser) {
        _forwardAccumMs = 0;
      }
    }

    if (completed || _pausedByUser || !rawBuffering) {
      _cancelTimers();
      if (!rawBuffering) {
        _seeking = false;
        _seekTarget = null;
        _seekAt = null;
      }
      _setEffective(false);
      return;
    }

    // rawBuffering == true, not completed, not paused by user.
    if (confirmedForward) {
      // Video is demonstrably playing forward despite rawBuffering == true.
      _confirmTimer?.cancel();
      _confirmTimer = null;
      _setEffective(false);
      _armStallWatchdog();
      return;
    }

    if (_effectiveBuffering) {
      // Already showing buffering; stay on until rawBuffering clears or
      // smooth forward playback is confirmed.
      return;
    }

    // Not currently showing buffering: wait briefly to confirm the stream has
    // actually stalled rather than emitting a spurious/brief raw flag.
    if (_stallTimer != null) {
      // Already monitoring a previously-suppressed stuck rawBuffering flag.
      return;
    }
    _confirmTimer ??= Timer(_seeking ? seekConfirmDelay : confirmDelay, () {
      _confirmTimer = null;
      if (_disposed) return;
      if (_rawBuffering && !_completed && !_pausedByUser) {
        _setEffective(true);
      }
    });
  }

  void _armStallWatchdog() {
    _stallTimer?.cancel();
    _stallTimer = Timer(stallTimeout, () {
      _stallTimer = null;
      if (_disposed) return;
      if (_rawBuffering && _playing && !_completed && !_pausedByUser) {
        _setEffective(true);
      }
    });
  }

  void _cancelTimers() {
    _confirmTimer?.cancel();
    _confirmTimer = null;
    _stallTimer?.cancel();
    _stallTimer = null;
  }

  void _setEffective(bool value) {
    if (_effectiveBuffering == value) return;
    _effectiveBuffering = value;
    if (!_disposed) onChanged();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _cancelTimers();
  }
}
