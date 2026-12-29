import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/main.dart';
import 'package:kchan/store/local_store.dart';
import 'package:kchan/widgets/announcement.dart';
import 'package:kchan/theme.dart';

void main() {
  const type = 'me.koyome.kchan/ios_tabs';
  const availability = MethodChannel(type);

  testWidgets(
    'iOS glass tabs respect insets and restore the selected tab after the keyboard',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      int? barId;
      final updateChannels = <MethodChannel>[];
      Map<Object?, Object?>? appearance;
      messenger.setMockMethodCallHandler(availability, (_) async => true);
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
        call,
      ) async {
        final args = call.arguments;
        if (call.method == 'create' &&
            args is Map &&
            args['viewType'] == type) {
          barId = args['id'] as int;
          final updates = MethodChannel('$type/$barId');
          updateChannels.add(updates);
          messenger.setMockMethodCallHandler(updates, (call) async {
            appearance = call.arguments as Map<Object?, Object?>;
            return null;
          });
        }
        return null;
      });
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(393, 852);
      tester.view.viewPadding = const FakeViewPadding(bottom: 34);
      addTearDown(() {
        messenger.setMockMethodCallHandler(availability, null);
        messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
        for (final channel in updateChannels) {
          messenger.setMockMethodCallHandler(channel, null);
        }
        tester.view.resetDevicePixelRatio();
        tester.view.resetPhysicalSize();
        tester.view.resetViewPadding();
        tester.view.resetViewInsets();
      });

      final previousVersion = Store.settings.lastInstalledVersion;
      Store.settings.lastInstalledVersion = kAppVersionNumber;
      addTearDown(() => Store.settings.lastInstalledVersion = previousVersion);
      const splash = SplashAnnouncement.builtin;
      await Store.settings.setSplashOverrideJson(jsonEncode(splash.toJson()));
      await Store.settings.setSplashSeenId(splash.id);
      final now = DateTime.now().millisecondsSinceEpoch;
      await Store.settings.setAnnouncementClosedAtMs(now);
      await Store.settings.setUpdatePromptAtMs(now);

      final tabs = find.byWidgetPredicate(
        (widget) => widget is UiKitView && widget.viewType == type,
      );
      final pages = find.byWidgetPredicate(
        (widget) => widget is IndexedStack && widget.children.length == 4,
      );
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(navigatorKey: nav, home: const RootShell()),
      );
      await tester.pump();
      expect(tabs, findsOneWidget);
      expect(find.byType(NavigationBar), findsNothing);
      expect(tester.getRect(tabs), const Rect.fromLTRB(0, 726, 393, 834));
      expect(tester.getRect(pages).bottom, tester.getRect(tabs).top);
      await messenger.handlePlatformMessage(
        '$type/$barId',
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('select', 3),
        ),
        (_) {},
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(tester.widget<IndexedStack>(pages).index, 3);
      expect(find.text('追番'), findsOneWidget);
      expect(tabs, findsOneWidget);
      final firstBarId = barId;
      expect(firstBarId, isNotNull);

      await messenger.handlePlatformMessage(
        '$type/$barId',
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('select', 2),
        ),
        (_) {},
      );
      await tester.pump();
      expect(tester.widget<IndexedStack>(pages).index, 2);
      expect(appearance?['index'], 2);

      tester.view.viewInsets = const FakeViewPadding(bottom: 319);
      await tester.pump();
      expect(tabs, findsNothing);
      expect(tester.widget<IndexedStack>(pages).index, 2);
      tester.view.resetViewInsets();
      await tester.pump();
      await tester.pump();
      expect(tabs, findsOneWidget);
      expect(barId, isNot(firstBarId));
      expect(
        (tester.widget<UiKitView>(tabs).creationParams as Map)['index'],
        2,
      );

      nav.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: Text('详情')),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(tabs, findsNothing);
      nav.currentState!.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(tabs, findsOneWidget);
      expect(tester.widget<IndexedStack>(pages).index, 2);

      expect(tester.takeException(), isNull);
      tester.view.physicalSize = const Size(844, 390);
      tester.view.viewPadding = const FakeViewPadding(
        left: 44,
        right: 44,
        bottom: 21,
      );
      await tester.pump();
      expect(tester.getRect(tabs), const Rect.fromLTRB(44, 277, 800, 385));
      expect(tester.getRect(pages).bottom, tester.getRect(tabs).top);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 15));
    },
    variant: const TargetPlatformVariant({TargetPlatform.iOS}),
  );
}
