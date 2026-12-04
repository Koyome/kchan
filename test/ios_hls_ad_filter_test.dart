import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/media_cache.dart';
import 'package:kchan/api/hls_ad_signals.dart';
import 'package:kchan/store/local_store.dart';

const _header = '#EXTM3U\n#EXT-X-VERSION:6\n#EXT-X-TARGETDURATION:6\n';
const _date = '2026-11-25T00:00:00Z';
const _chapter =
    '#EXT-X-DATERANGE:ID="chapter,1",CLASS="com.kchan.chapter",'
    'START-DATE="$_date",DURATION=6';
const _main = '#EXTINF:6,\nfirst.ts\n#EXTINF:6,\nlast.ts\n';
const _end = '#EXT-X-ENDLIST\n';
const _insertion =
    '#EXT-X-CUE-OUT:4\n#EXTINF:4,\ninserted.ts\n'
    '#EXT-X-CUE-IN\n';
const _withCue = '#EXTINF:6,\nfirst.ts\n$_insertion#EXTINF:6,\nlast.ts\n';

List<String> _mediaLines(String body) =>
    const LineSplitter().convert(body).where((line) {
      return line.isNotEmpty && !line.startsWith('#');
    }).toList();

void main() {
  final cache = MediaCache.instance;
  late HttpServer origin;
  late HttpClient client;
  late Directory directory;
  late Uri base;
  final manifests = <String, String>{};
  final manifestRequests = <String, int>{};

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('kchan-ios-hls-');
    MediaCache.overrideDir = directory;
    MediaCache.enabled = true;
    MediaCache.autoPrefetch = false;
    origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = Uri.parse('http://127.0.0.1:${origin.port}/');
    client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    origin.listen((request) async {
      final path = request.uri.path;
      final body = manifests[path];
      if (body != null) {
        manifestRequests.update(path, (seen) => seen + 1, ifAbsent: () => 1);
        request.response.headers.contentType = ContentType(
          'application',
          'vnd.apple.mpegurl',
        );
        request.response.add(utf8.encode(body));
      } else {
        request.response.write(path);
      }
      await request.response.close();
    });
  });

  setUp(() => Store.settings.adFilterEnabled = true);

  tearDownAll(() async {
    client.close(force: true);
    await origin.close(force: true);
    await cache.clear();
    await directory.delete();
    MediaCache.overrideDir = null;
    MediaCache.enabled = false;
  });

  Future<String> read(Uri url) async {
    final request = await client.getUrl(url);
    final response = await request.close();
    final body = await utf8.decoder.bind(response).join();
    expect(response.statusCode, HttpStatus.ok);
    return body;
  }

  Future<Uri> prepare(String path) async {
    final handle = await cache.prepare(
      base.resolve(path).toString(),
      const {},
      isHls: true,
    );
    expect(handle.proxied, isTrue);
    return Uri.parse(handle.playUrl);
  }

  test('扩展名缺失的多码率子清单仍用安卓的分片过滤', () async {
    manifests['/master'] =
        '#EXTM3U\n'
        '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="text",NAME="中文",URI="captions"\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=1280000,SUBTITLES="text"\n'
        'variant?token=123\n';
    manifests['/variant'] = '$_header$_withCue$_end';
    manifests['/plain-master'] = '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1280000\nvariant?token=123\n';
    manifests['/captions'] = '$_header#EXTINF:6,\npart.vtt\n$_end';

    final masterUrl = await prepare('/master');
    expect(masterUrl.path, endsWith('.m3u8'));
    final master = await read(masterUrl);
    final child = masterUrl.resolve(_mediaLines(master).single);
    expect(child.path, endsWith('.m3u8'));
    final blocked = await (await client.getUrl(child)).close();
    expect(blocked.statusCode, HttpStatus.unprocessableEntity);
    await blocked.drain<void>();

    final plain = await prepare('/plain-master');
    final video = plain.resolve(_mediaLines(await read(plain)).single);
    final paths = _mediaLines(await read(video));
    expect(paths, hasLength(2));
    expect(paths, everyElement(endsWith('.ts')));
    expect(await read(video.resolve(paths.first)), '/first.ts');
    expect(await read(video.resolve(paths.last)), '/last.ts');

    final subtitle = RegExp(r'URI="([^"]+)"').firstMatch(master)!.group(1)!;
    final textPath = masterUrl.resolve(subtitle);
    expect(textPath.path, endsWith('.m3u8'));
    final subtitleSegment = _mediaLines(await read(textPath)).single;
    expect(subtitleSegment, endsWith('.vtt'));
    expect(await read(textPath.resolve(subtitleSegment)), '/part.vtt');
  });

  test('禁止系统插播，但保留主片、章节和正片的节目时间', () async {
    manifests['/interstitial'] =
        '$_header'
        '#EXT-X-PROGRAM-DATE-TIME:$_date\n'
        '$_chapter\n'
        '#EXT-X-DATERANGE:ID="one",CLASS="com.apple.hls.interstitial",'
        'START-DATE="$_date",X-ASSET-URI="${base.resolve('/spot.m3u8')}"\n'
        '#EXT-X-DATERANGE:ID="one",DURATION=21\n'
        '#EXT-X-DATERANGE:ID="two",CLASS="com.apple.hls.interstitial",'
        'START-DATE="$_date",X-ASSET-LIST="ad-list.json"\n'
        '$_main$_end';
    final url = await prepare('/interstitial');
    final filtered = await read(url);
    expect(filtered, isNot(contains('X-ASSET-')));
    expect(filtered, isNot(contains('ID="one"')));
    expect(filtered, contains(_chapter));
    expect(filtered, contains('#EXT-X-PROGRAM-DATE-TIME:$_date'));
    final segments = _mediaLines(filtered);
    expect(segments, hasLength(2));
    expect(await read(url.resolve(segments[0])), '/first.ts');
    expect(await read(url.resolve(segments[1])), '/last.ts');

    Store.settings.adFilterEnabled = false;
    final original = await read(url);
    expect(original, contains('X-ASSET-URI="${base.resolve('/spot.m3u8')}"'));
    expect(
      original,
      contains('X-ASSET-LIST="${base.resolve('/ad-list.json')}"'),
    );
    expect(original, contains('ID="one",DURATION=21'));
    expect(_mediaLines(original), segments);
  });

  test('沿用安卓两种已核验插播规则，保留广告后的正片断点', () async {
    const cdn = 'https://rotated-cdn.test';
    const rotated = '/20261003/84_9109598f/2000k/hls/751808405d700000';
    const numbered = 'https://v.fengbao14.com/video/adjump/time/1793281984887';
    for (final (path, asset, count, seconds) in [
      ('/known-rotated', '$cdn$rotated', 7, 4),
      ('/known-numbered', numbered, 9, 3),
    ]) {
      manifests[path] = [
        _header.trimRight(),
        '#EXTINF:6,',
        'first.ts',
        '#EXT-X-DISCONTINUITY',
        for (var i = 0; i < count; i++) ...[
          '#EXTINF:${i == count - 1 ? '1.76' : seconds},',
          '$asset${count == 7 ? i : i.toString().padLeft(7, '0')}.ts?renewed=1',
        ],
        '#EXT-X-DISCONTINUITY',
        '#EXTINF:6,',
        'last.ts',
        _end,
      ].join('\n');
      final url = await prepare(path);
      final filtered = await read(url);
      final segments = _mediaLines(filtered);
      expect(segments, hasLength(2));
      expect('#EXT-X-DISCONTINUITY'.allMatches(filtered), hasLength(1));
      expect(await read(url.resolve(segments.first)), '/first.ts');
      expect(await read(url.resolve(segments.last)), '/last.ts');
    }
  });

  test('多段小数时长累加后仍能准确剔除插播边界分片', () async {
    manifests['/fractional-cue'] = [
      _header.trimRight(),
      for (var i = 0; i < 30; i++) '#EXTINF:4.0004,\nfirst$i.ts',
      _insertion.trimRight(),
      '#EXTINF:6,\nlast.ts',
      _end,
    ].join('\n');
    final url = await prepare('/fractional-cue');
    final paths = _mediaLines(await read(url));
    expect(paths, hasLength(31));
    expect(await read(url.resolve(paths[29])), '/first29.ts');
    expect(await read(url.resolve(paths[30])), '/last.ts');
  });

  test('MXdm 四片中插与同形状的疑似素材都从清单剔除', () async {
    const ads = [
      '900e0e30f885cde09d85074a490e6dc5.ts',
      '09ef906d9676cf60969618cd0e7581f5.ts',
      '3573545e5f9ebfea60f2daf89a5c22bc.ts',
      'b592c028181c7521d087083cb4ede172.ts',
    ];
    const times = [6.633333, 3.333333, 4.8, 1.7];
    String withInsert(List<String> parts) => [
      _header.trimRight(),
      '#EXTINF:6,\nfirst.ts',
      '#EXT-X-DISCONTINUITY',
      for (var i = 0; i < parts.length; i++)
        '#EXTINF:${times[i]},\nmedia/${parts[i]}?token=rotated',
      '#EXT-X-DISCONTINUITY',
      '#EXTINF:6,\nlast.ts',
      _end,
    ].join('\n');
    manifests['/mxdm'] = withInsert(ads);
    manifests['/similar'] = withInsert(['a.ts', 'b.ts', 'c.ts', 'd.ts']);
    final url = await prepare('/mxdm');
    final filtered = await read(url);
    final parts = _mediaLines(filtered);
    expect(parts, hasLength(2));
    expect('#EXT-X-DISCONTINUITY'.allMatches(filtered), hasLength(1));
    expect(await read(url.resolve(parts.first)), '/first.ts');
    expect(await read(url.resolve(parts.last)), '/last.ts');

    expect(_mediaLines(await read(await prepare('/similar'))), hasLength(2));
    Store.settings.adFilterEnabled = false;
    expect(_mediaLines(await read(url)), hasLength(6));
  });

  test('带引号的 CUE 时长也剔除跨广告边界的分片', () async {
    manifests['/open-cue'] =
        '$_header#EXTINF:6,\nfirst.ts\n'
        '#EXT-X-CUE-OUT:DURATION="6"\n#EXTINF:4,\ninserted.ts\n'
        '#EXTINF:4,\noverlap.ts\n#EXTINF:6,\nlast.ts\n$_end';
    final url = await prepare('/open-cue');
    final parts = _mediaLines(await read(url));
    expect(parts, hasLength(2));
    expect(await read(url.resolve(parts[1])), '/last.ts');
  });

  test('代理兜底复用过滤后的原清单，分片和初始化地址回源', () async {
    manifests['/fallback'] =
        '$_header#EXT-X-MAP:URI="init.mp4"\n'
        '#EXTINF:6,\nfirst.m4s\n$_insertion#EXTINF:6,\nlast.m4s\n$_end';
    final originUrl = base.resolve('/fallback').toString();
    final handle = await cache.prepare(originUrl, const {}, isHls: true);
    expect(handle.proxied, isTrue);
    final count = manifestRequests['/fallback'];
    manifests['/fallback'] = '$_header$_main$_end';
    final fallback = await cache.filteredFallbackUrl(handle.playlistId!);
    expect(fallback, isNotNull);
    final fallbackUrl = Uri.parse(fallback!);
    expect(fallbackUrl.scheme, 'http');
    expect(fallbackUrl.path, endsWith('.m3u8'));
    final body = await read(fallbackUrl);
    expect(manifestRequests['/fallback'], count);
    expect(body, startsWith('#EXTM3U\n'));
    expect(body, contains('#EXT-X-MAP:URI="${base.resolve('/init.mp4')}"'));
    expect(_mediaLines(body), [
      base.resolve('/first.m4s').toString(),
      base.resolve('/last.m4s').toString(),
    ]);

    Store.settings.adFilterEnabled = false;
    expect(await cache.filteredFallbackUrl(handle.playlistId!), isNull);
  });

  test('本地文件过滤保留初始化和正片地址', () async {
    manifests['/local-file'] =
        '$_header#EXT-X-MAP:URI="init.mp4"\n'
        '#EXTINF:6,\nfirst.m4s\n$_insertion#EXTINF:6,\nlast.m4s\n$_end';
    final filePath = await cache.buildStrippedPlaylistFile(
      base.resolve('/local-file').toString(),
      const {},
    );
    expect(filePath, isNotNull);
    final file = File(filePath!);
    addTearDown(file.delete);
    final body = await file.readAsString();
    expect(body, startsWith('#EXTM3U\n'));
    expect(body, contains('#EXT-X-MAP:URI="${base.resolve('/init.mp4')}"'));
    expect(_mediaLines(body), [
      base.resolve('/first.m4s').toString(),
      base.resolve('/last.m4s').toString(),
    ]);
  });

  test('直播或字节范围清单发现广告时停止发送含广告的视频', () async {
    manifests['/live'] = '$_header$_withCue';
    manifests['/ranges'] = '$_header#EXT-X-BYTERANGE:32@0\n$_withCue$_end';
    for (final path in ['/live', '/ranges']) {
      final url = base.resolve(path).toString();
      await expectLater(cache.prepare(url, const {}, isHls: true),
          throwsA(isA<HlsAdFilterException>()));
    }
    expect(
      await cache.buildStrippedPlaylistFile(base.resolve('/live').toString(), const {}),
      isNull,
    );
  });
}
