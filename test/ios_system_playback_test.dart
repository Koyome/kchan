import 'dart:async';
import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/ios_system_playback.dart';
import 'package:kchan/models.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('me.koyome.kchan/ios_system_playback');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const subject = Subject(id: 0, nameCn: '番剧');
  final sent = <MethodCall>[];
  final received = <(String, int, int?)>[];

  setUp(() {
    sent.clear();
    received.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      sent.add(call);
      return null;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  IosSystemPlayback player() =>
      IosSystemPlayback(subject, (action, generation, position) async {
        received.add((action, generation, position));
      });

  IosPlaybackSnapshot snapshot(int position, {bool playing = true}) => (
    episode: '第 1 集 · 剧集标题',
    positionMs: position,
    durationMs: 10000,
    speed: 1,
    playing: playing,
    buffering: false,
    canNext: true,
    canPrevious: false,
  );

  Future<void> command(
    int owner,
    int generation, {
    String action = 'seek',
  }) async {
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(
        MethodCall(action, {
          'owner': owner,
          'generation': generation,
          'positionMs': 5000,
        }),
      ),
      (_) {},
    );
  }

  test('publishes metadata, significant seek, pause and replay', () async {
    final playback = player();
    addTearDown(playback.clear);
    await playback.prepare(1);
    playback.sync(snapshot(0));
    playback.sync(snapshot(0));
    playback.sync(snapshot(5000));
    playback.sync(snapshot(5000, playing: false));
    playback.finish();
    playback.sync(snapshot(0, playing: false));
    playback.sync(snapshot(0));

    expect(sent.map((call) => call.method), [
      'prepare',
      'sync',
      'sync',
      'sync',
      'clear',
      'prepare',
      'sync',
    ]);
    final info = sent[1].arguments as Map;
    expect(info['title'], '番剧');
    expect(info['episode'], '第 1 集 · 剧集标题');
    expect(info['canPrevious'], isFalse);
    expect(sent[2].arguments['positionMs'], 5000);
    expect(sent[3].arguments['playing'], isFalse);
  });

  test(
    'ignores controls from a previous player or suspended episode',
    () async {
      final old = player();
      final current = player();
      addTearDown(current.clear);
      addTearDown(old.clear);
      await old.prepare(1);
      final oldOwner = sent.last.arguments['owner'] as int;
      await current.prepare(1);
      final owner = sent.last.arguments['owner'] as int;
      old.clear();
      await command(oldOwner, 1);
      await command(owner, 1);
      current.suspend();
      await command(owner, 1);
      await current.prepare(2);
      await command(owner, 1);
      await command(owner, 2, action: 'previous');
      expect(received, [('seek', 1, 5000), ('previous', 2, 5000)]);
    },
  );

  testWidgets('sends the loaded poster bytes once per playback session', (
    tester,
  ) async {
    final poster = MemoryImage(
      File('assets/icon/app_icon.png').readAsBytesSync(),
    );
    final playback = IosSystemPlayback(
      subject,
      (_, _, _) async {},
      poster: poster,
    );
    addTearDown(playback.clear);

    final bytes = await tester.runAsync(() async {
      final delivered = Completer<Uint8List>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        sent.add(call);
        if (call.method == 'artwork' && !delivered.isCompleted) {
          delivered.complete(call.arguments['artwork'] as Uint8List);
        }
        return null;
      });
      await playback.prepare(10);
      playback.sync(snapshot(0));
      final bytes = await delivered.future.timeout(const Duration(seconds: 6));
      playback.suspend();
      await playback.prepare(11);
      playback.sync(snapshot(0));
      return bytes;
    });
    expect(bytes, isNotNull);
    expect(bytes!.take(8), [137, 80, 78, 71, 13, 10, 26, 10]);
    expect(sent.where((call) => call.method == 'artwork'), hasLength(1));
  });
}
