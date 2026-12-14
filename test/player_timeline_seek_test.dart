import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/widgets/player_timeline.dart';

void main() {
  testWidgets('timeline drag fires onDragStart/onDragEnd and commits seek without snapback', (tester) async {
    var dragStarts = 0;
    var dragEnds = 0;
    Duration? committed;
    var currentPos = const Duration(seconds: 15);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => SizedBox(
              width: 360,
              child: PlayerTimeline(
                position: currentPos,
                duration: const Duration(minutes: 24),
                onDragStart: () => dragStarts++,
                onDragEnd: () => dragEnds++,
                onSeek: (target) => committed = target,
              ),
            ),
          ),
        ),
      ),
    );

    final bar = find.byType(GestureDetector).first;
    final rect = tester.getRect(bar);
    final gesture = await tester.startGesture(Offset(rect.left + 10, rect.center.dy));
    await tester.pump();
    await gesture.moveTo(Offset(rect.left + rect.width * 0.5, rect.center.dy));
    await tester.pump();
    expect(dragStarts, 1);
    expect(dragEnds, 0);

    await gesture.up();
    await tester.pump();
    expect(dragEnds, 1);
    expect(committed, isNotNull);
    expect(committed!.inMinutes, inInclusiveRange(10, 14));
  });

  testWidgets('tap seek commits target immediately', (tester) async {
    Duration? committed;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 360,
            child: PlayerTimeline(
              position: const Duration(seconds: 10),
              duration: const Duration(minutes: 24),
              onSeek: (target) => committed = target,
            ),
          ),
        ),
      ),
    );

    final bar = find.byType(GestureDetector).first;
    final rect = tester.getRect(bar);
    await tester.tapAt(Offset(rect.left + rect.width * 0.25, rect.center.dy));
    await tester.pump();
    expect(committed, isNotNull);
    expect(committed!.inMinutes, inInclusiveRange(4, 8));
  });

  testWidgets('unmounting timeline mid-drag notifies onDragEnd so auto-hide never sticks', (tester) async {
    var dragStarts = 0;
    var dragEnds = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 360,
            child: PlayerTimeline(
              position: const Duration(seconds: 15),
              duration: const Duration(minutes: 24),
              onDragStart: () => dragStarts++,
              onDragEnd: () => dragEnds++,
              onSeek: (_) {},
            ),
          ),
        ),
      ),
    );

    final bar = find.byType(GestureDetector).first;
    final rect = tester.getRect(bar);
    final gesture = await tester.startGesture(Offset(rect.left + 10, rect.center.dy));
    await tester.pump();
    await gesture.moveTo(Offset(rect.left + 120, rect.center.dy));
    await tester.pump();
    expect(dragStarts, 1);
    expect(dragEnds, 0);

    // Unmount widget mid-drag (e.g. rotation / layout swap).
    await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SizedBox.shrink())));
    await tester.pump();
    expect(dragEnds, 1);
    await gesture.up();
  });
}
