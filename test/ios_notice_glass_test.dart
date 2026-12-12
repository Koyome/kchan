import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/widgets/ios_glass_icon_button.dart';
import 'package:kchan/widgets/k_notice_dialog.dart';
import 'package:kchan/widgets/update_prompt.dart';
import 'package:kchan/api/update_service.dart';

void main() {
  testWidgets(
    'glass controls stay hidden during successive announcement and update dialogs',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final messenger = tester.binding.defaultBinaryMessenger;
      const availability = MethodChannel('me.koyome.kchan/ios_tabs');
      messenger.setMockMethodCallHandler(availability, (_) async => true);
      messenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        (_) async => null,
      );
      addTearDown(() {
        messenger.setMockMethodCallHandler(availability, null);
        messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
      });

      const glass = IosGlassIconButton(
        symbol: 'arrow.down.to.line',
        tooltip: '下载',
        icon: Icon(Icons.download_outlined),
        onPressed: noop,
      );
      await tester.pumpWidget(
        MaterialApp(
          navigatorObservers: [iosGlassRoutes],
          home: const Scaffold(body: Center(child: glass)),
        ),
      );
      await tester.pumpAndSettle();
      final glassViews = find.byType(UiKitView);
      expect(glassViews, findsOneWidget);
      final page = tester.element(find.byType(Scaffold));
      final notice = showKNotice(
        page,
        category: '公告',
        title: '公告测试',
        body: const Text('公告正文'),
        accept: '我知道了',
      );
      await tester.pump();
      expect(glassViews, findsNothing);
      await tester.pumpAndSettle();
      expect(glassViews, findsNothing);
      await tester.tap(find.text('我知道了'));
      await tester.pump();
      expect(await notice, isTrue);
      expect(glassViews, findsNothing);
      final update = showUpdatePrompt(
        page,
        const UpdateInfo(
          version: '2.3.5',
          tag: 'v2.3.5',
          assetName: '',
          assetUrl: '',
          size: 32000,
        ),
        current: '2.3.4',
      );
      await tester.pumpAndSettle();
      expect(glassViews, findsNothing);
      expect(find.text('前往官网'), findsOneWidget);
      await tester.tap(find.text('稍后'));
      await tester.pump(const Duration(milliseconds: 65));
      expect(await update, isFalse);
      expect(glassViews, findsNothing);
      await tester.pumpAndSettle();
      expect(glassViews, findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      debugDefaultTargetPlatformOverride = null;
    },
  );
}

void noop() {}
