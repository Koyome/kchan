import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kchan/api/account/account_api.dart';
import 'package:kchan/api/account/account_service.dart';
import 'package:kchan/pages/me_page.dart';
import 'package:kchan/widgets/account_level.dart';
import 'package:kchan/widgets/player_edge_fade.dart';

const sample = AccountActivity(
  level: 4,
  score: 126,
  registeredDays: 67,
  activeDays: 25,
  episodes: 39,
  floor: 110,
  next: 190,
);
const user = AccountUser(
  id: 'first',
  email: 'demo@example.org',
  name: '测试用户',
  avatarVer: 0,
  createdAt: 1,
  activity: sample,
);

void main() {
  test('旧资料兼容、等级缓存及延迟回包不能覆盖当前账号', () {
    final old = AccountUser.fromJson({...user.toJson()}..remove('activity'));
    expect(old.activity, isNull);
    expect(
      AccountUser.fromJson(user.toJson()).copyWith(name: '改名').activity!.score,
      126,
    );
    final account = Account.instance;
    final saved = account.user;
    final savedToken = account.token;
    addTearDown(() {
      account.user = saved;
      account.token = savedToken;
    });
    account.user = old;
    account.token = 'first-session';
    account.acceptActivity('other', 'first-session', sample);
    account.acceptActivity('first', 'stale-session', sample);
    expect(account.user!.activity, isNull);
    account.acceptActivity('first', 'first-session', sample);
    account.acceptActivity(
      'first',
      'first-session',
      AccountActivity.parse({...sample.toJson(), 'episodes': 2}),
    );
    expect(account.user!.activity!.episodes, 39);
    expect(AccountActivity.parse({...sample.toJson(), 'level': 11}), isNull);
    expect(
      AccountLevel.colorFor(1, false),
      isNot(AccountLevel.colorFor(10, false)),
    );
  });
  test('同步响应包含服务器等级，客户端不上传分数', () async {
    final api = AccountApi.instance;
    api.setTestClient(
      MockClient((req) async {
        expect(req.headers['authorization'], 'Bearer demo');
        expect(req.body, isNot(contains('activity')));
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'ok': true,
              'records': [],
              'accepted': 1,
              'activity': sample.toJson(),
            }),
          ),
          200,
        );
      }),
      base: kAccountBases.first,
    );
    addTearDown(() => api.setTestClient(null));
    final result = await api.pull('demo');
    expect(result.activity!.activeDays, 25);
    AccountActivity? received;
    final count = await api.push('demo', [
      const SyncRecord(kind: 'history', key: '42:1.00', payload: '{}', updatedAt: 1),
    ], onActivity: (v) => received = v);
    expect(count, 1);
    expect(received?.score, 126);
  });
  test('画面比例和竖屏黑边不叠加左右渐变', () {
    expect(
      PlayerEdgeFade.measure(const Size(900, 360), 16 / 9, 16 / 9),
      closeTo(130, .001),
    );
    expect(PlayerEdgeFade.measure(const Size(640, 360), 16 / 9, 16 / 9), 0);
    expect(PlayerEdgeFade.measure(const Size(360, 800), 16 / 9, 16 / 9), 0);
    expect(
      PlayerEdgeFade.measure(const Size(900, 360), 16 / 9, 4 / 3),
      closeTo(210, .001),
    );
  });
  testWidgets('顶部头像唤出侧栏，窄屏和横屏均能访问原有功能并关闭', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    for (final sz in [
      const Size(320, 660),
      const Size(844, 360),
      const Size(1200, 800),
    ]) {
      tester.view.physicalSize = sz;
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: MyAccountButton())),
      );
      await tester.tap(find.byTooltip('我的'));
      await tester.pumpAndSettle();
      final drawer = tester.getRect(find.byType(Drawer));
      expect(drawer.left, 0);
      expect(drawer.width, lessThan(sz.width));
      for (final name in ['登录', '注册', '追番', '历史记录', '离线下载', '观看足迹', '设置']) {
        if (find.text(name).hitTestable().evaluate().isEmpty) {
          await tester.scrollUntilVisible(find.text(name), 75, maxScrolls: 12);
          await tester.pumpAndSettle();
        }
        expect(find.text(name).hitTestable(), findsOneWidget);
      }
      await tester.tapAt(Offset(sz.width - 4, sz.height / 2));
      await tester.pumpAndSettle();
      expect(find.byType(Drawer), findsNothing);
      expect(tester.takeException(), isNull);
    }
  });
  testWidgets('等级详情展示三个指标和下一等级，站长固定最高等级', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: AccountLevel(user: user)),
      ),
    );
    expect(find.text('Lv.4'), findsOneWidget);
    expect(find.textContaining('64 分升级'), findsOneWidget);
    await tester.tap(find.text('Lv.4'));
    await tester.pumpAndSettle();
    for (final text in ['注册时长', '登录活跃', '有效观看', '67 天', '25 天', '39 集']) {
      expect(find.text(text), findsOneWidget);
    }
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AccountLevel(user: user.copyWith(badge: 'owner')),
        ),
      ),
    );
    expect(find.text('Lv.10'), findsOneWidget);
    expect(find.text('已达最高等级'), findsOneWidget);
  });
}
