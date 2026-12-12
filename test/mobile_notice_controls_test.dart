import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/update_service.dart';
import 'package:kchan/models.dart';
import 'package:kchan/pages/player_page.dart';
import 'package:kchan/theme.dart';
import 'package:kchan/widgets/announcement.dart';
import 'package:kchan/widgets/k_notice_dialog.dart';
import 'package:kchan/widgets/remote_announcement.dart';
import 'package:kchan/widgets/update_prompt.dart';

void main() {
  const mobile = TargetPlatformVariant({
    TargetPlatform.android,
    TargetPlatform.iOS,
  });
  const sample = UpdateInfo(
    version: '2.3.5',
    tag: 'v2.3.5',
    assetName: 'test',
    assetUrl: '',
    size: 40 * 1048576,
  );

  test('selects only the current mobile platform and stable versions', () {
    final releases = [
      {
        'assets': [
          {'name': 'Kchan-Android-v2.3.4-b71-universal.apk'},
          {'name': 'Kchan-Android-v2.3.4-b71-arm64-v8a.apk'},
          {'name': 'Kchan-iOS-v2.3.4-b81_no_sign.ipa'},
          {'name': 'Kchan-Windows-v2.3.6.zip'},
        ],
      },
      {
        'prerelease': true,
        'assets': [
          {'name': 'Kchan-iOS-v2.3.9-b9_no_sign.ipa'},
        ],
      },
      {
        'draft': true,
        'assets': [
          {'name': 'Kchan-Android-v2.3.9.apk'},
        ],
      },
    ];
    UpdateInfo? get(bool ios, String current) => UpdateService.selectRelease(
      releases,
      current: current,
      ios: ios,
      windows: false,
    );
    expect(get(true, '2.3.3')?.assetName, endsWith('b81_no_sign.ipa'));
    expect(get(false, '2.3.3')?.assetName, endsWith('b71-universal.apk'));
    expect(get(true, '2.3.4'), isNull);
    expect(get(false, '2.3.4'), isNull);
    expect(
      SplashAnnouncement.fromJson({
        'title': '公告',
        'image': 'https://sample.test/ann.png',
      })?.hasContent,
      isTrue,
    );
    expect(SplashAnnouncement.fromJson({'title': '公告'}), isNull);
  });

  testWidgets('update action and dismissal return the correct result', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 560);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(theme: K.light(), home: const Scaffold()),
    );
    final ctx = tester.element(find.byType(Scaffold));
    Future<bool> open() => showUpdatePrompt(ctx, sample, current: '2.3.4');
    var result = open();
    await tester.pumpAndSettle();
    final accept = useIosPresentation ? '前往官网' : '下载并安装';
    expect(find.text('v2.3.4'), findsOneWidget);
    expect(find.text('v2.3.5'), findsOneWidget);
    expect(find.textContaining('40.0 MB'), findsOneWidget);
    expect(find.text(accept), findsOneWidget);
    await tester.tap(find.text('稍后'));
    await tester.pumpAndSettle();
    expect(await result, isFalse);
    result = open();
    await tester.pumpAndSettle();
    await tester.tap(find.text(accept));
    await tester.pumpAndSettle();
    expect(await result, isTrue);
    expect(tester.takeException(), isNull);
  }, variant: mobile);

  testWidgets('long announcements scroll above anchored actions in landscape', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(568, 300);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      MaterialApp(
        theme: K.dark(),
        builder: (ctx, child) => MediaQuery(
          data: MediaQuery.of(
            ctx,
          ).copyWith(textScaler: const TextScaler.linear(1.65)),
          child: child!,
        ),
        home: const Scaffold(),
      ),
    );
    final result = showKNotice(
      tester.element(find.byType(Scaffold)),
      category: '公告',
      title: '标题很长' * 18,
      body: AnnouncementContent(imageUrl: '', body: '很长的公告正文。' * 80),
      accept: '我知道了',
    );
    await tester.pumpAndSettle();
    final button = find.text('我知道了');
    final before = tester.getRect(button);
    await tester.drag(
      find.byType(SingleChildScrollView),
      const Offset(0, -200),
    );
    await tester.pumpAndSettle();
    expect(tester.getRect(button), before);
    await tester.tapAt(const Offset(6, 6));
    await tester.pumpAndSettle();
    expect(await result, isFalse);
    expect(tester.takeException(), isNull);
  }, variant: mobile);

  for (final portrait in [false, true]) {
    testWidgets(
      'danmaku is bottom left and reload is top right (portrait $portrait)',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        final size = portrait ? const Size(390, 844) : const Size(844, 390);
        tester.view.physicalSize = size;
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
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
        final danmaku = tester.getCenter(
          find.byTooltip(RegExp(r'^(打开|关闭)?弹幕$')),
        );
        final reload = tester.getCenter(find.byTooltip('重新解析本集'));
        expect(danmaku.dx, lessThan(size.width / 2));
        expect(reload.dx, greaterThan(size.width / 2));
        expect(danmaku.dy, greaterThan(reload.dy));
        expect(find.text('HLS'), findsNothing);
        expect(tester.takeException(), isNull);
      },
      variant: mobile,
    );
  }
}
