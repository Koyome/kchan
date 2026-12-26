import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/danmaku_source.dart';
import 'package:kchan/api/kazumi_rules.dart';
import 'package:kchan/api/player_backend.dart';
import 'package:kchan/models.dart';
import 'package:kchan/pages/player_page.dart';
import 'package:kchan/widgets/danmaku_layer.dart';
import 'package:kchan/widgets/player_timeline.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

const _surface = Key('native-video-surface');

class _NativePlayer extends VideoPlayerPlatform {
  int opened = 0;
  final sources = <String?>[];
  Completer<void>? oldRelease;
  int? stuckPlayer;
  int plays = 0;
  final events = <int, StreamController<VideoEvent>>{};
  final rates = <(int, double)>[];
  final seeks = <(int, Duration)>[];
  final positions = <int, Duration>{};

  @override
  Future<void> init() async {}

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    sources.add(options.dataSource.uri);
    return ++opened;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) {
    final bus = StreamController<VideoEvent>(onCancel: () async {}, sync: true);
    events[playerId] = bus;
    scheduleMicrotask(
      () => bus.add(
        VideoEvent(
          eventType: VideoEventType.initialized,
          duration: const Duration(minutes: 24),
          size: const Size(1920, 1080),
        ),
      ),
    );
    return bus.stream;
  }

  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      const ColoredBox(key: _surface, color: Color(0xff808080));

  @override
  Future<void> play(int playerId) async {
    plays++;
  }

  @override
  Future<void> pause(int playerId) async {}

  @override
  Future<void> dispose(int playerId) async {
    unawaited(events.remove(playerId)?.close());
    if (playerId == 1) await oldRelease?.future;
  }

  @override
  Future<void> seekTo(int playerId, Duration position) async {
    seeks.add((playerId, position));
    positions[playerId] = position;
  }

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {
    rates.add((playerId, speed));
  }

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<Duration> getPosition(int playerId) async {
    if (stuckPlayer == playerId) return const Duration(seconds: 2);
    return positions[playerId] =
        (positions[playerId] ?? const Duration(seconds: 12)) +
        const Duration(milliseconds: 150);
  }
}

