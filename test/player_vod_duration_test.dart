import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/media_cache.dart';

void main() {
  test('进度条仅从完整的点播清单恢复准确时长', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final dir = await Directory.systemTemp.createTemp('kchan_vod_duration_');
    final previous = MediaCache.enabled;
    final prefetch = MediaCache.autoPrefetch;
    final original = MediaCache.overrideDir;
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await server.close(force: true);
      MediaCache.enabled = previous;
      MediaCache.autoPrefetch = prefetch;
      MediaCache.overrideDir = original;
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    MediaCache.overrideDir = dir;
    MediaCache.enabled = true;
    MediaCache.autoPrefetch = false;
    server.listen((req) async {
      req.response.headers.contentType = ContentType(
        'application',
        'vnd.apple.mpegurl',
      );
      req.response.write(
        '#EXTM3U\n#EXT-X-TARGETDURATION:6\n'
        '#EXTINF:4.5,\ns1.ts\n#EXTINF:5.0,\ns2.ts\n#EXT-X-ENDLIST\n',
      );
      await req.response.close();
    });
    final handle = await MediaCache.instance.prepare(
      'http://127.0.0.1:${server.port}/vod.m3u8',
      const {},
    );
    final response = await (await client.getUrl(
      Uri.parse(handle.playUrl),
    )).close();
    await response.drain<void>();
    expect(response.statusCode, 200);
    expect(MediaCache.instance.vodDurationMs(handle.playlistId!), 9500);
    expect(MediaCache.instance.vodDurationMs('unknown'), 0);
  });
}
