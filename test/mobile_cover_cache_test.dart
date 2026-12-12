import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kchan/api/bangumi_api.dart';
import 'package:kchan/api/cover_cache.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
  );
  const source = 'https://lain.bgm.tv/pic/test.png?v=3';
  const mirror = 'https://images.test/cover';
  late Directory temp;
  late int calls;
  late MockClient client;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('kchan-cover-');
    calls = 0;
    client = MockClient((request) async {
      calls++;
      expect(request.method, 'GET');
      return http.Response.bytes(png, 200);
    });
    BangumiApi.debugForceMobile = true;
  });

  tearDown(() async {
    BangumiApi.debugForceMobile = null;
    await temp.delete(recursive: true);
  });

  CoverStore store({int memory = 1024, int disk = 4096}) => CoverStore(
    client: client,
    directory: () async => temp,
    memoryLimit: memory,
    diskLimit: disk,
  );

  test(
    'concurrent covers, resized artwork and a cold process need one GET',
    () async {
      final cache = store();
      await cache.warm();
      final images = await Future.wait([
        for (var i = 0; i < 30; i++)
          cache.bytes(source, [i.isEven ? mirror : source]),
      ]);
      expect(images.every((x) => identical(x, images.first)), isTrue);
      expect(calls, 1);
      await cache.bytes(source, [source]);
      await cache.flush();
      final cold = store();
      await cold.warm();
      expect(await cold.bytes(source, [source]), png);
      expect(calls, 1);
      await cold.bytes('$source&new=1', [source]);
      await cold.flush();
      expect(calls, 2);
    },
  );

  test(
    'a non-image mirror, corrupt disk file and no-store never poison a cover',
    () async {
      client = MockClient((request) async {
        calls++;
        if (request.url.host == 'images.test') {
          return http.Response('<html>error</html>', 200);
        }
        return http.Response.bytes(
          png,
          200,
          headers: calls > 3 ? {'cache-control': 'no-store'} : {},
        );
      });
      final first = store(memory: 0);
      await first.warm();
      expect(await first.bytes(source, [mirror, source]), png);
      await first.flush();
      expect(calls, 2);
      final file =
          (await temp.list(recursive: true).where((f) => f is File).first)
              as File;
      await file.writeAsString('broken');
      expect(await first.bytes(source, [source]), png);
      await first.flush();
      expect(calls, 3);
      final cache = store();
      await cache.warm();
      for (var i = 0; i < 2; i++) {
        await cache.bytes('$source&no=1', [source]);
        await cache.flush();
      }
      expect(calls, 5);
    },
  );

  test('both cover cache budgets evict old entries', () async {
    final cache = store(memory: png.length, disk: png.length);
    await cache.warm();
    await cache.bytes(source, [source]);
    await cache.bytes('$source&two=2', [source]);
    await cache.flush();
    expect(await temp.list(recursive: true).where((e) => e is File).length, 1);
    await cache.bytes(source, [source]);
    await cache.flush();
    expect(calls, 3);
  });

  test(
    'a failed request is not pinned, even when storage is unavailable',
    () async {
      client = MockClient((_) async {
        calls++;
        return calls == 1
            ? http.Response('no', 503)
            : http.Response.bytes(png, 200);
      });
      final cache = CoverStore(
        client: client,
        directory: () async => throw const FileSystemException(),
      );
      await expectLater(
        cache.bytes(source, [source]),
        throwsA(isA<HttpException>()),
      );
      expect(await cache.bytes(source, [source]), png);
      await cache.flush();
      expect(calls, 2);
    },
  );

  test(
    'mobile searches merge matching requests and separate pagination and filters',
    () async {
      final api = BangumiApi(
        client: MockClient((request) async {
          calls++;
          expect(request.method, 'POST');
          await Future<void>.delayed(Duration.zero);
          return http.Response(
            '{"data":[{"id":1,"name":"example"}],"total":1}',
            200,
          );
        }),
      );
      final result = await Future.wait([
        for (var i = 0; i < 20; i++) api.searchSubjects('unique-search'),
      ]);
      expect(result.first.items.single.id, 1);
      await api.searchSubjects('unique-search');
      expect(calls, 1);
      await api.searchSubjects('unique-search', offset: 24);
      await api.searchSubjects('unique-search', tags: ['TV']);
      expect(calls, 3);
    },
  );

  test(
    'duplicate episode calls merge and a mirror ignoring offset terminates',
    () async {
      final api = BangumiApi(
        client: MockClient((request) async {
          calls++;
          if (calls > 3) fail('unbounded pagination');
          return http.Response(
            '{"data":[{"id":123,"sort":1}],"total":300}',
            200,
          );
        }),
      );
      final lists = await Future.wait([
        for (var i = 0; i < 8; i++) api.episodes(991111),
      ]);
      expect(lists.first.single.id, 123);
      expect(calls, 2);
      await api.episodes(991111);
      expect(calls, 2);
    },
  );
}
