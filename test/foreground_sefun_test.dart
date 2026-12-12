import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/kazumi_rules.dart';
import 'package:kchan/api/play_resolver.dart';
import 'package:kchan/api/playback_motion.dart';
import 'package:kchan/api/resolve_gate.dart';
import 'package:kchan/api/sefun_playback.dart';

const primary = 'https://www.7sefun.top/vodplay/32644-1-3.html';
const backup = 'https://www.7sefun.top/vodplay/32644-2-3.html';
const rule = KazumiRule(
  api: '4',
  name: '7sefun',
  baseURL: 'https://www.7sefun.top/',
);

class _Web implements WebViewResolver {
  final urls = <String>[];
  final budgets = <Duration>[];
  int failures = 0;
  @override
  bool get available => true;
  @override
  Future<ResolvedStream> resolve(
    String url, {
    String referer = '',
    bool legacy = false,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    urls.add(url);
    budgets.add(timeout);
    if (urls.length <= failures) {
      throw const TransientPlaybackException('no media');
    }
    return const ResolvedStream(url: 'https://cdn.test/file.mp4');
  }
}

void main() {
  setUp(ResolveGate.instance.resetForTest);
  tearDown(ResolveGate.instance.resetForTest);
  test('only same-episode cataloged roads from this source are accepted', () {
    expect(SefunEpisodePlan.preferForAutoStart(primary, backup), isTrue);
    expect(SefunEpisodePlan.preferForAutoStart(backup, primary), isFalse);
    expect(
      SefunEpisodePlan.preferForAutoStart(
        primary,
        backup.replaceFirst('-3.', '-1.'),
      ),
      isFalse,
    );
    final plan = SefunEpisodePlan(primary, [
      primary,
      '$backup?ep=4',
      '$backup#fragment',
      backup.replaceFirst('32644', '32645'),
      backup.replaceFirst('-3.', '-4.'),
      backup.replaceFirst('www.', 'bad.'),
      backup.replaceFirst('https:', 'http:'),
      backup.replaceFirst('.top/', '.top:8080/'),
      backup.replaceFirst('//', '//user@'),
    ]);
    plan.retry();
    expect(plan.selected, primary);
    plan.consider(backup);
    plan.retry();
    expect(plan.selected, backup);
  });

  test('only known progressive files skip extra redirect probes', () {
    const file = 'https://cloudcube.telecomjs.com/episodes/file.mp4?key=abc';
    expect(isSefunDirectFile(file), isTrue);
    expect(isSefunDirectFile(file.replaceFirst('mp4', 'm3u8')), isFalse);
    expect(
      isSefunDirectFile(file.replaceFirst('.com/', '.com.example/')),
      isFalse,
    );
    expect(
      isSefunDirectFile('https://cloudcube.telecomjs.com/?src=file.mp4'),
      isFalse,
    );
    expect(
      isSefunDirectFile('https://name.obs.cn-jssz1.ctyun.cn/movie.MP4'),
      isTrue,
    );
  });

  for (final failures in [0, 1, 2]) {
    test(
      'Sefun has a single deadline and one fallback after $failures failures',
      () async {
        final plan = SefunEpisodePlan(primary, [backup]);
        final web = _Web()..failures = failures;
        final request = PlayResolver(webview: web, sefunPlan: plan)
            .resolveEpisode(
              episodeUrl: primary,
              rule: rule,
              webviewTimeout: const Duration(seconds: 18),
            );
        if (failures == 2) {
          await expectLater(request, throwsA(isA<ResolveException>()));
        } else {
          expect((await request).url, 'https://cdn.test/file.mp4');
        }
        expect(web.urls, [primary, if (failures > 0) backup]);
        expect(web.budgets.first, const Duration(seconds: 7));
        expect(web.budgets.last <= const Duration(seconds: 18), isTrue);
      },
    );
  }

  late ForegroundPlaybackRecovery recovery;
  late bool active, buffering;
  late int plays, seeks, restarts;
  late Duration position;
  void watch({Completer<void>? blocked, Duration? restored}) {
    recovery.watch(
      active: () => active,
      position: () => position,
      buffering: () => buffering,
      seek: () async {
        seeks++;
        if (restored != null) position = restored;
        if (blocked != null) await blocked.future;
      },
      play: () async {
        plays++;
      },
      restart: () {
        restarts++;
      },
    );
  }

  setUp(() {
    recovery = ForegroundPlaybackRecovery();
    active = true;
    buffering = false;
    position = const Duration(minutes: 12);
    plays = seeks = restarts = 0;
  });
  tearDown(() => recovery.cancel());

  testWidgets('progressing video never gets a seek or an extra play', (
    tester,
  ) async {
    watch();
    position += const Duration(milliseconds: 250);
    await tester.pump(const Duration(seconds: 10));
    expect([seeks, plays, restarts], [0, 0, 0]);
  });
  testWidgets(
    'stalled play is nudged then restarted once only if still stuck',
    (tester) async {
      watch();
      await tester.pump(const Duration(milliseconds: 1600));
      expect([seeks, plays, restarts], [1, 1, 0]);
      await tester.pump(const Duration(seconds: 12));
      expect(restarts, 1);
    },
  );
  testWidgets('a restored timestamp alone does not imply playback motion', (
    tester,
  ) async {
    position = Duration.zero;
    watch(restored: const Duration(minutes: 12));
    await tester.pump(const Duration(seconds: 2));
    expect(position, const Duration(minutes: 12));
    await tester.pump(const Duration(seconds: 5));
    expect([seeks, plays, restarts], [1, 1, 1]);
  });
  testWidgets('a recovered player is not restarted', (tester) async {
    watch();
    await tester.pump(const Duration(seconds: 2));
    position += const Duration(seconds: 1);
    await tester.pump(const Duration(seconds: 10));
    expect([seeks, plays, restarts], [1, 1, 0]);
  });
  testWidgets('pause, seek or switching controller invalidates late play', (
    tester,
  ) async {
    final seek = Completer<void>();
    watch(blocked: seek);
    await tester.pump(const Duration(seconds: 2));
    recovery.cancel();
    seek.complete();
    await tester.pump(const Duration(seconds: 10));
    expect([seeks, plays, restarts], [1, 0, 0]);
    watch();
    active = false;
    await tester.pump(const Duration(seconds: 10));
    expect([seeks, plays, restarts], [1, 0, 0]);
  });
  testWidgets('a buffering connection gets more time and no seek', (
    tester,
  ) async {
    buffering = true;
    watch();
    await tester.pump(const Duration(seconds: 3));
    expect([seeks, plays, restarts], [0, 0, 0]);
    await tester.pump(const Duration(seconds: 1));
    expect([seeks, plays, restarts], [0, 1, 0]);
    await tester.pump(const Duration(seconds: 6));
    expect(restarts, 1);
  });
}
