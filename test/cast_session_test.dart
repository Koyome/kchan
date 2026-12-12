import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:kchan/api/cast/cast_media_server.dart';
import 'package:kchan/api/cast/cast_service.dart';
import 'package:kchan/api/cast/dlna_control.dart';
import 'package:kchan/api/cast/dlna_device.dart';
import 'package:kchan/store/local_store.dart';

class _Receiver implements DlnaTransport {
  final messages = <String>[];
  bool rejectDirect = false;
  final sent = Completer<void>();
  Completer<void>? hold;
  @override
  Future<String> get(String url) async => '';
  @override
  Future<String> post(
    String url,
    Map<String, String> headers,
    String body,
  ) async {
    messages.add(body);
    if (body.contains('<u:SetAVTransportURI')) {
      if (!sent.isCompleted) sent.complete();
      if (rejectDirect && body.contains('/origin.mp4')) {
        throw const DlnaException('SOAP', 'unsupported');
      }
      if (hold != null) await hold!.future;
    }
    return '<CurrentTransportState>STOPPED</CurrentTransportState>';
  }
}

void main() {
  const device = DlnaDevice(
    id: 'mock',
    name: 'local',
    location: 'http://127.0.0.1/mock',
    controlUrl: 'http://127.0.0.1/mock',
  );
  late HttpServer server;
  late String base;
  late CastMediaServer relay;
  late CastService service;
  late _Receiver receiver;
  late bool filtering;
  setUp(() async {
    filtering = Store.settings.adFilterEnabled;
    Store.settings.adFilterEnabled = false;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    relay = CastMediaServer(
      lanIpOverride: '127.0.0.1',
      bindAddress: InternetAddress.loopbackIPv4,
    );
    receiver = _Receiver();
    service = CastService(
      transport: receiver,
      mediaServer: relay,
      autoPoll: false,
    );
  });
  tearDown(() async {
    Store.settings.adFilterEnabled = filtering;
    await relay.stop();
    await server.close(force: true);
    service.dispose();
  });
  test(
    'only current playlist resources can be fetched, including extensionless variants',
    () async {
      server.listen((req) async {
        final path = req.uri.path;
        if (path == '/video') {
          req.response.write('episode');
        } else {
          req.response.headers.contentType = ContentType(
            'application',
            'vnd.apple.mpegurl',
          );
          req.response.write(
            path == '/master.m3u8'
                ? '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=700000\nvariant\n'
                : '#EXTM3U\n#EXTINF:6,\nvideo?signature=local-only\n#EXT-X-ENDLIST\n',
          );
        }
        await req.response.close();
      });
      final url = Uri.parse(
        (await relay.prepare(url: '$base/master.m3u8', isHls: true))!,
      );
      Future<Uri> child(Uri url) async {
        final response = await http.get(url);
        expect(response.statusCode, 200);
        expect(response.body, isNot(contains('local-only')));
        return Uri.parse(
          response.body.split('\n').firstWhere((l) => l.startsWith('http')),
        );
      }

      final segment = await child(await child(url));
      expect((await http.get(segment)).body, 'episode');
      expect((await http.post(segment)).statusCode, 405);
      expect((await http.get(segment.replace(query: ''))).statusCode, 404);
      expect(
        (await http.get(
          segment.replace(
            queryParameters: {...segment.queryParameters, 'u': 'unknown'},
          ),
        )).statusCode,
        404,
      );
      expect((await http.get(url.replace(path: '/play.mp4'))).statusCode, 404);
      await relay.prepare(url: '$base/master.m3u8', isHls: true);
      expect((await http.get(segment)).statusCode, 404);
    },
  );
  test(
    'a slow segment does not block another request to the local player',
    () async {
      final began = Completer<void>(), release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      server.listen((req) async {
        if (req.uri.path == '/master.m3u8') {
          req.response.write(
            '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=512\nvariant\n',
          );
        } else {
          began.complete();
          await release.future;
          req.response.headers.contentType = ContentType(
            'application',
            'vnd.apple.mpegurl',
          );
          req.response.write('#EXTM3U\n#EXTINF:1,\n1.ts\n#EXT-X-ENDLIST\n');
        }
        await req.response.close();
      });
      final url = Uri.parse(
        (await relay.prepare(url: '$base/master.m3u8', isHls: true))!,
      );
      final body = (await http.get(url)).body;
      final pending = http.get(
        Uri.parse(body.split('\n').firstWhere((l) => l.startsWith('http'))),
      );
      await began.future.timeout(const Duration(seconds: 3));
      final head = await http.head(url).timeout(const Duration(seconds: 2));
      expect(head.statusCode, 200);
      release.complete();
      expect((await pending).statusCode, 200);
    },
  );
  test(
    'probe stops after receiving headers and a rejected direct MP4 retries the actual relay',
    () async {
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      server.listen((req) async {
        try {
          req.response.headers.contentType = ContentType('video', 'mp4');
          req.response.add(List<int>.filled(8192, 7));
          await req.response.flush();
          await release.future;
          await req.response.close();
        } catch (_) {}
      });
      receiver.rejectDirect = true;
      expect(await service.connect(device), true);
      final ok = await service
          .startCast(url: '$base/origin.mp4', isHls: false, title: 'movie')
          .timeout(const Duration(seconds: 4));
      release.complete();
      expect(ok, true);
      final posts = receiver.messages
          .where((e) => e.contains('<u:SetAVTransportURI'))
          .toList();
      expect(posts, hasLength(3));
      expect(posts[1], contains('<CurrentURIMetaData></CurrentURIMetaData>'));
      expect(posts.first, contains('/origin.mp4'));
      expect(posts.last, contains('/play.mp4?'));
    },
  );
  test(
    'a delayed receiver reply cannot resume a disconnected player',
    () async {
      final hold = receiver.hold = Completer<void>();
      expect(await service.connect(device), true);
      final cast = service.startCast(
        url: '$base/a.mp4',
        isHls: false,
        title: 'old',
        localRelay: false,
      );
      await receiver.sent.future.timeout(const Duration(seconds: 3));
      await service.disconnect(stopOnDevice: false);
      hold.complete();
      expect(await cast, false);
      expect(service.phase, CastPhase.idle);
      expect(receiver.messages.any((body) => body.contains('<u:Play ')), false);
    },
  );
}
