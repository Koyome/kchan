import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/widgets/player_timeline.dart';

void main() {
  Finder track() => find.descendant(
    of: find.byType(PlayerTimeline),
    matching: find.byWidgetPredicate(
      (widget) => widget is CustomPaint && widget.painter != null,
    ),
  );

  Widget timeline(Duration duration, ValueChanged<Duration> onSeek) =>
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 360,
              child: PlayerTimeline(
                position: const Duration(seconds: 12),
                duration: duration,
                onSeek: onSeek,
              ),
            ),
          ),
        ),
      );

  testWidgets(
    'unknown duration keeps the same sized track and waits before seeking',
    (tester) async {
      final positions = <Duration>[];
      await tester.pumpWidget(timeline(Duration.zero, positions.add));
      final initial = tester.getRect(track());
      expect(find.text('00:12'), findsOneWidget);
      expect(find.text('–:––'), findsOneWidget);
      await tester.tapAt(initial.center);
      expect(positions, isEmpty);

      await tester.pumpWidget(
        timeline(const Duration(minutes: 1), positions.add),
      );
      final ready = tester.getRect(track());
      expect(ready.top, initial.top);
      expect(ready.bottom, initial.bottom);
      expect(find.text('01:00'), findsOneWidget);
      await tester.tapAt(ready.center);
      expect(positions, [const Duration(seconds: 30)]);
    },
  );

  testWidgets('scrubbing the shared track commits only after release', (
    tester,
  ) async {
    final positions = <Duration>[];
    await tester.pumpWidget(
      timeline(const Duration(minutes: 1), positions.add),
    );
    final area = tester.getRect(track());
    final gesture = await tester.startGesture(
      area.centerLeft + Offset(area.width * .15, 0),
    );
    await gesture.moveTo(area.centerLeft + Offset(area.width * .5, 0));
    await gesture.moveTo(area.centerLeft + Offset(area.width * .75, 0));
    await tester.pump();
    expect(positions, isEmpty);
    await gesture.up();
    await tester.pump();
    expect(positions, [const Duration(seconds: 45)]);
  });
}
