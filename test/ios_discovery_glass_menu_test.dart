import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/bangumi_api.dart';
import 'package:kchan/models.dart';
import 'package:kchan/pages/home_page.dart';
import 'package:kchan/pages/popular_page.dart';
import 'package:kchan/store/local_store.dart';
import 'package:kchan/widgets/announcement.dart';
import 'package:kchan/widgets/ios_glass_icon_button.dart';

class _CalendarApi extends BangumiApi {
  String? tag;
  DateTime? archive;
  int currentLoads = 0;

  @override
  Future<List<Subject>> trends({int limit = 24, int offset = 0}) async => [];

  @override
  Future<List<Subject>> byTag(
    String tag, {
    int limit = 24,
    int offset = 0,
  }) async {
    this.tag = tag;
    return [];
  }

  @override
  Future<void> loadAirTimes({bool force = false}) async {}

  @override
  Future<List<CalendarDay>> calendarFast({bool force = false}) async {
    currentLoads++;
    return [];
  }

  @override
  Future<List<CalendarDay>> archivedCalendar(
    DateTime date, {
    bool force = false,
  }) async {
    archive = date;
    return [];
  }
}

void main() {
  testWidgets('discovery glass menus select a tag and any available season', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final messenger = tester.binding.defaultBinaryMessenger;
    const availability = MethodChannel('me.koyome.kchan/ios_tabs');
    const button = 'me.koyome.kchan/ios_glass_button';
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
    final splash = SplashAnnouncement.builtin;
    await Store.settings.setSplashOverrideJson(jsonEncode(splash.toJson()));
    await Store.settings.setSplashSeenId(splash.id);
    await Store.settings.setAnnouncementClosedAtMs(
      DateTime.now().millisecondsSinceEpoch,
    );
    await Store.settings.setUpdatePromptAtMs(
      DateTime.now().millisecondsSinceEpoch,
    );

    UiKitView view() => tester.widget<UiKitView>(find.byType(UiKitView));
    List<Map> menu() =>
        ((view().creationParams as Map)['menu'] as List).cast<Map>();
    var viewId = 6000;
    Future<void> select(Map row) async {
      view().onPlatformViewCreated!(++viewId);
      await messenger.handlePlatformMessage(
        '$button/$viewId',
        const StandardMethodCodec().encodeMethodCall(
          MethodCall('selectMenu', row['id']),
        ),
        (_) {},
      );
      await tester.pumpAndSettle();
    }

    final api = _CalendarApi();
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        navigatorObservers: [iosGlassRoutes],
        home: PopularPage(api: api),
      ),
    );
    await tester.pumpAndSettle();
    expect(menu().first['title'], '热门番组');
    expect(menu().first['selected'], true);
    expect(menu(), hasLength(kDefaultAnimeTags.length + 1));
    await select(menu().singleWhere((item) => item['title'] == '校园'));
    expect(api.tag, '校园');
    expect(
      menu().singleWhere((item) => item['title'] == '校园')['selected'],
      true,
    );

    navigator.currentState!.push(
      MaterialPageRoute<void>(builder: (_) => HomePage(api: api)),
    );
    await tester.pumpAndSettle();
    final now = DateTime.now();
    expect(menu().first['title'], '${now.year} 年');
    expect(menu().first['children'], hasLength((now.month - 1) ~/ 3 + 1));
    expect(menu().last['title'], '2001 年');

    final archivedYear = now.year - 1;
    final year = menu().singleWhere(
      (item) => item['title'] == '$archivedYear 年',
    );
    final winter = (year['children'] as List).cast<Map>().first;
    await select(winter);
    expect(api.archive, DateTime(archivedYear, 1));
    expect((view().creationParams as Map)['caption'], '${archivedYear}年冬季');
    expect(menu().first['title'], '回到本季');
    await select(menu().first);
    expect(api.currentLoads, 2);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    debugDefaultTargetPlatformOverride = null;
  });
}
