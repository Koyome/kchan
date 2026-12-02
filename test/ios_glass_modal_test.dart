import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/widgets/ios_glass_icon_button.dart';

void main() {
  testWidgets(
    'glass views wait for the active sheet and its closing animation',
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

      const animation = AnimationStyle(
        duration: Duration(milliseconds: 250),
        reverseDuration: Duration(milliseconds: 250),
      );
      const glass = IosGlassIconButton(
        symbol: 'arrow.down.to.line',
        tooltip: '下载',
        icon: Icon(Icons.download_outlined),
        onPressed: noop,
      );
      late BuildContext lineSheet;
      late BuildContext downloadSheet;
      await tester.pumpWidget(
        MaterialApp(
          navigatorObservers: [iosGlassRoutes],
          home: Scaffold(
            body: Builder(
              builder: (context) => Column(
                children: [
                  glass,
                  const IosGlassIconButton(
                    symbol: 'arrow.left.arrow.right',
                    tooltip: '切换线路',
                    caption: '线路1',
                    icon: Icon(Icons.swap_horiz),
                    onPressed: noop,
                  ),
                  TextButton(
                    onPressed: () {
                      showModalBottomSheet<void>(
                        context: context,
                        sheetAnimationStyle: animation,
                        builder: (context) {
                          lineSheet = context;
                          return Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              glass,
                              TextButton(
                                onPressed: () {
                                  showModalBottomSheet<void>(
                                    context: context,
                                    sheetAnimationStyle: animation,
                                    builder: (context) {
                                      downloadSheet = context;
                                      return const SizedBox(height: 280);
                                    },
                                  );
                                },
                                child: const Text('选集下载'),
                              ),
                            ],
                          );
                        },
                      );
                    },
                    child: const Text('线路面板'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final glassViews = find.byType(UiKitView);
      expect(glassViews, findsNWidgets(2));

      await tester.tap(find.text('线路面板'));
      await tester.pump();
      expect(glassViews, findsNothing);
      await tester.pumpAndSettle();
      expect(glassViews, findsOneWidget);

      await tester.tap(find.text('选集下载'));
      await tester.pumpAndSettle();
      expect(glassViews, findsNothing);
      Navigator.of(downloadSheet).pop();
      await tester.pump(const Duration(milliseconds: 100));
      expect(glassViews, findsNothing);
      await tester.pumpAndSettle();
      expect(glassViews, findsOneWidget);

      Navigator.of(lineSheet).pop();
      await tester.pump(const Duration(milliseconds: 100));
      expect(glassViews, findsNothing);
      await tester.pumpAndSettle();
      expect(glassViews, findsNWidgets(2));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    debugDefaultTargetPlatformOverride = null;
    },
  );
}

void noop() {}
