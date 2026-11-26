import 'package:canvas_danmaku/scroll_danmaku_painter.dart';
import 'package:canvas_danmaku/static_danmaku_painter.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/danmaku_source.dart';
import 'package:kchan/pages/settings_page.dart';
import 'package:kchan/store/local_store.dart';
import 'package:kchan/widgets/danmaku_controls.dart';
import 'package:kchan/widgets/danmaku_layer.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('默认选中跟随倍速和顶部，选项和关键词按原键保存', () async {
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
    );
    expect(await first.setDanmakuBlockedWords(['剧透', 'Spoiler']), isTrue);

    final next = SettingsStore();
    addTearDown(next.dispose);
    await next.init();
    expect(next.danmakuFollowSpeed, isFalse);
    expect(next.danmakuShowTop, isFalse);
    expect(next.danmakuShowBottom, isTrue);
    expect(next.danmakuBlockedWords, ['剧透', 'Spoiler']);
  });

  testWidgets('添加关键词后反馈并清空输入，继续追加和逐条移除', (tester) async {
    SharedPreferences.setMockInitialValues({
      'danmaku_blocked_words': <String>['之前屏蔽'],
    });
    final settings = SettingsStore();
    addTearDown(settings.dispose);
    await tester.runAsync(settings.init);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: DanmakuControls(settings: settings),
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
    expect(settings.danmakuShowBottom, isTrue);
    expect(settings.danmakuShowTop, isFalse);
    expect(settings.danmakuFollowSpeed, isTrue);
    await tester.enterText(
      find.byType(TextField),
      '剧透， Spoiler; spoiler\n无关广告',
    );
    await tester.tap(find.text('添加'));
    await tester.pumpAndSettle();
    expect(settings.danmakuBlockedWords, ['之前屏蔽', '剧透', 'Spoiler', '无关广告']);
    expect(find.text('已添加并屏蔽 3 个关键词'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      isEmpty,
    );
    expect(tester.widgetList<InputChip>(find.byType(InputChip)), hasLength(4));

    await tester.enterText(find.byType(TextField), 'spoiler');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('这些关键词已在屏蔽列表中'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      isEmpty,
    );

    final chip = tester.widget<InputChip>(
      find.ancestor(of: find.text('剧透'), matching: find.byType(InputChip)),
    );
    chip.onDeleted!();
    await tester.pumpAndSettle();
    expect(find.text('已移除 1 个关键词'), findsOneWidget);
    expect(settings.danmakuBlockedWords, ['之前屏蔽', 'Spoiler', '无关广告']);

    final reloaded = SettingsStore();
    addTearDown(reloaded.dispose);
    await tester.runAsync(reloaded.init);
    expect(reloaded.danmakuBlockedWords, ['之前屏蔽', 'Spoiler', '无关广告']);
  });

  testWidgets(
    '安卓和 iOS 的设置弹幕分区都显示三个按钮和关键词输入',
    (tester) async {
      await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
      await tester.tap(find.text('弹幕'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(DanmakuControls), findsOneWidget);
      expect(find.text('跟随视频倍速'), findsOneWidget);
      expect(find.text('关键词屏蔽'), findsOneWidget);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );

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