void main() {
  testWidgets('阴影只在控制栏出现时衬托上下按钮，画面中央亮度和黑边不变', (tester) async {
    final old = VideoPlayerPlatform.instance;
    final ready = mediaKitReady;
    VideoPlayerPlatform.instance = _NativePlayer();
    mediaKitReady = false;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(900, 360);
    final frame = GlobalKey();
    try {
      await tester.pumpWidget(
        MaterialApp(
          home: RepaintBoundary(
            key: frame,
            child: PlayerPage(
              subject: Subject.fromJson({'id': 1, 'name': '灰度测试'}),
              episodeTitle: '第 1 集',
              episodeSort: 1,
              playUrl: 'https://media.example/video.mp4',
              offline: true,
            ),
          ),
        ),
      );
      // 等待首次播放的快捷键提示和控制栏自动收起。
      for (var tick = 0; tick < 34; tick++) {
        await tester.pump(const Duration(milliseconds: 250));
      }
      for (final x in [10.0, 890.0, 10.0]) {
        await tester.tapAt(Offset(x, 180));
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump();
        expect(
          find.byType(PlayerTimeline),
          x == 10 ? findsOneWidget : findsNothing,
        );
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(frame),
        );
        final colors = await tester.runAsync(() async {
          final image = await boundary.toImage();
          try {
            final bytes = (await image.toByteData(
              format: ui.ImageByteFormat.rawRgba,
            ))!;
            int rgb(int x, [int y = 180]) =>
                bytes.getUint32((y * image.width + x) * 4) >> 8;
            // 900×360 的播放器中，16:9 的画面从 x=130 到 x=769。
            return [
              for (final px in [120, 135, 450, 765, 780]) rgb(px),
              rgb(450, 2),
              rgb(450, 358),
            ];
          } finally {
            image.dispose();
          }
        });
        expect(colors!.take(5), [0, 0x808080, 0x808080, 0x808080, 0]);
        for (final edge in colors.skip(5)) {
          if (x == 10) {
            expect(edge, inInclusiveRange(0x303030, 0x505050));
          } else {
            expect(edge, 0x808080);
          }
        }
      }
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      VideoPlayerPlatform.instance = old;
      mediaKitReady = ready;
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    }
  });

  for (final scenario in [
    'Giri',
    'HLS',
    'release',
    'pause',
    'lostPlay',
    'pauseNext',
  ]) {
    final delayedRelease = scenario == 'release';
    final paused = scenario == 'pause';
    final hls = scenario == 'HLS';
    testWidgets(
      switch (scenario) {
        'lostPlay' => 'Giri 切到下一集后内核静默暂停，原地继续且只补一次播放指令',
        'pauseNext' => '新集开始时手动暂停，播放器维持暂停',
        'release' => '切集时旧内核释放卡住不能阻塞新集，迟到的释放不影响播放',
        'pause' => '手动暂停超过卡死窗口不自动启动，正常播放不重载',
        _ => '$scenario 自动下一集卡在缓冲且没有报错，保留新集进度并只恢复一次',
      },
      (tester) async {
        final prior = VideoPlayerPlatform.instance;
        final ready = mediaKitReady;
        final native = _NativePlayer();
        VideoPlayerPlatform.instance = native;
        mediaKitReady = false;
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(900, 440);
        const first = 'https://cdn.test/episode1.mp4';
        final second = hls
            ? 'https://cdn.test/episode2.m3u8'
            : 'https://ana.girigirilove.com/episode2.mp4';
        const wrapper =
            'https://pl.girigirilove.com/addons/aplyer/atom.php?url=';
        Future<void> advance(int ticks) async {
          for (var i = 0; i < ticks; i++) {
            await tester.pump(const Duration(milliseconds: 250));
          }
        }

        try {
          await tester.pumpWidget(
            MaterialApp(
              home: PlayerPage(
                subject: Subject.fromJson({'id': 29, 'name': '切集测试'}),
                episodeTitle: '第 1 集',
                episodeSort: 1,
                rule: KazumiRule(
                  api: '9',
                  name: hls ? 'xfdm' : 'giriGiriLove',
                  baseURL: 'https://example.test/',
                ),
                playUrl: first,
                pageUrl: first,
                // Use the real resolver with a simulated video backend, no external I/O.
                offline: true,
                episodes: [
                  const PlayerEpisodeOption(
                    sort: 1,
                    title: '第 1 集',
                    pageUrl: first,
                  ),
                  PlayerEpisodeOption(
                    sort: 2,
                    title: '第 2 集',
                    pageUrl: hls ? second : '$wrapper$second',
                  ),
                ],
              ),
            ),
          );
          await advance(3);
          expect(native.opened, 1);
          if (paused) {
            await tester.tap(find.byTooltip('暂停'));
            await advance(85);
            expect(native.sources, [first]);
            expect(native.plays, 1);
            expect(native.seeks, isEmpty);
            return;
          }
          if (delayedRelease) {
            native.oldRelease = Completer<void>();
            await tester.tap(find.byTooltip('下一集 (N)'));
            await advance(28);
          } else {
            native.stuckPlayer = 2;
            native.positions[1] = const Duration(minutes: 23, seconds: 59);
            await advance(1);
            native.events[1]!.add(
              VideoEvent(eventType: VideoEventType.completed),
            );
            if (scenario == 'lostPlay' || scenario == 'pauseNext') {
              for (var i = 0; i < 18 && native.plays < 2; i++) {
                await advance(1);
              }
              await advance(1);
              expect(native.sources, [first, second]);
              expect(native.plays, 2);
              if (scenario == 'pauseNext') {
                if (find.byTooltip('暂停').evaluate().isEmpty) {
                  await tester.tapAt(const Offset(450, 220));
                  await advance(2);
                }
                await tester.tap(find.byTooltip('暂停'));
              } else {
                native.events[2]!.add(
                  VideoEvent(
                    eventType: VideoEventType.isPlayingStateUpdate,
                    isPlaying: false,
                  ),
                );
              }
              await advance(18);
              final plays = scenario == 'pauseNext' ? 2 : 3;
              expect(native.plays, plays);
              native.stuckPlayer = null;
              await advance(80);
              expect(native.plays, plays);
              expect(native.sources, [first, second]);
              // video_player seeks the previous instance to its end at EOF.
              expect(native.seeks.where((seek) => seek.$1 == 2), isEmpty);
              return;
            }
            await advance(14);
          }
          expect(native.sources, [first, second]);
          expect(native.plays, 2);
          if (delayedRelease) {
            native.oldRelease!.complete();
            // A short buffer that clears on its own must not reopen the player.
            native.stuckPlayer = 2;
            native.events[2]!.add(
              VideoEvent(eventType: VideoEventType.bufferingStart),
            );
            await advance(32);
            native.stuckPlayer = null;
            native.events[2]!.add(
              VideoEvent(eventType: VideoEventType.bufferingEnd),
            );
          } else {
            native.events[2]!.add(
              VideoEvent(eventType: VideoEventType.bufferingStart),
            );
          }
          await advance(72);
          expect(
            native.sources,
            delayedRelease ? [first, second] : [first, second, second],
          );
          if (!delayedRelease) {
            expect(
              native.seeks.where((s) => s.$1 == 3).single.$2,
              const Duration(seconds: 2),
            );
          }
          await advance(72);
          expect(native.events.keys, [delayedRelease ? 2 : 3]);
          expect(native.opened, delayedRelease ? 2 : 3);
          expect(tester.takeException(), isNull);
        } finally {
          if (native.oldRelease?.isCompleted == false) {
            native.oldRelease!.complete();
          }
          await tester.pumpWidget(const SizedBox.shrink());
          await advance(36);
          VideoPlayerPlatform.instance = prior;
          mediaKitReady = ready;
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        }
      },
    );
  }

  testWidgets(
    '播放页打开弹幕面板保持视频实例，中断自动重载后能拖动及长按倍速',
    (tester) async {
      final oldPlatform = VideoPlayerPlatform.instance;
      final wasReady = mediaKitReady;
      final native = _NativePlayer();
      VideoPlayerPlatform.instance = native;
      mediaKitReady = false;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(() {
        VideoPlayerPlatform.instance = oldPlatform;
        mediaKitReady = wasReady;
        tester.view.resetDevicePixelRatio();
        tester.view.resetPhysicalSize();
      });

      try {
        await tester.pumpWidget(
          MaterialApp(
            home: PlayerPage(
              subject: Subject.fromJson({'id': 1, 'name': '测试番剧'}),
              episodeTitle: '测试剧集',
              episodeSort: 1,
              playUrl: 'https://media.example/video.mp4',
              offline: true,
              offlineDanmaku: const [
                DanmakuItem(
                  timeMs: 1380000,
                  text: '测试',
                  mode: DanmakuMode.scroll,
                  color: 0xffffff,
                ),
              ],
              crossEpisode: (_, __) async => false,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(_surface), findsOneWidget);
        expect(native.opened, 1);
        expect(native.plays, 1);
        expect(find.byTooltip('弹幕设置'), findsOneWidget);
        await tester.tap(find.byTooltip('弹幕设置'));
        await tester.pumpAndSettle();
        expect(find.byType(Slider), findsAtLeastNWidgets(2));
        expect(find.text('切换弹幕源'), findsNothing);
        expect(find.byTooltip('发弹幕'), findsNothing);
        await tester.tap(find.byTooltip('关闭'));
        await tester.pumpAndSettle();
        expect(native.opened, 1);
        await tester.pump(const Duration(milliseconds: 500));
        native.events[1]!.addError(
          PlatformException(code: 'videoError', message: '流中断'),
        );
        await tester.pump();
        for (var tick = 0; tick < 32; tick++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        await tester.pumpAndSettle();
        expect(native.opened, 2);
        expect(native.events.keys, [2]);
        expect(native.plays, 2);
        expect(find.byKey(_surface), findsOneWidget);
        final before = native.seeks.length;
        expect(before, 1);
        expect(native.seeks.single.$1, 2);
        final timeline = find
            .descendant(
              of: find.byType(PlayerTimeline),
              matching: find.byType(GestureDetector),
            )
            .first;
        final bar = tester.getRect(timeline);
        final drag = await tester.startGesture(
          bar.centerLeft + const Offset(10, 0),
        );
        await drag.moveTo(bar.center);
        await tester.pump();
        await drag.moveTo(bar.centerRight - const Offset(40, 0));
        await drag.up();
        await tester.pumpAndSettle();
        expect(native.seeks.length, before + 1);
        expect(native.seeks.last.$1, 2);
        expect(native.seeks.last.$2.inMinutes, greaterThan(15));
        for (var tick = 0; tick < 4; tick++) {
          await tester.pump(const Duration(milliseconds: 150));
        }
        tester.view.physicalSize = const Size(900, 360);
        tester.view.padding = const FakeViewPadding(left: 44, right: 32, bottom: 21);
        addTearDown(tester.view.resetPadding);
        await tester.pumpAndSettle();
        final area = tester.getRect(
          find.byKey(const ValueKey('player-gesture-area')),
        );
        final picture = tester.getRect(find.byKey(_surface));
        expect(area.width, greaterThan(picture.width));
        expect(tester.getRect(find.byType(DanmakuLayer)), area);
        if (find.byTooltip('上一集 (P)').evaluate().isEmpty) {
          await tester.tapAt(area.centerLeft + const Offset(20, 0));
          await tester.pump(const Duration(milliseconds: 350));
          await tester.pump();
        }
        expect(
          tester.getCenter(find.byTooltip('上一集 (P)')).dx,
          lessThan(tester.getCenter(find.byTooltip('下一集 (N)')).dx),
        );
        expect(
          tester.getCenter(find.byTooltip('下一集 (N)')).dx,
          lessThan(tester.getCenter(find.byTooltip('快退 10 秒 (←)')).dx),
        );
        final controls = find.byKey(const ValueKey('player-control-layer'));
        expect(area, const Rect.fromLTWH(0, 0, 900, 360));
        expect(tester.getRect(controls), area);
        expect(tester.getRect(find.byType(PlayerTimeline)).left, 44 + 12);
        expect(tester.getRect(find.byType(PlayerTimeline)).right, 900 - 32 - 12);
        expect(tester.getRect(find.byTooltip('返回')).left, greaterThanOrEqualTo(44));
        await tester.tapAt(area.centerRight - const Offset(16, 0));
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump();
        expect(find.byType(PlayerTimeline), findsNothing);
        expect(tester.getRect(find.byKey(_surface)), picture);
        expect(tester.getRect(find.byType(DanmakuLayer)), area);
        expect(native.opened, 2);
        final hold = await tester.startGesture(
          area.centerLeft + const Offset(22, 0),
        );
        await tester.pump(const Duration(milliseconds: 600));
        await tester.pump(const Duration(milliseconds: 800));
        await tester.pump();
        expect(native.rates.last, (2, 2.0));
        await hold.up();
        await tester.pumpAndSettle();
        expect(native.rates.last, (2, 1.0));
        expect(native.seeks.length, before + 1);
        final scrub = await tester.startGesture(
          area.centerRight - const Offset(14, 0),
        );
        await scrub.moveBy(const Offset(-36, 0));
        await tester.pump();
        await scrub.moveBy(const Offset(-60, 0));
        await scrub.up();
        await tester.pumpAndSettle();
        expect(native.seeks.length, before + 2);
        expect(native.opened, 2);
        expect(native.plays, 2);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      }
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );
}
