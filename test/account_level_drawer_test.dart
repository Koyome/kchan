import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kchan/api/account/account_api.dart';
import 'package:kchan/api/account/account_service.dart';
import 'package:kchan/pages/me_page.dart';
import 'package:kchan/widgets/account_level.dart';
import 'package:kchan/widgets/owner_badge.dart';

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
      const SyncRecord(
        kind: 'history',
        key: '42:1.00',
        payload: '{}',
        updatedAt: 1,
      ),
    ], onActivity: (v) => received = v);
    expect(count, 1);
    expect(received?.score, 126);
  });
  testWidgets('我的恢复原有卡片布局，横屏可滚动访问全部入口', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    for (final sz in [
      const Size(320, 660),
      const Size(844, 360),
      const Size(1200, 800),
    ]) {
      tester.view.physicalSize = sz;
      await tester.pumpWidget(const MaterialApp(home: MePage()));
      expect(
        tester.getTopLeft(find.text('追番')).dy,
        tester.getTopLeft(find.text('历史记录')).dy,
      );
      expect(find.byType(Drawer), findsNothing);
      for (final name in [
        '登录',
        '注册',
        '追番',
        '历史记录',
        '离线下载',
        '观看足迹',
        '设置',
        'Bangumi 账号',
        '更新公告',
      ]) {
        if (find.text(name).hitTestable().evaluate().isEmpty) {
          await tester.scrollUntilVisible(find.text(name), 75, maxScrolls: 12);
          await tester.pumpAndSettle();
        }
        expect(find.text(name).hitTestable(), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
  testWidgets('窄屏长昵称保留认证和等级，不再显示说明', (tester) async {
    final account = Account.instance;
    final saved = account.user;
    final savedToken = account.token;
    addTearDown(() {
      account.user = saved;
      account.token = savedToken;
    });
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    account.token = 'test';
    for (final owner in [true, false]) {
      account.user = user.copyWith(
        name: '特别长的昵称不应遮挡账号等级',
        badge: owner ? 'owner' : '',
      );
      await tester.pumpWidget(MaterialApp(home: MePage(key: ValueKey(owner))));
      final level = find.text(owner ? 'Lv.10' : 'Lv.4');
      expect(level, findsOneWidget);
      if (owner) {
        final badge = tester.getRect(find.byType(UserBadge));
        expect(tester.getRect(level).left, greaterThan(badge.right));
        expect(tester.getRect(level).center.dy, closeTo(badge.center.dy, 1));
      }
      expect(find.textContaining('同一账号'), findsNothing);
      expect(find.text('已达最高等级'), findsNothing);
      expect(tester.takeException(), isNull);
    }
  });
}
