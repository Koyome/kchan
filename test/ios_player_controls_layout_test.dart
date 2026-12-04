import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/models.dart';
import 'package:kchan/pages/player_page.dart';
import 'package:kchan/widgets/player_timeline.dart';

void main() {
  testWidgets(
    'iPhone fullscreen controls follow the canvas with a Home indicator inset',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(844, 390);
      tester.view.padding = const FakeViewPadding(
        left: 44,
        right: 44,
        bottom: 21,
      );
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetPadding);

      await tester.pumpWidget(
        MaterialApp(
          home: PlayerPage(
            subject: Subject.fromJson({'id': 1, 'name': '测试番剧'}),
            episodeTitle: '测试剧集',
            episodeSort: 1,
            startPositionMs: 12000,
            startDurationMs: 60000,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('重试'), findsOneWidget);
      expect(find.text('加载其他线路'), findsOneWidget);
      final timelineFinder = find.byType(PlayerTimeline);
      final timeline = tester.getRect(timelineFinder);
      final footer = find
          .ancestor(
            of: timelineFinder,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is Container &&
                  widget.decoration is BoxDecoration &&
                  (widget.decoration as BoxDecoration).gradient != null,
            ),
          )
          .first;
      final lock = tester.getRect(
        find.byWidgetPredicate(
          (widget) => widget is IconButton && widget.tooltip == '锁定',
        ),
      );
      expect(timeline.left, 56);
      expect(timeline.right, 788);
      expect(tester.getRect(footer).bottom, 390);
      expect(timeline.bottom, lessThanOrEqualTo(lock.top));
      expect(lock.bottom, inInclusiveRange(364, 369));
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'portrait episode selection keeps the playback controls inside the video',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      tester.view.padding = const FakeViewPadding(top: 59, bottom: 34);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetPadding);

      await tester.pumpWidget(
        MaterialApp(
          home: PlayerPage(
            subject: Subject.fromJson({'id': 1, 'name': '测试番剧'}),
            episodeTitle: '测试剧集',
            episodeSort: 1,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byTooltip('返回'), findsOneWidget);
      expect(find.byTooltip('弹幕'), findsOneWidget);
      final timeline = tester.getRect(find.byType(PlayerTimeline));
      final fullScreen = tester.getRect(find.byTooltip('全屏'));
      expect(timeline.bottom, lessThan(fullScreen.top));
      expect(fullScreen.bottom, lessThan(390 * 9 / 16));
      expect(tester.getTopLeft(find.text('选集')).dy, greaterThan(390 * 9 / 16));
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({TargetPlatform.iOS}),
  );
}
