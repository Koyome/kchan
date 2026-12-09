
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

  @override
  Future<void> init() async {}

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async => ++opened;

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => Stream.value(VideoEvent(
    eventType: VideoEventType.initialized,
    duration: const Duration(minutes: 24),
    size: const Size(1920, 1080),
  ));

  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      const ColoredBox(key: _surface, color: Colors.black);

  @override
  Future<void> play(int playerId) async { plays++; }

  @override
  Future<void> pause(int playerId) async {}

  @override
  Future<void> dispose(int playerId) async {}

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<Duration> getPosition(int playerId) async => const Duration(seconds: 12);
}

void main() {
  testWidgets(
    'native playback keeps the super-resolution entry in portrait and landscape',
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
        await tester.pumpWidget(MaterialApp(home: PlayerPage(
          subject: Subject.fromJson({'id': 1, 'name': '测试番剧'}),
          episodeTitle: '测试剧集',
          episodeSort: 1,
          playUrl: 'https://media.example/video.mp4',
          offline: true,
        )));
        await tester.pumpAndSettle();
        expect(find.byKey(_surface), findsOneWidget);
        expect(native.opened, 1);
        expect(native.plays, 1);
        expect(find.byTooltip('超分'), findsOneWidget);

        tester.view.physicalSize = const Size(844, 390);
        await tester.pumpAndSettle();
        expect(find.byTooltip('超分'), findsOneWidget);
        await tester.tap(find.byTooltip('超分'));
        await tester.pumpAndSettle();
        expect(find.text('实时超分辨率 · Anime4K'), findsOneWidget);
        final option = tester.widget<ChoiceChip>(
          find.widgetWithText(ChoiceChip, '效率档'),
        );
        expect(option.onSelected, isNull);
        expect(find.byKey(_surface), findsOneWidget);
        expect(native.opened, 1);
        expect(native.plays, 1);
        expect(tester.takeException(), isNull);
        Navigator.of(tester.element(find.byType(ChoiceChip).first)).pop();
        await tester.pumpAndSettle();
        mediaKitReady = true;
        await tester.tap(find.byTooltip('超分'));
        await tester.pumpAndSettle();
        expect(
          tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '效率档')).onSelected,
          isNotNull,
        );
        expect(native.opened, 1);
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
