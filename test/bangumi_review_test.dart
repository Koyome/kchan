import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:kchan/api/account/bangumi_sync.dart';
import 'package:kchan/api/account/bangumi_vault.dart';
import 'package:kchan/api/bangumi_collection.dart';
import 'package:kchan/models.dart';
import 'package:kchan/store/local_store.dart';
import 'package:kchan/widgets/bangumi_review_form.dart';
import 'package:kchan/widgets/bangumi_avatar.dart';
import 'package:kchan/widgets/comments_section.dart';

class _Vault implements BangumiVault {
  final Map<String, String> data = {};
  @override
  Future<void> delete({required String key}) async {
    data.remove(key);
  }

  @override
  Future<String?> read({required String key}) async => data[key];
  @override
  Future<void> write({required String key, required String value}) async {
    data[key] = value;
  }
}

class _Server {
  final calls = <http.Request>[];
  final edits = <Map<String, dynamic>>[];
  final vault = _Vault();
  final favorites = FavoritesStore();
  bool denied = false, expired = false;
  Completer<void>? wait;
  Map<String, dynamic>? review;
  int pulls = 0;
  late final sync = BangumiSync(
    storage: vault,
    favorites: favorites,
    createApi: () => BangumiCollectionApi(MockClient(reply)),
  );
  Future<http.Response> reply(http.Request req) async {
    calls.add(req);
    expect(req.url.host, 'api.bgm.tv');
    expect(req.followRedirects, isFalse);
    expect(req.headers['Authorization'], 'Bearer demo');
    http.Response ok(Object data) =>
        http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
    if (expired) return http.Response('', 401);
    if (req.url.path == '/v0/me') {
      return ok({
        'username': 'alpha',
        'nickname': '小蓝猫',
        'id': 2,
        'avatar': {'large': 'https://lain.bgm.tv/pic/user/l/2.jpg'},
      });
    }
    if (req.url.path == '/v0/users/alpha/collections') {
      pulls++;
      return ok({'total': 0, 'data': []});
    }
    if (req.method == 'GET') {
      expect(req.url.path, '/v0/users/alpha/collections/46');
      return review == null ? http.Response('', 404) : ok(review!);
    }
    expect(req.url.path, '/v0/users/-/collections/46');
    final values =
        jsonDecode(utf8.decode(req.bodyBytes)) as Map<String, dynamic>;
    edits.add(values);
    if (denied) return http.Response('', 403);
    await wait?.future;
    review = {'subject_id': 46, 'subject_type': 2, ...?review, ...values};
    return http.Response('', req.method == 'POST' ? 202 : 204);
  }

  void follow([FavStatus status = FavStatus.doing]) =>
      favorites.setStatus(const Subject(id: 46), status);
  Future<void> link() async {
    await sync.bind('user:1');
    await sync.connect('demo');
  }
}

