import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kchan/api/account/account_api.dart';
import 'package:kchan/api/danmaku_feed.dart';
import 'package:kchan/api/danmaku_source.dart';
import 'package:kchan/store/local_store.dart';
import 'package:kchan/widgets/danmaku_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';

const entry = DanmakuItem(
  timeMs: 9000,
  text: '好看',
  mode: DanmakuMode.scroll,
  color: 0xffffff,
);
const posted = {'id': 12, 'timeMs': 8100, 'text': '来了', 'mine': true};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('两个域名重试使用相同 nonce，读取支持游客、集数与分页', () async {
    final api = AccountApi.instance;
    final nonces = <String>[];
    api.setTestClient(
      MockClient((request) async {
        expect(request.url.path, '/danmaku');
        if (request.method == 'GET') {
          expect(request.url.queryParameters, {
            'subjectId': '106',
            'episodeKey': '1250',
            'before': '92',
          });
          expect(request.headers['authorization'], isNull);
          return http.Response('{"ok":true,"items":[]}', 200);
        }
        final body = jsonDecode(utf8.decode(request.bodyBytes));
        expect(request.headers['authorization'], 'Bearer TEST');
        expect(body['text'], '来了');
        expect(body['timeMs'], 8100);
        expect(body['episodeKey'], 1250);
        nonces.add(body['nonce']);
        if (nonces.length == 1) return http.Response('', 503);
        return http.Response.bytes(
          utf8.encode(jsonEncode({'ok': true, 'item': posted})),
          200,
        );
      }),
      base: kAccountBases.first,
    );
    addTearDown(() => api.setTestClient(null));
    expect(await api.sendDanmaku(106, 1250, 8100, '来了', 'TEST'), posted);
    expect(nonces.length, 2);
    expect(nonces.toSet(), hasLength(1));
    expect(nonces.first, matches(RegExp(r'^[a-f0-9]{32}$')));
    await api.danmakuPage(106, 1250, before: 92);
  });

  test('晚到的列表不会重复作者回显，切换外部来源不丢 K酱 弹幕', () {
    final feed = DanmakuFeed()..external = [entry];
    final item = feed.add(posted);
    expect(feed.add(posted), same(item));
    expect(feed.add({'text': '坏数据'}), isNull);
    expect(feed.timeline().map((e) => e.timeMs), [8100, 9000]);
    expect(feed.timeline().map((e) => e.selfSend), [true, false]);
    feed.external = [];
    expect(feed.timeline().single, same(item));
    expect(DanmakuFeed().timeline(), isEmpty);
  });

  test('手动选择番剧与特别篇保留真实弹幕 ID', () async {
    int? selected;
    final shows = parseDanmakuSeries(
      {
        'animes': [
          null,
          {'animeTitle': '空', 'episodes': []},
          {
            'animeTitle': '番剧',
            'episodes': [
              {'episodeTitle': '第1集', 'episodeId': 10},
              {'episodeTitle': '特别篇', 'episodeId': '1369'},
              {'episodeTitle': '无效', 'episodeId': 0},
            ],
          },
        ],
      },
      (id) async {
        selected = id;
        return [entry];
      },
    );
    final episodes = await shows.single.episodes();
    expect(episodes.map((e) => e.title), ['第1集', '特别篇']);
    expect(await episodes.last.load(), [entry]);
    expect(selected, 1369);
  });

  test('B站手动选择按 season_id 取真实分集，跳过无 cid 项', () async {
    final source = BilibiliDanmakuSource(
      client: MockClient((req) async {
        Map data = {};
        if (req.url.path.endsWith('search/type')) {
          expect(req.url.queryParameters['keyword'], '甲 & 乙');
          data = {
            'code': 0,
            'data': {
              'result': [
                {'title': '<em>甲</em> & 乙', 'season_id': 19},
              ],
            },
          };
        } else if (req.url.path.endsWith('season')) {
          expect(req.url.queryParameters['season_id'], '19');
          data = {
            'code': 0,
            'result': {
              'episodes': [
                {'cid': 20, 'title': '12.5', 'long_title': '特别篇'},
                {'cid': null},
              ],
            },
          };
        } else if (req.url.path.endsWith('/seg.so')) {
          expect(req.url.queryParameters['oid'], '20');
          return http.Response('', 200);
        }
        return http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
      }),
    );
    addTearDown(source.dispose);
    final show = (await source.searchSeries('甲 & 乙')).single;
    expect(show.title, '甲 & 乙');
    final ep = (await show.episodes()).single;
    expect(ep.title, contains('特别篇'));
    expect(await ep.load(), isEmpty);
  });

  Future<void> open(
    WidgetTester tester,
    DanmakuPanelTab tab, {
    DanmakuSearch? search,
    bool Function()? current,
    bool login = true,
    Future<void> Function(String)? send,
    void Function(String?, List<DanmakuItem>)? source,
    Size size = const Size(360, 740),
    double inset = 0,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    tester.view.viewInsets = FakeViewPadding(bottom: inset);
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final settings = SettingsStore();
    await settings.init();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (ctx) => Scaffold(
            body: TextButton(
              onPressed: () => showGeneralDialog<void>(
                context: ctx,
                pageBuilder: (_, __, ___) => DanmakuPanel(
                  initialTab: tab,
                  title: '当前番名',
                  episode: '第 12 集',
                  settings: settings,
                  currentSource: null,
                  catalogs: {'哔哩哔哩': search ?? (_) async => []},
                  isCurrent: current ?? () => true,
                  canSend: login,
                  onSend: send ?? (_) async {},
                  onSource: source ?? (_, __) {},
                ),
              ),
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
  }

  testWidgets('弹幕设置在小竖屏可调，切换默认填入当前番名，搜索后选集', (tester) async {
    String? selection;
    await open(
      tester,
      DanmakuPanelTab.settings,
      search: (q) async {
        expect(q, '其他番名');
        return [
          DanmakuSeries(
            q,
            () async => [
              DanmakuEpisode('第 5 集', () async => [entry]),
            ],
          ),
        ];
      },
      source: (s, items) {
        selection = s;
        expect(items, [entry]);
      },
    );
    expect(find.byType(Slider), findsNWidgets(2));
    await tester.tap(find.byType(Slider).first);
    await tester.pumpAndSettle();
    expect(find.text('100%'), findsOneWidget);
    await tester.tap(find.byType(Slider).last);
    await tester.pumpAndSettle();
    expect(find.text('20'), findsOneWidget);
    await tester.tap(find.byTooltip('减小不透明度'));
    await tester.pumpAndSettle();
    expect(find.text('95%'), findsOneWidget);
    await tester.drag(find.byType(Slider).last, const Offset(45, 0));
    await tester.pumpAndSettle();
    expect(
      tester.widget<Slider>(find.byType(Slider).last).value,
      greaterThan(20),
    );
    await tester.tap(find.text('切换弹幕源'));
    await tester.pumpAndSettle();
    expect(find.text('当前番名'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '其他番名');
    await tester.tap(find.byTooltip('搜索'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ListTile, '其他番名'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('第 5 集'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('第 5 集'));
    await tester.pumpAndSettle();
    expect(selection, '哔哩哔哩 · 其他番名 · 第 5 集');
  });

  testWidgets('横屏搜索过程中切集，旧结果不会覆盖新集', (tester) async {
    final pending = Completer<List<DanmakuSeries>>();
    var active = true;
    await open(
      tester,
      DanmakuPanelTab.sources,
      size: const Size(740, 360),
      search: (_) => pending.future,
      current: () => active,
    );
    await tester.tap(find.byTooltip('搜索'));
    await tester.pump();
    active = false;
    pending.complete([DanmakuSeries('旧结果', () async => [])]);
    await tester.pumpAndSettle();
    expect(find.text('旧结果'), findsNothing);
    expect(find.textContaining('已切换剧集'), findsOneWidget);
  });

  testWidgets('输入框有键盘时可发送，拒绝空内容，拦截提示保留草稿', (tester) async {
    var attempts = 0;
    await open(
      tester,
      DanmakuPanelTab.send,
      size: const Size(680, 320),
      inset: 165,
      send: (text) async {
        attempts++;
        if (attempts == 1)
          throw const AccountException('BLOCKED_TEXT', '内容不合适');
      },
    );
    await tester.tap(find.text('发送'));
    await tester.pumpAndSettle();
    expect(attempts, 0);
    await tester.enterText(find.byType(TextField), '草稿');
    await tester.tap(find.text('发送'));
    await tester.pumpAndSettle();
    expect(find.text('内容不合适'), findsOneWidget);
    expect(find.text('草稿'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '好看');
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(find.byType(DanmakuPanel), findsNothing);
  });

  testWidgets('游客只能观看，发送提示先登录', (tester) async {
    await open(tester, DanmakuPanelTab.send, login: false);
    expect(find.textContaining('登录 K酱'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
  });

  test('手动搜索保留其他季与相关番，精确匹配优先并按来源 ID 去重', () async {
    final lookedUp = <String>[];
    DanmakuSeries result(String title, String id) =>
        DanmakuSeries(title, () async => [], sourceId: id);
    final list = await searchRelatedDanmaku('星空旅人 第二季', (title) async {
      lookedUp.add(title);
      if (title == '星空旅人 第二季') {
        return [result('星空旅人 剧场版', '9'), result(title, '8')];
      }
      if (title == '星空旅人') {
        return [
          result('星空旅人 第二季', '8'),
          result(title, '7'),
          result('无关节目', '6'),
        ];
      }
      throw const FormatException();
    });
    expect(list.map((e) => e.sourceId), ['8', '9', '7']);
    expect(lookedUp.length, lessThanOrEqualTo(3));
    expect(danmakuQueries('葬送的芙莉莲'), contains('芙莉莲'));
  });

  testWidgets('安卓输入法收起后取消发送，退出弹窗，不误发', (tester) async {
    var calls = 0;
    await open(
      tester,
      DanmakuPanelTab.send,
      send: (_) async {
        calls++;
      },
    );
    expect(find.text(danmakuHint), findsOneWidget);
    tester.view.viewInsets = const FakeViewPadding(bottom: 275);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '未发送');
    tester.view.viewInsets = const FakeViewPadding();
    await tester.pumpAndSettle();
    expect(find.byType(DanmakuPanel), findsNothing);
    expect(find.text('打开'), findsOneWidget);
    expect(calls, 0);
  }, variant: const TargetPlatformVariant({TargetPlatform.android}));

  testWidgets('横屏键盘展开也能点取消', (tester) async {
    await open(
      tester,
      DanmakuPanelTab.send,
      size: const Size(740, 340),
      inset: 215,
    );
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(DanmakuPanel), findsNothing);
  });

  testWidgets('窄屏弹幕输入入口可点击', (tester) async {
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(width: 90, child: DanmakuPrompt(onTap: () => calls++)),
        ),
      ),
    );
    await tester.tap(find.text('发个友善弹幕见证当下'));
    await tester.pump();
    expect(calls, 1);
    expect(tester.takeException(), isNull);
  });
}
