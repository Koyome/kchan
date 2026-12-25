import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/playback_input.dart';
import 'package:kchan/widgets/player_timeline.dart';

void main() {
  test('跳转落位与音视频稳定推进分别判断，倍速等待正在执行的跳转', () async {
    final pending = Completer<void>();
    final rates = <double>[];
    final input = PlaybackInput(
      changeRate: (value) async => rates.add(value),
      seek: (_) => pending.future,
    );
    input.notePosition(100, playing: true);
    input.notePosition(300, playing: true);
    expect(input.hasProgress, isTrue);
    final jump = input.jump(const Duration(seconds: 40));
    final hold = input.boost(1);
    await Future<void>.delayed(Duration.zero);
    expect(input.hasProgress, isFalse);
    expect(rates, isEmpty);
    pending.complete();
    await Future.wait([jump, hold]);
    input.notePosition(40000, playing: true);
    expect(input.hasProgress, isFalse);
    input.notePosition(40200, playing: true);
    expect(input.hasProgress, isTrue);
    await input.release();
    expect(rates, [2, 1]);
  });

  test('重载保留最后一次拖动，包括拖到起点，不丢失正在恢复的位置', () {
    int target({
      int? queued,
      int? pending,
      int? resuming,
      int reported = 9000,
    }) => PlaybackInput.recoveryTarget(
      queued: queued,
      pending: pending,
      resuming: resuming,
      reported: reported,
      lastGood: 15000,
    );
    expect(target(queued: 0, pending: 42000, resuming: 32000), 0);
    expect(target(pending: 42000, resuming: 32000), 42000);
    expect(target(resuming: 32000), 32000);
    expect(target(), 9000);
    expect(target(reported: 0), 15000);
  });

  test('续播处理中连续拖动只补发最后一次，关闭后不再操作旧播放器', () async {
    final first = Completer<void>();
    final seeks = <int>[];
    final control = PlaybackInput(
      changeRate: (_) async {},
      seek: (p) async {
        seeks.add(p.inSeconds);
        await first.future;
      },
    );
    final resume = control.jump(const Duration(seconds: 15));
    await Future<void>.delayed(Duration.zero);
    final old = control.jump(const Duration(seconds: 40));
    final newest = control.jump(const Duration(seconds: 55));
    first.complete();
    await Future.wait([resume, old, newest]);
    expect(seeks, [15, 55]);
    final retired = control.jump(const Duration(seconds: 60));
    control.close();
    await retired;
    expect(seeks, [15, 55]);
  });

  test('倍速只发一次，松手恢复设置值，换集后松手不改新实例', () async {
    final rates = <double>[];
    final control = PlaybackInput(
      changeRate: (r) async => rates.add(r),
      seek: (_) async => fail('倍速不应跳转'),
    );
    await control.setRate(1.25);
    await control.boost(1);
    await control.boost(1);
    expect(control.boosting, isTrue);
    await control.release();
    await control.release();
    expect(rates, [1.25, 2, 1.25]);
    await control.boost(1.25);
    control.close();
    await control.release();
    final next = PlaybackInput(
      changeRate: (r) async => rates.add(r),
      seek: (_) async {},
    );
    await next.release();
    expect(rates, [1.25, 2, 1.25, 2]);
    expect(control.boosting, isFalse);
  });

  test('快速松手和失败后重试不遗留 2 倍速', () async {
    final rates = <double>[];
    final control = PlaybackInput(
      changeRate: (r) async {
        rates.add(r);
        if (rates.length == 1) throw StateError('not ready');
      },
      seek: (_) async {},
    );
    await expectLater(control.boost(1.5), throwsStateError);
    await control.release();
    final press = control.boost(1.5);
    await control.release();
    await press;
    expect(rates.last, 1.5);
    expect(control.boosting, isFalse);
  });

  testWidgets('时长短暂归零时仍可拖动，收到新集时长后使用新值', (tester) async {
    Duration? target;
    Widget draw(int reported, int known) => MaterialApp(
      home: Scaffold(
        body: PlayerTimeline(
          position: const Duration(seconds: 5),
          duration: Duration(
            milliseconds: PlaybackInput.durationMs(reported, known),
          ),
          onSeek: (p) => target = p,
        ),
      ),
    );
    await tester.pumpWidget(draw(120000, 0));
    final rect = tester.getRect(find.byType(GestureDetector).first);
    final gesture = await tester.startGesture(
      rect.centerLeft + const Offset(5, 0),
    );
    await gesture.moveTo(rect.center);
    await tester.pumpWidget(draw(0, 120000));
    await gesture.moveTo(rect.centerRight - const Offset(10, 0));
    await gesture.up();
    await tester.pump();
    expect(target?.inSeconds, greaterThan(110));
    expect(PlaybackInput.durationMs(84000, 120000), 84000);
    expect(PlaybackInput.durationMs(0, 0), 0);
  });
}
