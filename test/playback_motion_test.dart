import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/playback_motion.dart';

void main() {
  testWidgets('the first advancing frame confirms playback without a delay', (
    tester,
  ) async {
    final updates = _PlaybackUpdates();
    addTearDown(updates.dispose);
    final motion = PlaybackStartCheck();
    var position = Duration.zero;
    var outputReady = false;
    bool? result;

    final waiting = waitForPlaybackSignal(
      updates,
      () => motion.observe(position, canAdvance: outputReady) ? true : null,
      request: () async {
        outputReady = true;
        position = const Duration(milliseconds: 33);
        updates.emit();
      },
      timeout: const Duration(seconds: 12),
    );
    await waiting.then((started) => result = started);

    expect(result, isTrue);
    expect(updates.isObserved, isFalse);
  });

  testWidgets('a stuck command is capped without delaying later playback', (
    tester,
  ) async {
    final updates = _PlaybackUpdates();
    addTearDown(updates.dispose);
    bool? result;
    final waiting = waitForPlaybackSignal(
      updates,
      () => null,
      timeout: const Duration(seconds: 12),
    ).then((started) => result = started);

    await tester.pump(const Duration(seconds: 11));
    expect(result, isNull);
    await tester.pump(const Duration(seconds: 1));
    await waiting;
    expect(result, isFalse);
    expect(updates.isObserved, isFalse);
  });

  test('a frozen next episode never passes the startup check', () {
    final check = PlaybackStartCheck();

    for (var sample = 0; sample < 5; sample++) {
      expect(
        check.observe(const Duration(seconds: 2), canAdvance: true),
        isFalse,
      );
    }
    expect(
      check.observe(const Duration(milliseconds: 2120), canAdvance: true),
      isTrue,
    );
  });

  test('a black retry at zero waits for video output and advancing time', () {
    final check = PlaybackStartCheck();

    expect(check.observe(Duration.zero, canAdvance: true), isFalse);
    expect(check.observe(Duration.zero, canAdvance: true), isFalse);
    expect(
      check.observe(const Duration(milliseconds: 300), canAdvance: false),
      isFalse,
    );
    expect(
      check.observe(const Duration(milliseconds: 300), canAdvance: true),
      isFalse,
    );
    expect(
      check.observe(const Duration(milliseconds: 560), canAdvance: true),
      isTrue,
    );
  });

  test('resuming at a saved position needs motion after that seek', () {
    final check = PlaybackStartCheck();
    const resume = Duration(minutes: 10, seconds: 15);

    expect(check.observe(Duration.zero, canAdvance: true), isFalse);
    expect(check.observe(resume, canAdvance: true), isFalse);
    expect(check.observe(resume, canAdvance: true), isFalse);
    expect(
      check.observe(
        resume + const Duration(milliseconds: 125),
        canAdvance: true,
      ),
      isTrue,
    );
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
