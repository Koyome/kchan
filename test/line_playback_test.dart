import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/media_cache.dart';

void main() {
  final cache = MediaCache.instance;
  final media = List.generate(1024, (i) => i % 251);
  late Directory tmp;
  late HttpClient client;
  late HttpServer origin;
  final requests = <String, int>{};
  final headers = <String?>[];
  late Completer<void> waiting;
  late Completer<void> resume;

  Future<List<int>> read(String url) async {
    final response = await (await client.getUrl(Uri.parse(url))).close();
    return response.fold<List<int>>([], (bytes, chunk) => bytes..addAll(chunk));
  }

  Future<String> playlist(String url) async => utf8.decode(await read(url));
  Future<String> segment(String url) async => Uri.parse(url)
      .resolve(
        (await playlist(url)).split('\n').firstWhere((s) => s.contains('/s/')),
      )
      .toString();
  Future<MediaCacheHandle> prepare(String name, [String route = 'first']) =>
      cache.prepare('http://127.0.0.1:${origin.port}/$name.m3u8', {
        'X-Route': route,
      }, isHls: true);

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('kchan-line-');
    MediaCache.overrideDir = tmp;
    MediaCache.enabled = true;
    MediaCache.autoPrefetch = false;
    origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin.listen((req) async {
      final path = req.uri.path;
      final n = requests.update(path, (v) => v + 1, ifAbsent: () => 1);
      final res = req.response;
      final gate = resume;
      try {
        if (path.endsWith('.m3u8')) {
          if (path == '/master.m3u8') {
            res.write('#EXTM3U\n'
                '#EXT-X-STREAM-INF:BANDWIDTH=250000\n/low.m3u8\n'
                '#EXT-X-STREAM-INF:BANDWIDTH=900000\n/high.m3u8\n');
          } else if (path == '/invalid.m3u8' && n == 1) {
            res.write('<html>temporarily unavailable</html>');
          } else {
            if (path == '/race.m3u8' && n == 2) {
              waiting.complete();
              await gate.future;
            }
            if (path == '/stall.m3u8' && n == 1) {
              res.bufferOutput = false;
              res.write('#EXTM3U\n');
              await res.flush();
              await gate.future;
            }
            final file = path.replaceFirst('.m3u8', '.ts');
            res.write(
              '#EXTM3U\n#EXT-X-TARGETDURATION:4\n'
              '#EXT-X-MEDIA-SEQUENCE:$n\n#EXTINF:4.0,\n$file\n#EXT-X-ENDLIST\n',
            );
          }
        } else if (path == '/retry.ts' && n == 1) {
          res.statusCode = 503;
          res.bufferOutput = false;
          res.write('busy');
          await res.flush();
          await gate.future;
        } else if (path == '/bad.ts' && n == 1) {
          res.headers.contentType = ContentType.html;
          res.write('<html>gateway error</html>');
        } else {
          if (path == '/header.ts') headers.add(req.headers.value('x-route'));
          final encoded = path == '/compressed.ts';
          final body = encoded ? gzip.encode(media) : media;
          if (encoded) res.headers.set('content-encoding', 'gzip');
          res.contentLength = body.length;
          res.add(body);
        }
        await res.close();
      } catch (_) {
        // Aborting an obsolete upstream connection is expected.
      }
    });
  });
  setUp(() {
    client = HttpClient();
    waiting = Completer<void>();
    resume = Completer<void>();
  });
  tearDown(() {
    if (!resume.isCompleted) resume.complete();
    client.close(force: true);
  });
  tearDownAll(() async {
    await origin.close(force: true);
    await cache.clear();
    if (await tmp.list().isEmpty) await tmp.delete();
    MediaCache.overrideDir = null;
    MediaCache.enabled = false;
    MediaCache.autoPrefetch = true;
  });

  test('重新加载多码率线路时一并刷新实际选中的子清单', () async {
    final h = await prepare('master');
    final body = await playlist(h.playUrl);
    final variants = body.split('\n').where((s) => s.contains('/p/')).toList();
    expect(variants, hasLength(2));
    final url = Uri.parse(h.playUrl).resolve(variants.first).toString();
    expect(await playlist(url), contains('#EXT-X-MEDIA-SEQUENCE:1'));
    cache.invalidatePlaylist(h.playlistId);
    expect(await playlist(url), contains('#EXT-X-MEDIA-SEQUENCE:2'));
    expect(requests['/low.m3u8'], 2);
  });

  test('HLS 自检收到 200 错误页后能重新读取真实清单', () async {
    final h = await prepare('invalid');
    expect(h.proxied, isTrue);
    expect(requests['/invalid.m3u8'], 2);
  });
  test('同一地址重新解析后，清单和分片使用新线路请求头', () async {
    final h1 = await prepare('header');
    final h2 = await prepare('header', 'second');
    expect(h2.proxied, isTrue);
    expect(await read(await segment(h2.playUrl)), media);
    expect(headers, ['second']);
    expect(requests['/header.m3u8'], 2);
    expect(h2.playUrl, isNot(h1.playUrl));
  });
  test('重载不等待已失效的清单请求，旧响应也不能覆盖新清单', () async {
    final h = await prepare('race');
    cache.invalidatePlaylist(h.playlistId);
    final obsolete = playlist(h.playUrl);
    await waiting.future.timeout(const Duration(seconds: 2));
    cache.invalidatePlaylist(h.playlistId);
    final current = await playlist(
      h.playUrl,
    ).timeout(const Duration(seconds: 2));
    expect(current, contains('#EXT-X-MEDIA-SEQUENCE:3'));
    resume.complete();
    await obsolete;
    expect(await playlist(h.playUrl), current);
    expect(requests['/race.m3u8'], 3);
  });
  test('分片 503 的响应体不结束也能继续重试', () async {
    final url = await segment((await prepare('retry')).playUrl);
    expect(await read(url).timeout(const Duration(seconds: 3)), media);
    expect(requests['/retry.ts'], 2);
  });
  test('错误网页不能作为可复用的视频分片落盘', () async {
    final url = await segment((await prepare('bad')).playUrl);
    await read(url);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(await read(url), media);
    expect(requests['/bad.ts'], 2);
  });
  test('自动解压分片后，播放器收到完整数据及正确长度', () async {
    final url = await segment((await prepare('compressed')).playUrl);
    expect(await read(url).timeout(const Duration(seconds: 3)), media);
  });
  test('清单只返回开头后停住，第二次自检可以重建请求', () async {
    final h = await prepare('stall').timeout(const Duration(seconds: 12));
    expect(h.proxied, isTrue);
    expect(requests['/stall.m3u8'], 2);
  });
}
