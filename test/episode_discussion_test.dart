import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;
import 'package:kchan/api/bangumi_comment_media.dart';
import 'package:kchan/widgets/bangumi_comment_content.dart';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:kchan/api/episode_discussion.dart';
import 'package:kchan/models.dart';
import 'package:kchan/pages/player_page.dart';
import 'package:kchan/widgets/episode_comments.dart';

Map<String, dynamic> post(
  int id,
  String text,
  int when, {
  List<Object> replies = const [],
  int state = 0,
}) => {
  'id': id,
  'user': {'id': id, 'nickname': '评论者$id'},
  'content': text,
  'createdAt': when,
  'state': state,
  'replies': replies,
};
http.Response ok(List<Object> rows) =>
    http.Response.bytes(utf8.encode(jsonEncode(rows)), 200);
const eps = [
  Episode(id: 808, sort: 13, ep: 1, nameCn: '开始'),
  Episode(id: 811, sort: 14, ep: 2, nameCn: '结局'),
];

void main() {
  test('分集 ID 匹配使用实际集号和连续编号，保护 SP、半集和歧义编号', () {
    int match(
      double current,
      List<int> available, {
      int known = 0,
      List<Episode> entries = eps,
    }) => discussionEpisodeId(
      episodes: entries,
      current: current,
      knownId: known,
      eligible: available,
      hasSourceList: true,
    );
    expect(match(1, [1, 2]), 808);
    expect(match(14, [13, 14]), 811);
    expect(match(1, []), 0);
    expect(match(16, [13, 14], known: 811), 811);
    expect(match(1, [1, 2], known: 999), 808);
    expect(match(1.5, [1, 2], entries: const [Episode(id: 71, sort: 1.5)]), 71);
    expect(
      match(
        2,
        [2],
        entries: const [
          Episode(id: 72, ep: 1, sort: 2),
          Episode(id: 73, ep: 2, sort: 3),
        ],
      ),
      0,
    );
  });
  test('已删除正文不显示，仍保留可见的回复，合计数不含屏蔽项', () {
    final result = EpisodeThread.parse([
      post(1, '旧', 10, state: 6),
      post(
        2,
        '已删除',
        11,
        state: 6,
        replies: [post(9, '保留', 20), post(4, '', 17)],
      ),
      post(
        3,
        '公开',
        5,
        replies: [
          post(8, 'B', 16),
          post(7, 'A', 14),
          post(5, '已删除', 18, state: 6),
        ],
      ),
    ]);
    expect(result.length, 2);
    expect(result.first.post, isNull);
    expect(result.last.replies.map((e) => e.text), ['A', 'B']);
    expect(result.fold<int>(0, (n, t) => n + t.count), 4);
  });
  test('公开分集请求不带凭据、合并同集请求、按集缓存、失败回退', () async {
    final hosts = <String>[];
    final api = EpisodeDiscussions(
      createClient: () => MockClient((r) async {
        expect(r.headers.containsKey('Authorization'), isFalse);
        expect(r.url.path, '/p1/episodes/808/comments');
        hosts.add(r.url.host);
        if (hosts.length == 1) {
          return ok([
            {...post(1, '错误分集', 10), 'mainID': 901},
          ]);
        }
        return ok([post(1, '第一集', 11)]);
      }),
    );
    await Future.wait([api.load(808), api.load(808)]);
    final items = await api.load(808);
    expect(items.first.post?.text, '第一集');
    expect(hosts, ['bgm.kchan.top', 'api.kchan.top']);
    await api.load(808, force: true);
    expect(hosts.length, 3);
  });

  testWidgets('分集面板切换顺序、统计回复数，切集后旧请求不覆盖新结果', (tester) async {
    final slow = Completer<http.Response>();
    final paths = <String>[];
    final api = EpisodeDiscussions(
      createClient: () => MockClient((r) async {
        paths.add(r.url.path);
        if (r.url.path.contains('808')) {
          if (paths.length > 1) return slow.future;
          return ok([
            post(12, '旧评论', 30),
            post(13, '新评论', 40, replies: [post(14, '回复内容', 41)]),
          ]);
        }
        return ok([post(25, '第二集评论', 50)]);
      }),
    );
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(284, 400);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EpisodeComments(
            subjectId: 12,
            current: 1,
            knownId: 0,
            eligible: const [1, 2],
            hasSourceList: true,
            episodes: Future.value(eps),
            discussions: api,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('共 3 条'), findsOneWidget);
    expect(find.text('回复内容'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('新评论')).dy,
      lessThan(tester.getTopLeft(find.text('旧评论')).dy),
    );
    await tester.tap(find.text('最早'));
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.text('旧评论')).dy,
      lessThan(tester.getTopLeft(find.text('新评论')).dy),
    );
    await tester.tap(find.byTooltip('刷新分集评论'));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('discussion-episode')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.textContaining('结局').last);
    await tester.pumpAndSettle();
    expect(find.text('第二集评论'), findsOneWidget);
    slow.complete(ok([post(44, '迟到的第一集', 20)]));
    await tester.pumpAndSettle();
    expect(find.text('迟到的第一集'), findsNothing);
    expect(find.text('共 1 条'), findsOneWidget);
    expect(paths.last, '/p1/episodes/811/comments');
    expect(tester.takeException(), isNull);
  });

  testWidgets('Windows 宽屏侧栏查看评论不会替换视频和选集入口', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 700);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        home: PlayerPage(
          subject: const Subject(id: 46, name: '测试'),
          episodeTitle: '第一集',
          episodeSort: 1,
          episodeId: 808,
          bangumiEpisodes: Future.value(eps),
          episodes: const [
            PlayerEpisodeOption(sort: 1, title: '第一集', pageUrl: 'one'),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(GridView), findsOneWidget);
    await tester.tap(find.text('分集评论'));
    await tester.pumpAndSettle();
    expect(find.byType(EpisodeComments), findsOneWidget);
    expect(
      tester.getTopLeft(find.byType(EpisodeComments)).dx,
      greaterThan(850),
    );
    await tester.tap(find.text('选集'));
    await tester.pumpAndSettle();
    expect(find.byType(GridView), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));

  for (final size in [const Size(320, 640), const Size(844, 390)]) {
    testWidgets(
      '播放页 $size 按需显示分集评论，右侧面板退出后留在播放器',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.pumpWidget(
          MaterialApp(
            home: PlayerPage(
              subject: const Subject(id: 46, name: '测试动画'),
              episodeTitle: '第一集',
              episodeSort: 1,
              episodeId: 808,
              bangumiEpisodes: Future.value(eps),
              episodes: const [
                PlayerEpisodeOption(sort: 1, title: '第一集', pageUrl: 'one'),
                PlayerEpisodeOption(sort: 2, title: '第二集', pageUrl: 'two'),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(EpisodeComments), findsNothing);
        await tester.tap(find.byTooltip('分集评论'));
        await tester.pumpAndSettle();
        expect(find.byType(EpisodeComments), findsOneWidget);
        expect(
          tester.getRect(find.byType(EpisodeComments)).right,
          closeTo(size.width, 1),
        );
        expect(find.textContaining('播放中'), findsOneWidget);
        await tester.tap(find.byTooltip('关闭评论'));
        await tester.pumpAndSettle();
        expect(find.byType(PlayerPage), findsOneWidget);
        expect(find.byType(EpisodeComments), findsNothing);
        if (size.height > size.width) {
          await tester.tap(find.text('分集评论'));
          await tester.pumpAndSettle();
          expect(find.byType(EpisodeComments), findsOneWidget);
          expect(find.byType(GridView), findsNothing);
          await tester.tap(find.text('选集'));
          await tester.pumpAndSettle();
          expect(find.byType(EpisodeComments), findsNothing);
          expect(find.byType(GridView), findsOneWidget);
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.android,
        TargetPlatform.iOS,
      }),
    );
  }

  testWidgets('分集目录晚到时补齐可选集，不丢失已知当前集评论', (tester) async {
    final catalog = Completer<List<Episode>>();
    final reads = <String>[];
    final api = EpisodeDiscussions(
      createClient: () => MockClient((r) async {
        reads.add(r.url.path);
        return ok([post(1, '第一集的评论', 10)]);
      }),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EpisodeComments(
            subjectId: 46,
            knownId: 808,
            current: 1,
            eligible: const [1, 2],
            hasSourceList: true,
            episodes: catalog.future,
            discussions: api,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 7));
    await tester.pump();
    expect(find.text('第一集的评论'), findsOneWidget);
    catalog.complete(eps);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('discussion-episode')));
    await tester.pumpAndSettle();
    expect(find.textContaining('结局'), findsWidgets);
    expect(reads, ['/p1/episodes/808/comments']);
  });

  testWidgets('线路可匹配的分集更新时重新绑定评论', (tester) async {
    final catalog = Future.value(eps);
    final api = EpisodeDiscussions(
      createClient: () => MockClient((r) async {
        return ok([post(1, '线路正片', 10)]);
      }),
    );
    Widget page(List<int> eligible) => MaterialApp(
      home: Scaffold(
        body: EpisodeComments(
          subjectId: 46,
          knownId: 0,
          current: 1,
          eligible: eligible,
          hasSourceList: true,
          episodes: catalog,
          discussions: api,
        ),
      ),
    );
    await tester.pumpWidget(page([]));
    await tester.pumpAndSettle();
    expect(find.textContaining('无法匹配'), findsOneWidget);
    await tester.pumpWidget(page([1, 2]));
    await tester.pumpAndSettle();
    expect(find.text('线路正片'), findsOneWidget);
  });

  testWidgets('大陆主线路阻塞时提前启用备用线路，迟到结果不覆盖评论', (tester) async {
    final stalled = Completer<http.Response>();
    final hosts = <String>[];
    final sent = <http.Request>[];
    final api = EpisodeDiscussions(
      createClient: () => MockClient((r) async {
        hosts.add(r.url.host);
        sent.add(r);
        if (hosts.length == 1) return stalled.future;
        return ok([post(99, '备用结果', 9)]);
      }),
    );
    final result = api.load(808);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1900));
    expect((await result).single.post!.text, '备用结果');
    expect(hosts, ['bgm.kchan.top', 'api.kchan.top']);
    expect(
      sent.any(
        (r) => r.followRedirects || r.headers.containsKey('Authorization'),
      ),
      isFalse,
    );
    stalled.complete(ok([post(99, '迟到的旧结果', 1)]));
    await tester.pumpAndSettle();
    expect((await api.load(808)).single.post!.text, '备用结果');
  });

  testWidgets('分集评论持续传输 24 秒时不会被整包超时截断', (tester) async {
    final api = EpisodeDiscussions(
      createClient: () => MockClient.streaming((request, body) async {
        if (request.url.host != 'bgm.kchan.top') {
          return http.StreamedResponse(const Stream.empty(), 503);
        }
        Stream<List<int>> chunks() async* {
          final bytes = utf8.encode(jsonEncode([post(88, '评论完整', 11)]));
          for (final part in [
            bytes.sublist(0, 20),
            bytes.sublist(20, 40),
            bytes.sublist(40),
          ]) {
            await Future<void>.delayed(const Duration(seconds: 8));
            yield part;
          }
        }

        return http.StreamedResponse(chunks(), 200);
      }),
    );
    final result = api.load(808);
    await tester.pump();
    for (int i = 0; i < 3; i++) {
      await tester.pump(const Duration(seconds: 8));
    }
    expect((await result).single.post!.text, '评论完整');
  });

  test('表情文件名与 Bangumi 各套编号一致，未知代码仍是原文', () {
    for (final e in const {
      '(bgm01)': 'bgm/01.png',
      '(bgm11)': 'bgm/11.gif',
      '(BGM24)': 'tv/01.gif',
      '(bgm038)': 'tv/15.gif',
      '(bgm125)': 'tv/102.gif',
      '(bgm238)': 'tv_vs/bgm_238.png',
      '(bgm500)': 'tv_500/bgm_500.gif',
      '(bgm529)': 'tv_500/bgm_529.png',
      '(musume_03)': 'musume/musume_03.gif',
      '(blake_98)': 'blake/blake_98.gif',
      '(=w=)': '2.gif',
      '(=W=)': '7.gif',
      '(LOL)': '16.gif',
    }.entries) {
      expect(bangumiStickerPath(e.key), '/img/smiles/${e.value}');
    }
    for (final code in [
      '(bgm0)',
      '(bgm126)',
      '(musume_98)',
      '(bgm999)',
      '(nice)',
    ]) {
      expect(bangumiStickerPath(code), isNull);
    }
  });
  test('图片支持中文路径及协议补全，拒绝本地资源、凭据和非网页地址', () {
    expect(
      commentImageUri('http://pic.example.org/测试.png')?.pathSegments.last,
      '测试.png',
    );
    expect(
      commentImageUri('//pic.example.org/a.png?x=1&amp;y=2')?.toString(),
      'https://pic.example.org/a.png?x=1&y=2',
    );
    for (final url in [
      'data:text/html,1',
      'file:///t',
      'https://127.0.0.1/x',
      'http://[::1]/x',
      'https://name:pass@pic.example.org/i',
      'https://user.local/x',
      'https://localhost/a',
      'https://pic.example.org:8888/i',
    ]) {
      expect(commentImageUri(url), isNull, reason: url);
    }
  });

  testWidgets('窄屏分集主贴和回复显示表情、大小写与带尺寸的图片，可放大关闭', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(284, 620);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawColor(Colors.blue, BlendMode.src);
    final picture = recorder.endRecording();
    final sample = picture.toImageSync(100, 40);
    picture.dispose();
    for (final url in [
      'https://lain.bgm.tv/img/smiles/tv/15.gif',
      'https://pic.example.org/example.jpg',
      'https://pic.example.org/b.png',
    ]) {
      final key = CommentImage(Uri.parse(url));
      imageCache.putIfAbsent(
        key,
        () => OneFrameImageStreamCompleter(
          Future.value(ImageInfo(image: sample.clone())),
        ),
      );
      addTearDown(() => imageCache.evict(key));
    }
    sample.dispose();
    final api = EpisodeDiscussions(
      createClient: () => MockClient(
        (r) async => ok([
          post(
            12,
            '看这里(bgm38)[IMG]https://pic.example.org/example.jpg[/IMG]',
            30,
            replies: [
              post(13, '再看[img=176,99]https://pic.example.org/b.png[/img]', 40),
            ],
          ),
        ]),
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EpisodeComments(
            subjectId: 12,
            current: 1,
            knownId: 808,
            eligible: const [1, 2],
            hasSourceList: true,
            episodes: Future.value(eps),
            discussions: api,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(BangumiCommentContent), findsNWidgets(2));
    final images = find.byWidgetPredicate(
      (w) => w is Image && w.image is CommentImage,
    );
    expect(images, findsNWidgets(3));
    expect(find.textContaining('[img', findRichText: true), findsNothing);
    expect(find.textContaining('看这里', findRichText: true), findsOneWidget);
    await tester.tap(images.at(1));
    await tester.pumpAndSettle();
    expect(find.byType(InteractiveViewer), findsOneWidget);
    await tester.tap(find.byTooltip('关闭图片'));
    await tester.pumpAndSettle();
    expect(find.byType(InteractiveViewer), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
