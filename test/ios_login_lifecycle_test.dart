import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kchan/api/account/account_api.dart';
import 'package:kchan/pages/account/login_page.dart';
import 'package:kchan/pages/me_page.dart';
import 'package:kchan/widgets/optical_glass_backdrop.dart';

void main() {
  testWidgets('iOS 快速切换后保留输入，玻璃效果随页面退出，键盘弹出时返回也不会多退一层', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(375, 812);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);
    final api = AccountApi.instance;
    api.setTestClient(
      MockClient((_) async => http.Response('kchan-account', 200)),
      base: kAccountBases.first,
    );
    addTearDown(() => api.setTestClient(null));
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: MyAccountButton())),
    );
    await tester.tap(find.byTooltip('我的'));
    await tester.pumpAndSettle();
    Future<void> tick([int ms = 350]) async {
      await tester.pump();
      await tester.pump(Duration(milliseconds: ms));
      await tester.pump();
    }

    for (final registerFirst in [false, true]) {
      await tester.tap(find.text(registerFirst ? '注册' : '登录'));
      await tick(520);
      expect(find.byType(OpticalGlassBackdrop), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(LoginPage),
          matching: find.byType(BackdropFilter),
        ),
        findsNothing,
      );
      Finder tab(String label) => find
          .descendant(
            of: find.byType(AnimatedDefaultTextStyle),
            matching: find.text(label),
          )
          .first;
      if (registerFirst) {
        await tester.tap(tab('登录'));
        await tick();
      }
      await tester.enterText(find.byType(TextField).first, '1234567');
      await tester.enterText(find.byType(TextField).at(1), 'example-001');
      final indicator = find.byKey(const ValueKey('login-selection'));
      final x = tester.getCenter(indicator).dx;
      await tester.tap(tab('注册新账号'));
      await tick(100);
      expect(tester.getCenter(indicator).dx, greaterThan(x));
      await tester.tap(tab('登录'));
      await tick(40);
      await tester.tap(tab('注册新账号'));
      await tick();
      expect(find.byType(TextField), findsNWidgets(3));
      expect(find.byKey(const ValueKey('login-selection')), findsOneWidget);
      await tester.enterText(find.byType(TextField).last, '昵称');
      await tester.tap(tab('登录'));
      await tick();
      expect(find.byType(TextField), findsNWidgets(2));
      expect(
        tester.widget<TextField>(find.byType(TextField).first).controller!.text,
        '1234567',
      );
      expect(
        tester.widget<TextField>(find.byType(TextField).last).controller!.text,
        'example-001',
      );
      tester.view.viewInsets = const FakeViewPadding(bottom: 290);
      await tick();
      if (registerFirst) {
        await tester.binding.handlePopRoute();
      } else {
        await tester.tap(find.byTooltip('返回'));
      }
      tester.view.resetViewInsets();
      await tick(600);
      expect(find.byType(LoginPage, skipOffstage: false), findsNothing);
      expect(
        find.byType(OpticalGlassBackdrop, skipOffstage: false),
        findsNothing,
      );
      expect(find.byType(Drawer), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
    await tester.pumpAndSettle();
    expect(tester.binding.transientCallbackCount, 0);
  }, variant: const TargetPlatformVariant({TargetPlatform.iOS}));
}
