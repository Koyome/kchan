import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/playback_motion.dart';

void main() {
  test('recovers from premature EOF without marking a normal ending failed', () {
    const duration = Duration(minutes: 24);
    expect(playbackEndedEarly(const Duration(minutes: 7), duration), isTrue);
    expect(playbackEndedEarly(duration - const Duration(seconds: 2), duration), isFalse);
    expect(playbackEndedEarly(Duration.zero, Duration.zero), isFalse);
  });

  test('a stable resume restores one recovery after new playback progress', () {
    final retry = SameSourceRetry();
    expect(retry.consume(), isTrue);
    expect(retry.consume(), isFalse);
    retry.observe(const Duration(seconds: 40), active: false);
    retry.observe(const Duration(minutes: 8), active: true);
    expect(retry.consume(), isFalse);
    for (var seconds = 1; seconds <= 30; seconds++) {
      retry.observe(Duration(seconds: 480 + seconds), active: true);
    }
    expect(retry.consume(), isTrue);
    expect(retry.consume(), isFalse);
  });

  testWidgets('a background seek observes metadata as soon as it arrives', (
    tester,
  ) async {
    final updates = _PlaybackUpdates();
    addTearDown(updates.dispose);
    var ready = false;
    final waiting = waitForPlaybackSignal(
      updates,
      () => ready ? true : null,
      timeout: const Duration(seconds: 12),
    );
    ready = true;
    updates.emit();
    expect(await waiting, isTrue);
    expect(updates.isObserved, isFalse);
  });

  testWidgets('a background seek stops listening when metadata never arrives', (
    tester,
  ) async {
    final updates = _PlaybackUpdates();
    addTearDown(updates.dispose);
    final waiting = waitForPlaybackSignal(
      updates,
      () => null,
      timeout: const Duration(seconds: 12),
    );
    await tester.pump(const Duration(seconds: 12));
    expect(await waiting, isFalse);
    expect(updates.isObserved, isFalse);
  });

  test('a frozen retry is detected even when the decoder reports no FPS', () {
    final check = PlaybackStallCheck();
    const frozen = Duration(milliseconds: 650);

    expect(check.observe(frozen, Duration.zero, active: true), isFalse);
    expect(
      check.observe(frozen, const Duration(seconds: 9), active: true),
      isFalse,
    );
    expect(
      check.observe(frozen, const Duration(seconds: 12), active: true),
      isTrue,
    );
  });

  test('片头位置在相邻帧间抖动不能一直推迟卡死恢复', () {
    final check = PlaybackStallCheck();
    for (var tick = 0; tick <= 4; tick++) {
      final frozen = check.observe(
        Duration(milliseconds: tick.isEven ? 521 : 562),
        Duration(seconds: tick * 3),
        active: true,
      );
      expect(frozen, tick == 4);
    }
    expect(
      check.observe(
        const Duration(seconds: 1),
        const Duration(seconds: 15),
        active: true,
      ),
      isFalse,
    );
  });

  test('a pause, seek or resumed clock restarts the stall window', () {
    final check = PlaybackStallCheck();
    const position = Duration(minutes: 4);

    expect(check.observe(position, Duration.zero, active: true), isFalse);
    expect(
      check.observe(position, const Duration(seconds: 10), active: false),
      isFalse,
    );
    expect(
      check.observe(position, const Duration(seconds: 25), active: true),
      isFalse,
    );
    expect(
      check.observe(
        position + const Duration(seconds: 2),
        const Duration(seconds: 36),
        active: true,
      ),
      isFalse,
    );
    expect(
      check.observe(
        position + const Duration(seconds: 2),
        const Duration(seconds: 38),
        active: true,
      ),
      isFalse,
    );
  });
}

class _PlaybackUpdates extends ChangeNotifier {
  bool get isObserved => hasListeners;

  void emit() => notifyListeners();
}
