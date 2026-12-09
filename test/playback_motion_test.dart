import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/playback_motion.dart';

void main() {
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
