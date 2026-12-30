import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:kchan/api/account/bangumi_vault.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kchan/api/account/bangumi_sync.dart';
import 'package:kchan/api/bangumi_collection.dart';
import 'package:kchan/api/update_service.dart';
import 'package:kchan/models.dart';
import 'package:kchan/main.dart' show KChanApp;
import 'package:kchan/pages/account/bangumi_page.dart';
import 'package:kchan/pages/announcement_history_page.dart';
import 'package:kchan/theme.dart' show kAppVersionNumber;
import 'package:kchan/store/local_store.dart';
import 'package:kchan/store/notice_history.dart';
import 'package:kchan/widgets/announcement.dart';
import 'package:kchan/widgets/update_prompt.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response json(Object value) =>
    http.Response.bytes(utf8.encode(jsonEncode(value)), 200);
Map<String, dynamic> row(int id, int type) => {
  'type': type,
  'subject_id': id,
  'subject_type': 2,
  'updated_at': '2026-12-01T00:00:00Z',
  'subject': {'id': id, 'name': '作品$id', 'name_cn': '动画$id'},
};

class FakeVault implements BangumiVault {
  final _items = <String, String>{};
  @override
  Future<void> write({required String key, required String value}) async {
    _items[key] = value;
  }

  @override
  Future<String?> read({required String key}) async => _items[key];
  @override
  Future<void> delete({required String key}) async {
    _items.remove(key);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('授权不走镜像，按服务端页长分页并同步五种追番状态', () async {
    final offsets = <int>[];
    final api = BangumiCollectionApi(
      MockClient((req) async {
        expect(req.url.origin, 'https://api.bgm.tv');
        expect(req.followRedirects, isFalse);
        expect(req.headers['Authorization'], 'Bearer demo');
        expect(req.url.toString(), isNot(contains('demo')));
        if (req.url.path == '/v0/me') {
          return json({'id': 5, 'username': 'alice', 'nickname': '甲'});
        }
        expect(req.url.path, '/v0/users/alice/collections');
        expect(req.url.queryParameters['subject_type'], '2');
        final offset = int.parse(req.url.queryParameters['offset']!);
        offsets.add(offset);
        return json({
          'offset': offset,
          'total': 5,
          'data': [
            for (var i = offset + 1; i <= offset + 2 && i <= 5; i++)
              row(100 + i, i),
          ],
        });
      }),
    );
    addTearDown(api.close);
    final me = await api.verify('demo');
    expect(me.name, '甲');
    final result = await api.fetch('demo', me.username);
    expect(offsets, [0, 2, 4]);
    expect(result.values.map((e) => e.status.label), [
      '想看',
      '看过',
      '在看',
      '搁置',
      '抛弃',
    ]);
    expect(result[101]!.subject.nameCn, '动画101');
  });

  test('连接、修改、重试、退出和换号互相隔离，令牌和只读收藏不进入本地追番文件', () async {
    final dir = await Directory.systemTemp.createTemp('kchan-bgm-test');
    final old = Store.dir;
    Store.dir = dir;
    final favorites = FavoritesStore();
    final posts = <Map>[];
    var deny = true, failPage = false;
    Future<http.Response> serve(http.Request req) async {
      if (req.headers['Authorization'] == 'Bearer expired') {
        return http.Response('', 401);
      }
      if (req.url.path == '/v0/me') return json({'id': 2, 'username': 'bob'});
      if (req.method == 'POST') {
        expect(req.url.path, '/v0/users/-/collections/12');
        posts.add(jsonDecode(req.body) as Map);
        return http.Response('', deny ? 403 : 204);
      }
      if (failPage) return json({'total': 3, 'data': []});
      return json({
        'total': 1,
        'data': [row(12, 3)],
      });
    }

    final sync = BangumiSync(
      storage: FakeVault(),
      favorites: favorites,
      createApi: () => BangumiCollectionApi(MockClient(serve)),
    );
    addTearDown(() async {
      sync.dispose();
      Store.dir = old;
      await dir.delete(recursive: true);
    });
    favorites.setStatus(Subject.fromJson({'id': 1}), FavStatus.wish);
    await sync.bind('user:1');
    await sync.connect(' demo-secret ');
    expect(sync.autoSync, isFalse);
    await sync.setAutoSync(true);
    expect(sync.error, isNull);
    expect(favorites.statusOf(12), FavStatus.doing);
    expect(favorites.statusOf(1), FavStatus.wish);
    expect((favorites.dump() as Map).containsKey('12'), isFalse);
    expect(posts, isEmpty);
    await sync.connect('expired');
    expect(sync.error, contains('过期'));
    expect(sync.profile?.username, 'bob');
    failPage = true;
    await sync.refresh(force: true);
    expect(sync.error, isNotNull);
    expect(favorites.statusOf(12), FavStatus.doing);
    failPage = false;
    await sync.bind('user:2');
    expect(sync.profile, isNull);
    expect(favorites.statusOf(12), FavStatus.none);
    await sync.bind('user:1');
    expect(favorites.statusOf(12), FavStatus.doing);
    final s = favorites.map[12]!.subject;
    favorites.setStatus(s, FavStatus.wish);
    favorites.setStatus(s, FavStatus.onHold);
    await sync.refresh(force: true);
    expect(sync.pending, 1);
    expect(sync.error, contains('权限'));
    expect(favorites.statusOf(12), FavStatus.onHold);
    expect(posts, [
      {'type': 4},
    ]);
    for (final file in dir.listSync().whereType<File>()) {
      expect(await file.readAsString(), isNot(contains('demo-secret')));
    }
    deny = false;
    await sync.refresh(force: true);
    expect(sync.pending, 0);
    expect(posts.last, {'type': 4});
    favorites.setStatus(s, FavStatus.none);
    expect(sync.pending, 0);
    await sync.disconnect();
    expect(sync.profile, isNull);
    expect(favorites.statusOf(1), FavStatus.wish);
    expect(dir.listSync(), isEmpty);
  });

  test('快速改状态后取消追番，旧的远端状态不会把番剧重新加回', () async {
    var status = 3;
    final favorites = FavoritesStore();
    final sync = BangumiSync(
      storage: FakeVault(),
      favorites: favorites,
      createApi: () => BangumiCollectionApi(
        MockClient((req) async {
          if (req.url.path == '/v0/me') {
            return json({'id': 8, 'username': 'alice'});
          }
          expect(req.method, 'GET');
          return json({
            'total': 1,
            'data': [row(17, status)],
          });
        }),
      ),
    );
    addTearDown(sync.dispose);
    await sync.bind('A');
    await sync.connect('test');
    await sync.refresh(force: true);
    final subject = favorites.map[17]!.subject;
    favorites.setStatus(subject, FavStatus.onHold);
    favorites.setStatus(subject, FavStatus.none);
    await sync.refresh(force: true);
    expect(sync.error, isNull);
    expect(sync.pending, 0);
    expect(favorites.statusOf(17), FavStatus.none);
    status = 2;
    await sync.refresh(force: true);
    expect(favorites.statusOf(17), FavStatus.collect);
  });

  test('旧账号的迟到分页不会覆盖新账号', () async {
    final start = Completer<void>(), finish = Completer<void>();
    final favorites = FavoritesStore();
    final sync = BangumiSync(
      storage: FakeVault(),
      favorites: favorites,
      createApi: () => BangumiCollectionApi(
        MockClient((req) async {
          if (req.url.path == '/v0/me') {
            return json({'id': 7, 'username': 'ab'});
          }
          start.complete();
          await finish.future;
          return json({
            'total': 1,
            'data': [row(70, 2)],
          });
        }),
      ),
    );
    addTearDown(sync.dispose);
    await sync.bind('A');
    await sync.connect('one');
    final first = sync.refresh(force: true);
    await start.future;
    await sync.bind('B');
    finish.complete();
    await first;
    expect(favorites.map, isEmpty);
    expect(sync.profile, isNull);
  });

  test('公告历史按发布时间倒序、ID 去重；UTC 发布日期转换成北京时间', () async {
    await NoticeHistory.remember({
      'id': '1',
      'time': '2026-12-01 15:30',
      'title': '初版',
    });
    await NoticeHistory.remember({
      'id': '2',
      'time': '2026-12-01T17:00:00Z',
      'title': '新',
      'history': [
        {'id': '1', 'time': '2026/12/01', 'title': '勘误'},
        {'id': '3', 'time': 'bad', 'title': '旧'},
      ],
    });
    final items = await NoticeHistory.load();
    expect(items.where((n) => n.id == '1').single.title, '勘误');
    expect(items.firstWhere((n) => n.id == '2').dateText, '2026-12-02');
    expect(items.last.dateText, '发布日期未知');
    expect(items.where((n) => n.release).length, greaterThanOrEqualTo(15));
    expect(
      items.firstWhere((n) => n.id == 'release-v2.3.5').dateText,
      '2026-12-14',
    );
  });

  test('首次安装与实际升级区分，同版重启、降级不再提示', () {
    expect(isInstalledUpgrade('2.3.7', ''), isFalse);
    expect(isInstalledUpgrade('2.3.7', '', legacyInstall: true), isTrue);
    expect(isInstalledUpgrade('2.3.7', '2.3.6'), isTrue);
    expect(isInstalledUpgrade('2.3.7', 'v2.3.7+1'), isFalse);
    expect(isInstalledUpgrade('2.3.7', '2.3.8'), isFalse);
    final message = {'title': '开屏', 'body': '重启后保持相同标识'};
    expect(
      SplashAnnouncement.fromJson(message)!.id,
      SplashAnnouncement.fromJson(message)!.id,
    );
  });

  testWidgets('离线升级后只提示一次，重启仍能读取版本标记', (tester) async {
    await Store.settings.init();
    final settings = Store.settings;
    await settings.rememberInstalledVersion('2.3.5');
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final ctx = tester.element(find.byType(Scaffold));
    final first = maybeShowAnnouncement(ctx, showSplash: false);
    await tester.pumpAndSettle();
    expect(find.text('已更新至 v$kAppVersionNumber'), findsOneWidget);
    await tester.tap(find.text('我知道了'));
    await tester.pumpAndSettle();
    await first;
    final fresh = SettingsStore();
    await fresh.init();
    expect(fresh.lastInstalledVersion, kAppVersionNumber);
    expect(fresh.seenReleaseNotes, kAppVersionNumber);
    final again = maybeShowAnnouncement(ctx, showSplash: false);
    await tester.pumpAndSettle();
    expect(find.text('已更新至 v$kAppVersionNumber'), findsNothing);
    await again;
  });

  testWidgets('首页在窄屏可双向切换主题，不遮挡标签', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 640);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await Store.settings.init();
    await Store.settings.setThemeMode(1);
    await tester.pumpWidget(const KChanApp(e2ePage: 'popular'));
    for (final item in [('切换深色模式', 2), ('切换浅色模式', 1)]) {
      await tester.tap(find.byTooltip(item.$1));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 420));
      expect(Store.settings.themeMode, item.$2);
      expect(
        tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
        item.$2 == 1 ? ThemeMode.light : ThemeMode.dark,
      );
      expect(find.byTooltip('我的'), findsNothing);
      expect(find.byTooltip('选择标签'), findsOneWidget);
    }
    expect((await SharedPreferences.getInstance()).getInt('theme_mode'), 1);
    await tester.pumpWidget(const SizedBox.shrink());
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(seconds: 30));
    }
  });

  testWidgets('连接页掩码输入，历史列表可离线打开带日期的详情', (tester) async {
    await tester.runAsync(NoticeHistory.load);
    await tester.pumpWidget(const MaterialApp(home: BangumiPage()));
    expect(find.text('自动同步追番'), findsOneWidget);
    expect(
      tester
          .widget<SwitchListTile>(find.widgetWithText(SwitchListTile, '自动同步追番'))
          .value,
      isFalse,
    );
    final relay = find.widgetWithText(SwitchListTile, '使用 K酱中转');
    expect(tester.widget<SwitchListTile>(relay).value, isFalse);
    await tester.tap(relay);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(relay).value, isTrue);
    expect(find.textContaining('转发令牌'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).obscureText,
      isTrue,
    );
    await tester.pumpWidget(const MaterialApp(home: AnnouncementHistoryPage()));
    await tester.pumpAndSettle();
    expect(find.textContaining('2026-12-19'), findsWidgets);
    await tester.tap(find.text('K酱V2.3.6更新'));
    await tester.pumpAndSettle();
    expect(find.text('发布日期 2026-12-19'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
  });

  testWidgets('弹窗首帧切到后台，回到前台真正可见时再记一次', (tester) async {
    final settings = Store.settings;
    await settings.init();
    await settings.setUpdatePromptVersion('');
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final context = tester.element(find.byType(Scaffold));
    const info = UpdateInfo(
      version: '3.2.0',
      tag: 'v3.2.0',
      assetName: 'update.apk',
      assetUrl: 'https://example.org/update.apk',
      size: 123,
    );
    final shown = showUpdatePrompt(context, info, current: '3.1.0');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    addTearDown(
      () => tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      ),
    );
    await tester.pumpAndSettle();
    expect(settings.updatePromptVersion, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(settings.updatePromptVersion, '3.2.0');
    await tester.tap(find.text('稍后'));
    await tester.pumpAndSettle();
    expect(await shown, isFalse);
  });

  testWidgets('被其他路由遮挡时不消耗提示，首次实际呈现后按版本记忆', (tester) async {
    final settings = Store.settings;
    settings.updatePromptVersion = '';
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final ctx = tester.element(find.byType(Scaffold));
    const info = UpdateInfo(
      version: '3.1.0',
      tag: 'v3.1.0',
      assetName: 'test.apk',
      assetUrl: '',
      size: 10,
    );
    Navigator.of(
      ctx,
    ).push(MaterialPageRoute<void>(builder: (_) => const Scaffold()));
    await tester.pumpAndSettle();
    expect(await showUpdatePrompt(ctx, info, current: '3.0.0'), isFalse);
    expect(settings.updatePromptVersion, isEmpty);
    Navigator.of(ctx).pop();
    await tester.pumpAndSettle();
    final shown = showUpdatePrompt(ctx, info, current: '3.0.0');
    expect(settings.updatePromptVersion, isEmpty);
    await tester.pumpAndSettle();
    expect(settings.updatePromptVersion, '3.1.0');
    await tester.tap(find.text('稍后'));
    await tester.pumpAndSettle();
    expect(await shown, isFalse);
    expect(
      shouldShowUpdatePromptForVersion(
        candidateVersion: 'v3.1.0',
        lastPromptedVersion: settings.updatePromptVersion,
      ),
      isFalse,
    );
    expect(
      shouldShowUpdatePromptForVersion(
        candidateVersion: '3.1.1',
        lastPromptedVersion: settings.updatePromptVersion,
      ),
      isTrue,
    );
  });
}
