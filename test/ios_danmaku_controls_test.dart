import 'package:canvas_danmaku/scroll_danmaku_painter.dart';
import 'package:canvas_danmaku/static_danmaku_painter.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/danmaku_source.dart';
import 'package:kchan/store/local_store.dart';
import 'package:kchan/widgets/danmaku_controls.dart';
import 'package:kchan/widgets/danmaku_layer.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('iOS 弹幕默认选中跟随倍速和顶部，用户选项保存到下次启动', () async {
    SharedPreferences.setMockInitialValues({});
    final first = SettingsStore();
    addTearDown(first.dispose);
    await first.init();
    expect(first.danmakuFollowSpeed, isTrue);
    expect(first.danmakuShowTop, isTrue);
    expect(first.danmakuShowBottom, isFalse);
    expect(first.danmakuBlockedWords, isEmpty);
    await first.setDanmakuPlaybackOptions(
      followSpeed: false,
      showTop: false,
      showBottom: true,
      blockedWords: ['剧透', 'Spoiler'],
    );

    final next = SettingsStore();
    addTearDown(next.dispose);
    await next.init();
    expect(next.danmakuFollowSpeed, isFalse);
    expect(next.danmakuShowTop, isFalse);
    expect(next.danmakuShowBottom, isTrue);
    expect(next.danmakuBlockedWords, ['剧透', 'Spoiler']);
  });

  testWidgets('三颗按钮可独立切换并输入多条关键词', (tester) async {
    var style = const DanmakuStyle(followVideoSpeed: true, showBottom: false);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DanmakuControls(
            initialStyle: style,
            onChanged: (value) => style = value,
          ),
        ),
      ),
    );
    final chips = tester.widgetList<FilterChip>(find.byType(FilterChip));
    expect(chips.map((chip) => chip.selected), [true, true, false]);
    await tester.tap(find.text('底部弹幕'));
    await tester.pump();
    await tester.tap(find.text('顶部弹幕'));
    await tester.pump();
    expect(style.showBottom, isTrue);
    expect(style.showTop, isFalse);
    expect(style.followVideoSpeed, isTrue);
    await tester.enterText(
      find.byType(TextField),
      '剧透， Spoiler; spoiler\n无关广告',
    );
    await tester.tap(find.text('应用关键词'));
    await tester.pump();
    expect(style.blockedWords, ['剧透', 'Spoiler', '无关广告']);
  });

  testWidgets('滚动与固定弹幕跟随 2x，关闭跟随后恢复原速度，按模式和关键词过滤', (tester) async {
    const items = [
      DanmakuItem(
        timeMs: 100,
        text: '正常滚动',
        mode: DanmakuMode.scroll,
        color: 0xffffff,
      ),
      DanmakuItem(
        timeMs: 200,
        text: '顶部保留',
        mode: DanmakuMode.top,
        color: 0xffffff,
      ),
      DanmakuItem(
        timeMs: 300,
        text: '底部隐藏',
        mode: DanmakuMode.bottom,
        color: 0xffffff,
      ),
      DanmakuItem(
        timeMs: 400,
        text: 'SPOILER 在此',
        mode: DanmakuMode.scroll,
        color: 0xffffff,
      ),
    ];
    const style = DanmakuStyle(
      followVideoSpeed: true,
      showBottom: false,
      blockedWords: ['spoiler'],
    );
    Future<void> draw(DanmakuStyle current, double speed) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DanmakuLayer(
              entries: items,
              positionMs: 450,
              style: current,
              playbackSpeed: speed,
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }

    ScrollDanmakuPainter scroll() => tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((paint) => paint.painter)
        .whereType<ScrollDanmakuPainter>()
        .single;
    StaticDanmakuPainter fixed() => tester
        .widgetList<CustomPaint>(find.byType(CustomPaint))
        .map((paint) => paint.painter)
        .whereType<StaticDanmakuPainter>()
        .single;

    await draw(style, 1);
    expect(scroll().durationInMilliseconds, 10000);
    expect(fixed().staticDurationInMilliseconds, 5000);
    expect(scroll().danmakuItems.map((item) => item.content.text), ['正常滚动']);
    expect(fixed().danmakuItems.map((item) => item.content.text), ['顶部保留']);

    await draw(style, 2);
    expect(scroll().durationInMilliseconds, 5000);
    expect(fixed().staticDurationInMilliseconds, 2500);

    await draw(style.copyWith(followVideoSpeed: false), 2);
    expect(scroll().durationInMilliseconds, 10000);
    expect(fixed().staticDurationInMilliseconds, 5000);
  });
}
