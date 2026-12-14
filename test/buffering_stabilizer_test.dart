import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/buffering_stabilizer.dart';

void main() {
  test('suppresses spurious rawBuffering=true while position advances smoothly', () async {
    var changes = 0;
    final s = BufferingStabilizer(
      onChanged: () => changes++,
      confirmDelay: const Duration(milliseconds: 60),
      stallTimeout: const Duration(milliseconds: 160),
    );
    addTearDown(s.dispose);

    s.update(
      rawBuffering: false,
      playing: true,
      completed: false,
      position: const Duration(seconds: 10),
    );
    // Backend emits spurious buffering=true while video keeps playing.
    s.update(
      rawBuffering: true,
      playing: true,
      completed: false,
      position: const Duration(seconds: 10),
    );
    expect(s.isBuffering, isFalse);

    await Future<void>.delayed(const Duration(milliseconds: 30));
    s.update(
      rawBuffering: true,
      playing: true,
      completed: false,
      position: const Duration(milliseconds: 10150),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(s.isBuffering, isFalse);
    expect(changes, 0);
  });

  test('shows buffering on real stall and clears even if rawBuffering stays stuck true', () async {
    final states = <bool>[];
    late final BufferingStabilizer s;
    s = BufferingStabilizer(
      onChanged: () => states.add(s.isBuffering),
      confirmDelay: const Duration(milliseconds: 50),
      stallTimeout: const Duration(milliseconds: 120),
    );
    addTearDown(s.dispose);

    s.update(
      rawBuffering: true,
      playing: true,
      completed: false,
      position: const Duration(seconds: 20),
    );
    expect(s.isBuffering, isFalse);

    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(s.isBuffering, isTrue);

    // Playback resumes across multiple small ticks, while rawBuffering remains stuck true.
    s.update(
      rawBuffering: true,
      playing: true,
      completed: false,
      position: const Duration(milliseconds: 20060),
    );
    expect(s.isBuffering, isTrue);
    s.update(
      rawBuffering: true,
      playing: true,
      completed: false,
      position: const Duration(milliseconds: 20140),
    );
    expect(s.isBuffering, isFalse);

    // If a real stall happens later while rawBuffering is still stuck true,
    // the stall watchdog detects it.
    await Future<void>.delayed(const Duration(milliseconds: 160));
    expect(s.isBuffering, isTrue);
    expect(states, [true, false, true]);
  });

  test('seek jump does not falsely clear buffering until playback advances', () async {
    final s = BufferingStabilizer(
      onChanged: () {},
      confirmDelay: const Duration(milliseconds: 60),
      seekConfirmDelay: const Duration(milliseconds: 40),
      stallTimeout: const Duration(milliseconds: 150),
    );
    addTearDown(s.dispose);

    s.update(
      rawBuffering: false,
      playing: true,
      completed: false,
      position: const Duration(seconds: 5),
    );
    s.noteSeek(const Duration(seconds: 120));
    s.update(
      rawBuffering: true,
      playing: true,
      completed: false,
      position: const Duration(seconds: 120),
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(s.isBuffering, isTrue);

    // Genuine forward progress at the seek target clears buffering immediately.
    s.update(
      rawBuffering: true,
      playing: true,
      completed: false,
      position: const Duration(milliseconds: 120150),
    );
    expect(s.isBuffering, isFalse);
  });

  test('pause and completion clear buffering immediately', () async {
    final s = BufferingStabilizer(
      onChanged: () {},
      confirmDelay: const Duration(milliseconds: 40),
    );
    addTearDown(s.dispose);

    s.update(
      rawBuffering: true,
      playing: true,
      completed: false,
      position: const Duration(seconds: 3),
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(s.isBuffering, isTrue);

    s.notePause();
    expect(s.isBuffering, isFalse);

    s.notePlay();
    s.update(
      rawBuffering: true,
      playing: true,
      completed: false,
      position: const Duration(seconds: 3),
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(s.isBuffering, isTrue);

    s.update(
      rawBuffering: true,
      playing: false,
      completed: true,
      position: const Duration(minutes: 24),
    );
    expect(s.isBuffering, isFalse);
  });

  test('queued pre-pause playing=true callback does not re-enable buffering while paused', () async {
    final s = BufferingStabilizer(
      onChanged: () {},
      confirmDelay: const Duration(milliseconds: 40),
    );
    addTearDown(s.dispose);

    s.update(
      rawBuffering: true,
      playing: true,
      completed: false,
      position: const Duration(seconds: 8),
    );
    s.notePause();
    // Queued native callback arrives before native pause completes.
    s.update(
      rawBuffering: true,
      playing: true,
      completed: false,
      position: const Duration(seconds: 8),
    );
    // Native pause finishes.
    s.update(
      rawBuffering: true,
      playing: false,
      completed: false,
      position: const Duration(seconds: 8),
    );
    await Future<void>.delayed(const Duration(milliseconds: 70));
    expect(s.isBuffering, isFalse);
  });

  test('stale pre-seek ticks from old position do not prematurely cancel seek buffering', () async {
    final s = BufferingStabilizer(
      onChanged: () {},
      confirmDelay: const Duration(milliseconds: 120),
      seekConfirmDelay: const Duration(milliseconds: 40),
      stallTimeout: const Duration(milliseconds: 200),
    );
    addTearDown(s.dispose);

    s.update(
      rawBuffering: false,
      playing: true,
      completed: false,
      position: const Duration(seconds: 10),
    );
    s.noteSeek(const Duration(seconds: 120));
    // Stale ticks from 10s arrive before backend jumps to 120s.
    s.update(
      rawBuffering: true,
      playing: true,
      completed: false,
      position: const Duration(milliseconds: 10050),
    );
    s.update(
      rawBuffering: true,
      playing: true,
      completed: false,
      position: const Duration(milliseconds: 10200),
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(s.isBuffering, isTrue);

    // Seek lands near 120s and advances smoothly -> clears immediately.
    s.update(
      rawBuffering: true,
      playing: true,
      completed: false,
      position: const Duration(milliseconds: 119800),
    );
    s.update(
      rawBuffering: true,
      playing: true,
      completed: false,
      position: const Duration(milliseconds: 119950),
    );
    expect(s.isBuffering, isFalse);
  });
}