void main() {
  late _Server server;
  setUp(() {
    server = _Server();
    addTearDown(server.sync.dispose);
  });
  test('默认关闭，启动、回前台和本机编辑不会收发追番，手动同步仍可用', () async {
    final sync = server.sync;
    await server.link();
    server.follow();
    await sync.refresh();
    await Future<void>.delayed(const Duration(milliseconds: 650));
    expect(server.calls.length, 1);
    expect(sync.pending, 1);
    await sync.refresh(force: true);
    expect(server.pulls, 1);
    expect(server.edits, [
      {'type': 3},
    ]);
    await sync.setAutoSync(true);
    expect(server.pulls, 2);
    server.follow(FavStatus.collect);
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(server.edits.last, {'type': 2});
    await sync.bind('user:2');
    expect(sync.autoSync, isFalse);
    await sync.bind('user:1');
    expect(sync.autoSync, isTrue);
    expect(server.pulls, 3);
    server.follow(FavStatus.wish);
    await sync.setAutoSync(false);
    await Future<void>.delayed(const Duration(milliseconds: 650));
    expect(server.edits.length, 2);
    await sync.bind('user:2');
    await sync.bind('user:1');
    expect(sync.autoSync, isFalse);
    expect(server.pulls, 3);
  });

  test('授权、追番和换号检查，过期后不能发布', () async {
    final sync = server.sync;
    await expectLater(sync.loadReview(46), throwsA(isA<BangumiFailure>()));
    await server.link();
    await expectLater(sync.loadReview(46), throwsA(isA<BangumiFailure>()));
    server.follow();
    final draft = await sync.loadReview(46);
    server.follow(FavStatus.none);
    await expectLater(
      sync.saveReview(draft, '可爱', 1, []),
      throwsA(isA<BangumiFailure>()),
    );
    server.follow();
    server.expired = true;
    await expectLater(
      sync.saveReview(draft, '测试', 1, []),
      throwsA(isA<BangumiFailure>()),
    );
    server.expired = false;
    await sync.bind('user:2');
    await sync.connect('demo');
    await expectLater(
      sync.saveReview(draft, '测试', 1, []),
      throwsA(isA<BangumiFailure>()),
    );
    expect(server.edits, isEmpty);
  });

  test('按 380 个 Unicode 字符计数，最多 10 标签，仅主动清除评分和标签', () async {
    await server.link();
    server.follow();
    final sync = server.sync;
    final original = await sync.loadReview(46);
    final max = '🐈' * 380;
    final ten = List.generate(10, (i) => '标签$i');
    for (final invalid in [
      ('', 1, ten),
      ('$max！', 1, ten),
      ('hi', 11, ten),
      ('x', 1, [...ten, '猫']),
      ('x', 1, ['有 空格']),
    ]) {
      await expectLater(
        sync.saveReview(original, invalid.$1, invalid.$2, invalid.$3),
        throwsA(isA<BangumiFailure>()),
      );
    }
    expect(server.edits, isEmpty);
    final first = await sync.saveReview(original, max, 10, ten);
    expect(server.calls.last.method, 'POST');
    expect(server.edits.single, {
      'type': 3,
      'comment': max,
      'rate': 10,
      'tags': ten,
    });
    expect(sync.pending, 0);
    await sync.saveReview(first, max, 0, []);
    expect(server.calls.last.method, 'PATCH');
    expect(server.edits.last, {'rate': 0, 'tags': []});
  });

  test('修改私密收藏保留原状态和未改字段，拒绝重复提交', () async {
    await server.link();
    server.follow();
    final sync = server.sync;
    server.review = {
      'subject_id': 46,
      'type': 2,
      'private': true,
      'rate': 9,
      'tags': ['剧情'],
      'comment': '之前',
    };
    final before = await sync.loadReview(46);
    expect(before.isPrivate, isTrue);
    server.wait = Completer<void>();
    final first = sync.saveReview(before, '更新啦', 9, ['剧情']);
    await expectLater(
      sync.saveReview(before, '重复', 9, ['剧情']),
      throwsA(isA<BangumiFailure>()),
    );
    server.wait!.complete();
    await first;
    expect(server.edits.single, {'comment': '更新啦'});
    expect(server.calls.last.method, 'PATCH');
    expect(server.review!['private'], isTrue);
    expect(server.review!['type'], 2);
  });

  testWidgets('吐槽页未授权与未追番均不可进入表单，发布后显示我的吐槽，可重新编辑', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 740);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: CommentsSection(
              sync: server.sync,
              subjectId: 46,
              active: true,
              hotTags: const ['成长', '校园', '音乐'],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final prompt = find.text('下面我简单喵两句');
    await tester.tap(prompt);
    await tester.pumpAndSettle();
    expect(find.byType(BangumiReviewForm), findsNothing);
    await server.link();
    await tester.pump();
    await tester.tap(prompt);
    await tester.pumpAndSettle();
    expect(find.byType(BangumiReviewForm), findsNothing);
    server.follow();
    await tester.pumpAndSettle();
    await tester.tap(prompt);
    await tester.pumpAndSettle();
    expect(find.byType(BangumiReviewForm), findsOneWidget);
    final field = find.byKey(const ValueKey('review-text'));
    await tester.enterText(field, '这是我的吐槽');
    await tester.tap(find.byKey(const ValueKey('review-score-9')));
    await tester.tap(find.text('成长'));
    await tester.pumpAndSettle();
    server.denied = true;
    await tester.tap(find.text('发布到 Bangumi'));
    await tester.pumpAndSettle();
    expect(find.textContaining('拒绝访问'), findsOneWidget);
    expect(tester.widget<TextField>(field).controller!.text, '这是我的吐槽');
    server.denied = false;
    await tester.tap(find.text('发布到 Bangumi'));
    await tester.pumpAndSettle();
    expect(find.text('我的吐槽'), findsOneWidget);
    expect(find.text('这是我的吐槽'), findsOneWidget);
    expect(find.text('小蓝猫'), findsOneWidget);
    expect(
      tester.widget<BangumiAvatar>(find.byType(BangumiAvatar)).url,
      endsWith('/2.jpg'),
    );
    expect(
      tester.getCenter(find.text('我的吐槽')).dx,
      greaterThan(tester.getCenter(find.text('小蓝猫')).dx),
    );
    expect(
      tester.getCenter(find.text('我的吐槽')).dy,
      closeTo(tester.getCenter(find.text('小蓝猫')).dy, 2),
    );
    expect(server.edits.last, {
      'type': 3,
      'comment': '这是我的吐槽',
      'rate': 9,
      'tags': ['成长'],
    });
    await tester.tap(find.text('修改'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, '这是我的吐槽');
    expect(
      tester.widget<FilterChip>(find.widgetWithText(FilterChip, '成长')).selected,
      isTrue,
    );
    await tester.enterText(field, '第二次编辑');
    await tester.tap(find.text('保存修改'));
    await tester.pumpAndSettle();
    expect(find.text('第二次编辑'), findsOneWidget);
    expect(server.edits.last, {'comment': '第二次编辑'});
    expect(find.text('这是我的吐槽'), findsNothing);
    await server.sync.bind('another-owner');
    await tester.pumpAndSettle();
    expect(find.text('我的吐槽'), findsNothing);
    expect(find.text('第二次编辑'), findsNothing);
    expect(find.text('小蓝猫'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('长文本、标签上限和窄屏键盘不遮挡发布按钮', (tester) async {
    await server.link();
    server.follow();
    final original = await server.sync.loadReview(46);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 610);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          resizeToAvoidBottomInset: false,
          body: BangumiReviewForm(
            sync: server.sync,
            original: original,
            hotTags: List.generate(12, (i) => '标签$i'),
          ),
        ),
      ),
    );
    final text = find.byKey(const ValueKey('review-text'));
    await tester.enterText(text, '猫' * 381);
    await tester.pump();
    expect(tester.widget<TextField>(text).controller!.text.runes.length, 380);
    for (int i = 0; i < 10; i++) {
      await tester.ensureVisible(find.text('标签$i'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('标签$i'));
      await tester.pump();
    }
    expect(
      tester
          .widget<FilterChip>(find.widgetWithText(FilterChip, '标签10'))
          .onSelected,
      isNull,
    );
    tester.view.viewInsets = const FakeViewPadding(bottom: 285);
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(find.text('发布到 Bangumi')).dy, lessThan(325));
    expect(tester.takeException(), isNull);
  });

  test('首次发表期间立即同步不应并发写入同一条收藏', () async {
    await server.link();
    server.follow();
    final sync = server.sync;
    final draft = await sync.loadReview(46);
    final blocker = server.wait = Completer<void>();
    final review = sync.saveReview(draft, '首次吐槽', 8, ['校园']);
    await Future<void>.delayed(Duration.zero);
    final manual = sync.refresh(force: true);
    await Future<void>.delayed(Duration.zero);
    final concurrent = server.edits.length;
    blocker.complete();
    await review;
    await manual;
    expect(concurrent, 1);
    expect(server.edits.length, 1);
    expect(sync.pending, 0);
  });

  test('首次发表与修改追番状态并行时保留最新修改', () async {
    await server.link();
    server.follow();
    final sync = server.sync;
    final draft = await sync.loadReview(46);
    final blocker = server.wait = Completer<void>();
    final review = sync.saveReview(draft, '已经看完', 9, []);
    await Future<void>.delayed(Duration.zero);
    server.follow(FavStatus.collect);
    final manual = sync.refresh(force: true);
    await Future<void>.delayed(Duration.zero);
    final concurrent = server.edits.length;
    blocker.complete();
    await review;
    await manual;
    expect(concurrent, 1);
    expect(server.edits.last, {'type': 2});
    expect(sync.pending, 0);
    expect(server.review!['comment'], '已经看完');
  });

  testWidgets('小屏横屏键盘弹出后提交失败仍可以看到草稿和重试', (tester) async {
    await server.link();
    server.follow();
    final draft = await server.sync.loadReview(46);
    server.denied = true;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(740, 360);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          resizeToAvoidBottomInset: false,
          body: BangumiReviewForm(
            sync: server.sync,
            original: draft,
            hotTags: const [],
          ),
        ),
      ),
    );
    final field = find.byKey(const ValueKey('review-text'));
    await tester.enterText(field, '还有几集');
    await tester.pump();
    tester.view.viewInsets = const FakeViewPadding(bottom: 235);
    await tester.pumpAndSettle();
    final send = find.text('发布到 Bangumi');
    await tester.ensureVisible(send);
    await tester.pumpAndSettle();
    await tester.tap(send);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(tester.widget<TextField>(field).controller!.text, '还有几集');
    expect(find.textContaining('拒绝访问'), findsOneWidget);
    await tester.ensureVisible(send);
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(send).dy, lessThan(126));
  });

  test('等待追番写入时切换账号，旧吐槽不能发往新会话', () async {
    await server.link();
    server.follow();
    final sync = server.sync;
    final draft = await sync.loadReview(46);
    final blocker = server.wait = Completer<void>();
    final manual = sync.refresh(force: true);
    await Future<void>.delayed(Duration.zero);
    expect(server.edits.single, {'type': 3});
    final queued = expectLater(
      sync.saveReview(draft, '旧会话内容', 9, []),
      throwsA(isA<BangumiFailure>()),
    );
    await sync.bind('user:2');
    await sync.connect('demo');
    blocker.complete();
    await manual;
    await queued;
    expect(server.edits.length, 1);
    expect(sync.pending, 0);
  });

  test('默认连接失败不会转发令牌，用户同意后才使用专用通道，换号和撤销隔离', () async {
    final vault = _Vault();
    final favorites = FavoritesStore();
    final calls = <String>[];
    final envelopes = <Map<String, dynamic>>[];
    const private = {'X-Kchan-Bangumi': '1'};
    final sync = BangumiSync(
      storage: vault,
      favorites: favorites,
      createApi: () => BangumiCollectionApi(
        MockClient((r) async {
          calls.add(r.url.host);
          expect(r.followRedirects, isFalse);
          expect(r.headers['Authorization'], 'Bearer sample');
          if (r.url.host == 'api.bgm.tv') throw TimeoutException('offline');
          expect(r.method, 'POST');
          expect(r.url.toString(), 'https://bgm.kchan.top/_kchan/bangumi');
          expect(r.headers['Cache-Control'], 'no-store');
          expect(r.body, isNot(contains('sample')));
          final data =
              jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
          envelopes.add(data);
          http.Response ok(Object value) =>
              http.Response(jsonEncode(value), 200, headers: private);
          if (data['path'] == '/v0/me') {
            return ok({'id': 42, 'username': 'alice'});
          }
          if (data['path'] == '/v0/users/alice/collections') {
            expect(data['query'], {
              'subject_type': '2',
              'limit': '50',
              'offset': '0',
            });
            return ok({'total': 0, 'data': []});
          }
          if (data['path'] == '/v0/users/alice/collections/46') {
            return http.Response('', 404, headers: private);
          }
          expect(data['path'], '/v0/users/-/collections/46');
          return http.Response('', 204, headers: private);
        }),
      ),
    );
    addTearDown(sync.dispose);
    await sync.bind('ownerA');
    await sync.connect('sample');
    expect(calls, ['api.bgm.tv']);
    expect(sync.profile, isNull);
    expect(sync.error, contains('中转'));
    await sync.connect('sample', useRelay: true);
    expect(sync.useRelay, isTrue);
    expect(sync.autoSync, isFalse);
    await sync.refresh(force: true);
    favorites.setStatus(const Subject(id: 46), FavStatus.doing);
    final before = await sync.loadReview(46);
    final updated = await sync.saveReview(before, '很喜欢', 8, ['原创']);
    expect(envelopes.last['method'], 'POST');
    expect(envelopes.last['payload'], {
      'type': 3,
      'rate': 8,
      'comment': '很喜欢',
      'tags': ['原创'],
    });
    await sync.saveReview(updated, '再看一遍', 8, ['原创']);
    expect(envelopes.last['method'], 'PATCH');
    expect(envelopes.last['payload'], {'comment': '再看一遍'});
    await sync.bind('ownerB');
    expect(sync.useRelay, isFalse);
    await sync.bind('ownerA');
    expect(sync.useRelay, isTrue);
    await sync.setUseRelay(false);
    await sync.refresh(force: true);
    expect(calls.last, 'api.bgm.tv');
    await sync.bind('ownerB');
    await sync.bind('ownerA');
    expect(sync.useRelay, isFalse);
  });

  test('中转只读容灾，缺少中转标记的 404 不能冒充未收藏，写入超时只提交一次', () async {
    final hosts = <String>[];
    final api = BangumiCollectionApi(
      MockClient((r) async {
        hosts.add(r.url.host);
        final envelope = jsonDecode(r.body) as Map;
        if (envelope['method'] != 'GET') throw TimeoutException('write');
        if (r.url.host == 'bgm.kchan.top') {
          return http.Response('not a worker', 404);
        }
        return http.Response(
          '{"subject_id":46,"private":true,"comment":"old"}',
          200,
          headers: {'x-kchan-bangumi': '1'},
        );
      }),
    )..useRelay = true;
    addTearDown(api.close);
    final review = await api.review('test', 'alice', 46, 1);
    expect(review.isPrivate, isTrue);
    expect(hosts, ['bgm.kchan.top', 'api.kchan.top']);
    await expectLater(
      api.saveReview('test', review, FavStatus.doing, 'new', 2, []),
      throwsA(isA<TimeoutException>()),
    );
    expect(hosts, ['bgm.kchan.top', 'api.kchan.top', 'api.kchan.top']);
  });

  test('官方拒绝授权时不再向第二个域名重复发送令牌', () async {
    int calls = 0;
    final api = BangumiCollectionApi(
      MockClient((r) async {
        calls++;
        return http.Response('', 401, headers: {'x-kchan-bangumi': '1'});
      }),
    )..useRelay = true;
    addTearDown(api.close);
    await expectLater(
      api.verify('test'),
      throwsA(
        isA<BangumiFailure>().having((e) => e.message, 'error', contains('过期')),
      ),
    );
    expect(calls, 1);
  });

  test('官方直连的追番、首次吐槽和修改只使用 application/json，中文保持 UTF-8', () async {
    final sent = <http.Request>[];
    final api = BangumiCollectionApi(
      MockClient((r) async {
        sent.add(r);
        return http.Response(
          '',
          r.headers['Content-Type'] == 'application/json' ? 204 : 415,
        );
      }),
    );
    addTearDown(api.close);
    await api.setStatus('demo', 46, FavStatus.doing);
    const draft = BangumiReview(subjectId: 46, session: 1);
    await api.saveReview('demo', draft, FavStatus.doing, '这集很棒🐈', 9, ['剧情']);
    await api.saveReview(
      'demo',
      draft.updated('这集很棒🐈', 9, ['剧情']),
      FavStatus.doing,
      '再看一遍',
      9,
      ['剧情'],
    );
    expect(sent.map((r) => r.method), ['POST', 'POST', 'PATCH']);
    expect(
      sent.every(
        (r) =>
            r.url.host == 'api.bgm.tv' &&
            r.headers['Content-Type'] == 'application/json',
      ),
      isTrue,
    );
    expect(jsonDecode(utf8.decode(sent[1].bodyBytes))['comment'], '这集很棒🐈');
    expect(jsonDecode(utf8.decode(sent[2].bodyBytes)), {'comment': '再看一遍'});
  });

  for (final commit in [true, false]) {
    test('已启用中转，提交后连接中断时仅回读一次，已写入=$commit', () async {
      final favorites = FavoritesStore();
      final methods = <String>[];
      const headers = {'x-kchan-bangumi': '1'};
      final sync = BangumiSync(
        storage: _Vault(),
        favorites: favorites,
        createApi: () => BangumiCollectionApi(
          MockClient((request) async {
            final input = jsonDecode(utf8.decode(request.bodyBytes)) as Map;
            if (input['path'] == '/v0/me') {
              return http.Response(
                '{"username":"alice","id":7}',
                200,
                headers: headers,
              );
            }
            methods.add(input['method'] as String);
            if (input['method'] == 'POST') {
              throw http.ClientException('connection reset');
            }
            if (commit && methods.contains('POST')) {
              return http.Response.bytes(
                utf8.encode(
                  jsonEncode({
                    'subject_id': 46,
                    'type': 3,
                    'subject_type': 2,
                    'rate': 9,
                    'tags': ['青春', '校园'],
                    'comment': '好看🐈',
                  }),
                ),
                200,
                headers: headers,
              );
            }
            return http.Response('', 404, headers: headers);
          }),
        ),
      );
      addTearDown(sync.dispose);
      await sync.bind('k');
      await sync.connect('demo', useRelay: true);
      favorites.setStatus(const Subject(id: 46), FavStatus.doing);
      final draft = await sync.loadReview(46);
      final send = sync.saveReview(draft, '好看🐈', 9, ['校园', '青春']);
      if (commit) {
        expect((await send).text, '好看🐈');
        expect(sync.pending, 0);
      } else {
        await expectLater(
          send,
          throwsA(
            isA<BangumiFailure>().having(
              (e) => e.message,
              'message',
              contains('未能确认'),
            ),
          ),
        );
        expect(sync.pending, 1);
      }
      expect(methods, ['GET', 'POST', 'GET']);
    });
  }

  test('415 反馈具体格式错误，不再误报为断网或自动重发', () async {
    int posted = 0;
    final sync = BangumiSync(
      favorites: FavoritesStore(),
      storage: _Vault(),
      createApi: () => BangumiCollectionApi(
        MockClient((r) async {
          if (r.method == 'POST') {
            posted++;
            return http.Response('', 415);
          }
          if (r.url.path == '/v0/me') {
            return http.Response('{"id":2,"username":"alice"}', 200);
          }
          return http.Response('', 404);
        }),
      ),
    );
    addTearDown(sync.dispose);
    await sync.bind('k');
    await sync.connect('sample');
    sync.favorites.setStatus(const Subject(id: 46), FavStatus.doing);
    final draft = await sync.loadReview(46);
    await expectLater(
      sync.saveReview(draft, '评论', 9, []),
      throwsA(
        isA<BangumiFailure>().having(reviewFailure, 'message', contains('415')),
      ),
    );
    expect(posted, 1);
    expect(sync.pending, 1);
  });

  test('提交时主中转断开，仅用备用中转已验证的连接写一次', () async {
    final requests = <String>[];
    const headers = {'x-kchan-bangumi': '1'};
    var broken = false;
    final sync = BangumiSync(
      favorites: FavoritesStore(),
      storage: _Vault(),
      createApi: () => BangumiCollectionApi(
        MockClient((r) async {
          final input = jsonDecode(utf8.decode(r.bodyBytes)) as Map;
          requests.add('${r.url.host} ${input["method"]}');
          if (broken && r.url.host == 'bgm.kchan.top') {
            throw http.ClientException('connection failed');
          }
          if (input['path'] == '/v0/me') {
            return http.Response(
              '{"id":7,"username":"alice"}',
              200,
              headers: headers,
            );
          }
          if (input['method'] == 'GET') {
            return http.Response('', 404, headers: headers);
          }
          return http.Response('', 204, headers: headers);
        }),
      ),
    );
    addTearDown(sync.dispose);
    await sync.bind('k');
    await sync.connect('demo', useRelay: true);
    sync.favorites.setStatus(const Subject(id: 46), FavStatus.doing);
    final original = await sync.loadReview(46);
    broken = true;
    requests.clear();
    final saved = await sync.saveReview(original, '评论🐈', 8, []);
    expect(saved.text, '评论🐈');
    expect(requests, [
      'bgm.kchan.top GET',
      'api.kchan.top GET',
      'api.kchan.top POST',
    ]);
    expect(sync.pending, 0);
  });

  for (final status in [202, 204, 502]) {
    test('自动同步与中转都开启，HTTP $status 保存后不阻塞或重复写入', () async {
      const headers = {'x-kchan-bangumi': '1'};
      int posts = 0, checks = 0;
      final sync = BangumiSync(
        favorites: server.favorites,
        storage: server.vault,
        createApi: () => BangumiCollectionApi(
          MockClient((req) async {
            final env = jsonDecode(req.body) as Map;
            http.Response ok(Object obj) =>
                http.Response(jsonEncode(obj), 200, headers: headers);
            if (env['path'] == '/v0/me') {
              return ok({'id': 2, 'username': 'alpha'});
            }
            if (env['path'] == '/v0/users/alpha/collections') {
              return ok({'data': [], 'total': 0});
            }
            if (env['method'] == 'POST') {
              posts++;
              return http.Response('', status, headers: headers);
            }
            checks++;
            return ok({'type': 3, 'subject_id': 46});
          }),
        ),
      );
      addTearDown(sync.dispose);
      await sync.bind('u');
      await sync.connect('demo', useRelay: true);
      server.follow();
      await sync.setAutoSync(true);
      expect(sync.error, isNull);
      expect(sync.lastSync, isNotNull);
      expect(sync.pending, 0);
      expect(posts, 1);
      expect(checks, status == 502 ? 1 : 0);
    });
  }

  test('丢包后未能确认就保留队列，重新拉取已一致时不再发送', () async {
    int writes = 0;
    bool saved = false;
    final sync = BangumiSync(
      favorites: server.favorites,
      storage: server.vault,
      createApi: () => BangumiCollectionApi(
        MockClient((req) async {
          http.Response ok(Object data) => http.Response(jsonEncode(data), 200);
          if (req.url.path == '/v0/me') {
            return ok({'id': 2, 'username': 'alpha'});
          }
          if (req.method == 'POST') {
            writes++;
            return http.Response('', 502);
          }
          if (req.url.path.endsWith('/46')) return http.Response('', 404);
          return ok({
            'data': [
              if (saved)
                {
                  'subject_id': 46,
                  'type': 3,
                  'subject': {'id': 46},
                },
            ],
            'total': saved ? 1 : 0,
          });
        }),
      ),
    );
    addTearDown(sync.dispose);
    await sync.bind('u');
    await sync.connect('demo');
    server.follow();
    await sync.setAutoSync(true);
    expect(sync.pending, 1);
    expect(sync.lastSync, isNull);
    expect(sync.error, contains('502'));
    saved = true;
    await sync.refresh();
    expect(sync.error, isNull);
    expect(sync.lastSync, isNotNull);
    expect(sync.pending, 0);
    expect(writes, 1);
  });

  test('直连拉取失败，已启用自动同步时打开中转会立即重新同步', () async {
    var reads = 0;
    final sync = BangumiSync(
      favorites: server.favorites,
      storage: server.vault,
      createApi: () => BangumiCollectionApi(
        MockClient((req) async {
          final relay = req.url.host != 'api.bgm.tv';
          final path = relay ? jsonDecode(req.body)['path'] : req.url.path;
          http.Response ok(Object data) => http.Response(
            jsonEncode(data),
            200,
            headers: relay ? {'x-kchan-bangumi': '1'} : {},
          );
          if (path == '/v0/me') return ok({'id': 2, 'username': 'alpha'});
          if (!relay) throw TimeoutException('test');
          reads++;
          return ok({'data': [], 'total': 0});
        }),
      ),
    );
    addTearDown(sync.dispose);
    await sync.bind('u');
    await sync.connect('demo');
    await sync.setAutoSync(true);
    expect(sync.error, isNotNull);
    expect(sync.pending, 0);
    expect(reads, 0);
    await sync.setUseRelay(true);
    expect(sync.error, isNull);
    expect(sync.lastSync, isNotNull);
    expect(reads, 1);
  });
}
