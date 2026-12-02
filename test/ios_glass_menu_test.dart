import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/models.dart';
import 'package:kchan/store/local_store.dart';
import 'package:kchan/widgets/common.dart';
import 'package:kchan/widgets/ios_glass_icon_button.dart';

void main() {
  testWidgets('the native follow menu owns every status option', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final messenger = tester.binding.defaultBinaryMessenger;
    const availability = MethodChannel('me.koyome.kchan/ios_tabs');
    const viewType = 'me.koyome.kchan/ios_glass_button';
    var menuViewId = 5000;
    messenger.setMockMethodCallHandler(availability, (_) async => true);
    messenger.setMockMethodCallHandler(
      SystemChannels.platform_views,
      (_) async => null,
    );
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(availability, null);
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
    });

    List<Map> options() {
      final view = tester.widget<UiKitView>(find.byType(UiKitView));
      final parameters = view.creationParams as Map;
      return (parameters['menu'] as List).cast<Map>();
    }

    Future<void> select(FavStatus status) async {
      final view = tester.widget<UiKitView>(find.byType(UiKitView));
      view.onPlatformViewCreated!(++menuViewId);
      await messenger.handlePlatformMessage(
        '$viewType/$menuViewId',
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('selectMenu', status.code),
        ),
        (_) {},
      );
      await tester.pumpAndSettle();
    }

    final subject = Subject.fromJson({'id': 68148, 'name': 'Fixture'});
    await tester.pumpWidget(
      MaterialApp(
        navigatorObservers: [iosGlassRoutes],
        home: Scaffold(
          body: FavStatusBar(
            subject: subject,
            compact: true,
            liquidGlass: true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(options().map((option) => option['title']), [
      '在看',
      '想看',
      '看过',
      '搁置',
      '抛弃',
    ]);
    await select(FavStatus.doing);
    expect(Store.favorites.statusOf(subject.id), FavStatus.doing);
    expect(options().first['selected'], true);
    expect(options().last['title'], '取消追番');
    await select(FavStatus.none);
    expect(Store.favorites.statusOf(subject.id), FavStatus.none);
    expect(options(), hasLength(5));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    debugDefaultTargetPlatformOverride = null;
  });
}
