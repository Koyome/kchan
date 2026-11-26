import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/models.dart';
import 'package:kchan/pages/me_page.dart';
import 'package:kchan/store/local_store.dart';

const _firstSeason = Subject(id: 1201, nameCn: '第一季');
const _secondSeason = Subject(id: 1202, nameCn: '第二季');

void _play(
  WatchFootprintStore store,
  int from,
  int to, {
  Subject subject = _firstSeason,
  double episode = 1,
  String timeline = 'source-a',
  int duration = 100000,
}) {
  store.recordSpan(
    subject: subject,
    episode: episode,
    timeline: timeline,
    durationMs: duration,
    span: (startMs: from, endMs: to),
  );
}

void main() {
  test('实际播放覆盖达到 80% 才计数，重播、重叠和换线不会增加总集数', () {
    final store = WatchFootprintStore();
    addTearDown(store.dispose);
    _play(store, 0, 50000);
    _play(store, 0, 50000);
    _play(store, 28000, 74000);
    _play(store, 74000, 100000, timeline: '另一条线路');
    _play(store, 74000, 100000, duration: 110000);
    expect(store.episodeCount, 0);
    expect(store.titleCount, 0);

    _play(store, 74000, 79999);
    expect(store.episodeCount, 0);
    _play(store, 79999, 80000);
    expect(store.episodeCount, 1);
    expect(store.titleCount, 1);
    _play(store, 0, 100000, timeline: '另一条线路');
    _play(store, 0, 100000);
    expect(store.episodeCount, 1);

    _play(store, 5000, 85000, episode: 2);
    expect(store.episodeCount, 2);
    expect(store.titleCount, 1);
    _play(store, 0, 90000, subject: _secondSeason);
    expect(store.episodeCount, 3);
    expect(store.titleCount, 2);
  });

  test('按实际倍速采样，拖动、暂停、缓冲及长间隔不能生成观看区间', () {
    final sampler = WatchCoverageSampler();
    WatchSpan? sample(
      int position,
      int elapsed, {
      int revision = 0,
      double rate = 1.0,
      int duration = 100000,
      bool playing = true,
    }) => sampler.observe(
      positionMs: position,
      durationMs: duration,
      elapsedMs: elapsed,
      rate: rate,
      revision: revision,
      eligible: playing,
    );
    expect(sample(0, 0), isNull);
    expect(sample(500, 500), (startMs: 0, endMs: 500));
    expect(sample(90000, 600, revision: 1), isNull);
    expect(sample(90500, 1100, revision: 1), (startMs: 90000, endMs: 90500));
    expect(sample(92000, 1300, revision: 1), isNull);
    expect(sample(92000, 1400, revision: 1, playing: false), isNull);
    expect(sample(93000, 3000, revision: 1), isNull);
    expect(sample(93250, 6000, revision: 1), isNull);
    expect(sample(93250, 6200, revision: 1, rate: 2), isNull);
    expect(sample(94250, 6700, revision: 1, rate: 2), (
      startMs: 93250,
      endMs: 94250,
    ));
    expect(sample(95000, 7200, revision: 1, rate: 2, duration: 120000), isNull);
  });

  test('关闭后继续累积同一时间轴，落盘保留已统计集数，清空同时删除部分记录', () async {
    final directory = await Directory.systemTemp.createTemp(
      'kchan-footprint-test',
    );
    addTearDown(() => directory.delete(recursive: true));
    final first = WatchFootprintStore();
    addTearDown(first.dispose);
    await first.init(directory);
    _play(first, 0, 60000);
    await first.flush();

    final second = WatchFootprintStore();
    addTearDown(second.dispose);
    await second.init(directory);
    _play(second, 50000, 80000);
    expect(second.episodeCount, 1);
    _play(second, 0, 35000, episode: 2);
    await second.flush();

    final third = WatchFootprintStore();
    addTearDown(third.dispose);
    await third.init(directory);
    expect(third.titles.single.subject.id, _firstSeason.id);
    expect(third.episodeCount, 1);
    await third.clear();
    final fresh = WatchFootprintStore();
    addTearDown(fresh.dispose);
    await fresh.init(directory);
    expect(fresh.episodeCount, 0);
    _play(fresh, 35000, 80000, episode: 2);
    expect(fresh.episodeCount, 0);
  });

  test('手动已看与旧版接近片尾的历史位置不回填足迹', () async {
    addTearDown(Store.progress.clear);
    addTearDown(Store.history.clear);
    addTearDown(Store.watchFootprint.clear);
    await Store.watchFootprint.clear();
    Store.progress.markWatched(_firstSeason, 1, epId: 10);
    Store.history.push(
      HistoryEntry(
        subject: _firstSeason,
        epId: 10,
        epSort: 1,
        positionMs: 99000,
        durationMs: 100000,
        watchedAt: 1,
      ),
    );
    expect(Store.watchFootprint.episodeCount, 0);
    expect(Store.watchFootprint.titleCount, 0);
  });

  testWidgets(
    '安卓和 iOS 的我的页面都能打开观看足迹和两项统计',
    (tester) async {
      await tester.runAsync(Store.watchFootprint.clear);
      addTearDown(Store.watchFootprint.clear);
      _play(Store.watchFootprint, 0, 90000);
      await tester.pumpWidget(const MaterialApp(home: MePage()));
      expect(find.text('1 部番剧 · 1 集'), findsOneWidget);
      await tester.tap(find.text('观看足迹'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('看过的番剧'), findsOneWidget);
      expect(find.text('观看总集数'), findsOneWidget);
      expect(find.text('第一季'), findsOneWidget);
      expect(find.text('已计入 1 集'), findsOneWidget);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );
}
