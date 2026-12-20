import 'dart:convert';
import 'dart:io';

import 'package:canvas_danmaku/scroll_danmaku_painter.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kchan/api/account/account_api.dart';
import 'package:kchan/api/account/account_service.dart';
import 'package:kchan/api/account/sync_engine.dart';
import 'package:kchan/api/danmaku_source.dart';
import 'package:kchan/api/update_service.dart';
import 'package:kchan/models.dart';
import 'package:kchan/store/local_store.dart';
import 'package:kchan/theme.dart';
import 'package:kchan/widgets/danmaku_layer.dart';
import 'package:kchan/widgets/snowfall_overlay.dart';
import 'package:shared_preferences/shared_preferences.dart';

Subject _subject(int id, String name) => Subject(
      id: id,
      name: name,
      nameCn: name,
      eps: 12,
      totalEpisodes: 12,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('存储与版本号边界修复', () {
    test('SettingsStore 未调用 load() 时写入不抛 LateInitializationError', () async {
      final settings = SettingsStore();
      await settings.setImageProxy(0, '');
      await settings.setApiBases(const ['https://api.bgm.tv']);
      expect(settings.imageProxyMode, 0);
    });

    test('HistoryStore.touchPosition 内容未变化时不重复通知监听者', () async {
      final tmp = Directory.systemTemp.createTempSync('kchan_hist_noop');
      addTearDown(() {
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });
      final history = HistoryStore();
      await history.init(tmp);
      final s = _subject(101, '测试番');
      history.push(HistoryEntry(
        subject: s,
        epId: 1,
        epSort: 1,
        watchedAt: 1000,
        positionMs: 12000,
        durationMs: 60000,
      ));
      var ticks = 0;
      history.addListener(() => ticks++);

      history.touchPosition(101, 1, 12000, 60000, touchTime: true);
      expect(ticks, 0);

      history.touchPosition(101, 1, 15000, 60000, touchTime: true);
      expect(ticks, 1);
    });

    test('UpdateService.compare 正确剥离 +build 与 -pre 后缀', () {
      expect(UpdateService.compare('2.1.12', '2.1.11+29'), greaterThan(0));
      expect(UpdateService.compare('2.3.6', '2.3.6+82'), 0);
      expect(UpdateService.compare('v2.3.7-rc1', '2.3.6+51'), greaterThan(0));
      expect(UpdateService.compare('2.3.6+93', '2.3.7'), lessThan(0));
    });
  });

  group('账号网络异常与同步引擎防护', () {
    test('AccountException 区分会话失效(401)与旧密码错误(403)', () {
      const invalidCred = AccountException('INVALID_CREDENTIALS', '旧密码不对', 403);
      const expired = AccountException('UNAUTHORIZED', '登录已过期', 401);
      expect(invalidCred.isUnauthorized, isFalse);
      expect(expired.isUnauthorized, isTrue);
    });

    test('AccountApi 全部节点返回 502 时归类为 NETWORK 并清空当前通道', () async {
      final mock = MockClient((_) async => http.Response('Bad Gateway', 502));
      AccountApi.instance.setTestClient(mock, base: 'https://account.kchan.top');
      addTearDown(() => AccountApi.instance.setTestClient(null));

      await expectLater(
        () => AccountApi.instance.login(email: '13800138000', password: 'password123'),
        throwsA(
          isA<AccountException>()
              .having((e) => e.isNetwork, 'isNetwork', isTrue),
        ),
      );
      expect(AccountApi.instance.activeHost.value, isNull);
    });

    test('清空本机数据不向云端推删除墓碑，且过期墓碑不引发并发修改或误删重加条目', () async {
      final tmp = Directory.systemTemp.createTempSync('kchan_sync_guard');
      addTearDown(() async {
        SyncEngine.instance.detach();
        await Account.instance.logout();
        AccountApi.instance.setTestClient(null);
        try {
          tmp.deleteSync(recursive: true);
        } catch (_) {}
      });

      final now = DateTime.now().millisecondsSinceEpoch;
      final expiredAt = now - const Duration(days: 120).inMilliseconds;
      final oldTombAt = now - 60000;
      final reAddedAt = now - 1000;

      // 预置两个本地墓碑：1 条已过期（>90天），1 条早于本地重加时间
      SharedPreferences.setMockInitialValues({
        'kchan_sync_tomb_u-guard-1': jsonEncode({
          'fav:888': expiredAt,
          'fav:999': oldTombAt,
        }),
      });

      await Store.favorites.init(tmp);
      await Store.progress.init(tmp);
      await Store.history.init(tmp);
      await Store.followUpdates.init(tmp);
      await Store.adRemovals.init(tmp);

      // 本地先存在一条「离线删过又重新收藏」的条目（时间戳晚于墓碑）
      Store.favorites.batch(() {
        Store.favorites.applyRemote(
          999,
          FavEntry(subject: _subject(999, '重加番'), status: FavStatus.doing, updatedAt: reAddedAt),
        );
      });

      final pushedRecords = <Map<String, dynamic>>[];
      final fav777 = FavEntry(
        subject: _subject(777, '云端番'),
        status: FavStatus.wish,
        updatedAt: now - 5000,
      );
      final mock = MockClient((req) async {
        if (req.url.path == '/auth/login') {
          return http.Response(
            jsonEncode({
              'ok': true,
              'token': 'tok_guard',
              'expiresAt': now + const Duration(days: 30).inMilliseconds,
              'user': {
                'id': 'u-guard-1',
                'email': '13800138000',
                'name': '守护测试',
                'avatarVer': 0,
                'createdAt': 1000,
              },
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        if (req.url.path == '/sync/pull') {
          return http.Response(
            jsonEncode({
              'ok': true,
              'records': [
                {
                  'kind': 'fav',
                  'key': '777',
                  'payload': jsonEncode(fav777.toJson()),
                  'updatedAt': fav777.updatedAt,
                  'deleted': false,
                  'srvRev': 1,
                },
              ],
              'cursor': 1,
              'hasMore': false,
              'now': now,
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        if (req.url.path == '/sync/push') {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          for (final r in (body['records'] as List).cast<Map<String, dynamic>>()) {
            pushedRecords.add(r);
          }
          return http.Response(
            jsonEncode({'ok': true, 'accepted': (body['records'] as List).length, 'cursor': 2}),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response('{"ok":true}', 200);
      });

      AccountApi.instance.setTestClient(mock, base: 'https://account.kchan.top');
      await Account.instance.login('13800138000', 'password123');
      await SyncEngine.instance.attach(waitForSync: true);

      // 1) 过期墓碑正常清理不抛 ConcurrentModificationError，重加条目 999 保留，云端 777 拉入
      expect(Store.favorites.map.containsKey(999), isTrue);
      expect(Store.favorites.map.containsKey(777), isTrue);

      // 2) 清空本机数据：记录清空前的推送数，清空后不应推任何 deleted=true 记录
      pushedRecords.clear();
      await Store.clearAllUserData();
      expect(Store.favorites.map, isEmpty);

      // 等待超过 1.2s 防抖窗口，确认不会触发向云端推送删除墓碑
      await Future<void>.delayed(const Duration(milliseconds: 1400));
      expect(
        pushedRecords.where((r) => r['deleted'] == true),
        isEmpty,
      );
    });
  });

  group('飘雪恢复与弹幕暂停队列', () {
    testWidgets('SnowfallOverlay 暂停恢复后立刻继续回调 onDriftChanged', (tester) async {
      final sim = SnowfallSimulation(flakeCount: 18, seed: 11);
      var driftCalls = 0;

      Widget host({required bool active}) => MaterialApp(
            theme: K.dark(),
            home: Scaffold(
              body: SnowfallOverlay(
                enabled: true,
                active: active,
                simulation: sim,
                onDriftChanged: (_) => driftCalls++,
              ),
            ),
          );

      await tester.pumpWidget(host(active: true));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 500));
      }
      expect(driftCalls, greaterThan(0));

      // 切到不活跃（模拟进入播放页）后再恢复
      await tester.pumpWidget(host(active: false));
      await tester.pump(const Duration(milliseconds: 200));
      final beforeResume = driftCalls;

      await tester.pumpWidget(host(active: true));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      expect(driftCalls, greaterThan(beforeResume));
    });

    testWidgets('DanmakuLayer 暂停时保留待发队列，恢复播放后继续放出', (tester) async {
      final entries = [
        for (var i = 0; i < 14; i++)
          DanmakuItem(
            timeMs: 100 + i * 10,
            text: '弹幕$i',
            mode: DanmakuMode.scroll,
            color: 0xffffff,
          ),
      ];

      Widget host({required int posMs, required bool playing}) => MaterialApp(
            home: Scaffold(
              body: DanmakuLayer(
                entries: entries,
                positionMs: posMs,
                style: const DanmakuStyle(enabled: true),
                playing: playing,
              ),
            ),
          );

      ScrollDanmakuPainter scroll() => tester
          .widgetList<CustomPaint>(find.byType(CustomPaint))
          .map((p) => p.painter)
          .whereType<ScrollDanmakuPainter>()
          .single;

      // 首帧 24 条进入窗口，单帧限流后仍有条目留在待发队列
      await tester.pumpWidget(host(posMs: 500, playing: true));
      final afterFirstFrame = scroll().danmakuItems.length;
      expect(afterFirstFrame, greaterThan(0));
      expect(afterFirstFrame, lessThan(entries.length));

      // 立刻暂停：队列中剩余条目不能被清空，也不应在暂停期间继续放出
      await tester.pumpWidget(host(posMs: 500, playing: false));
      final pausedCount = scroll().danmakuItems.length;
      expect(pausedCount, lessThan(entries.length));
      await tester.pump(const Duration(milliseconds: 300));
      expect(scroll().danmakuItems.length, pausedCount);

      // 恢复播放：队列中剩余条目应分帧全部补发完成
      await tester.pumpWidget(host(posMs: 500, playing: true));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(scroll().danmakuItems.length, entries.length);
    });
  });
}
