import 'package:kchan/api/danmaku_source.dart';
import 'package:kchan/widgets/danmaku_layer.dart';
import 'dart:async';
import 'package:flutter/services.dart';
import 'package:kchan/widgets/player_timeline.dart';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/player_backend.dart';
import 'package:kchan/models.dart';
import 'package:kchan/pages/player_page.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

const _surface = Key('native-video-surface');

class _NativePlayer extends VideoPlayerPlatform {
  int opened = 0;
  int plays = 0;
  final events = <int, StreamController<VideoEvent>>{};
  final rates = <(int, double)>[];
  final seeks = <(int, Duration)>[];
  final positions = <int, Duration>{};

  @override
  Future<void> init() async {}

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async =>
      ++opened;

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
      const ColoredBox(key: _surface, color: Colors.black);

  @override
  Future<void> play(int playerId) async {
    plays++;
  }

  @override
  Future<void> pause(int playerId) async {}

  @override
  Future<void> dispose(int playerId) async {
    unawaited(events.remove(playerId)?.close());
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
    return positions[playerId] =
        (positions[playerId] ?? const Duration(seconds: 12)) +
        const Duration(milliseconds: 150);
  }
}

void main() {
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
