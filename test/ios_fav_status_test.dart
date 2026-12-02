import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/models.dart';
import 'package:kchan/store/local_store.dart';
import 'package:kchan/widgets/common.dart';
import 'package:kchan/widgets/ios_glass_icon_button.dart';

void main() {
  testWidgets(
    'the iOS follow status control updates and clears the collection',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final messenger = tester.binding.defaultBinaryMessenger;
      const available = MethodChannel('me.koyome.kchan/ios_tabs');
      messenger.setMockMethodCallHandler(available, (_) async => false);
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        messenger.setMockMethodCallHandler(available, null);
      });
      final subject = Subject.fromJson({'id': 67147, 'name': 'Fixture'});
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: FavStatusBar(
                subject: subject,
                compact: true,
                liquidGlass: true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(IosGlassIconButton), findsOneWidget);
      await tester.tap(find.text('未收藏'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('在看'));
      await tester.pumpAndSettle();
      expect(Store.favorites.statusOf(subject.id), FavStatus.doing);
      await tester.tap(find.text('在看'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消追番'));
      await tester.pumpAndSettle();
      expect(Store.favorites.statusOf(subject.id), FavStatus.none);
      expect(find.text('未收藏'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    },
  );
}
