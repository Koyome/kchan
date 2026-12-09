
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kchan/api/media_cache.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _DiskPaths extends PathProviderPlatform {
  _DiskPaths(this.root);
  final Directory root;

  @override
  Future<String?> getApplicationSupportPath() async => '${root.path}/support';

  @override
  Future<String?> getApplicationCachePath() async => '${root.path}/cache';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('retires legacy playback cache and protects persistent app data', () async {
    final root = await Directory.systemTemp.createTemp('kchan-cache-migration-');
    final original = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _DiskPaths(root);
    addTearDown(() async {
      PathProviderPlatform.instance = original;
      await root.delete(recursive: true);
    });

    final legacy = await Directory('${root.path}/support/media_cache').create(recursive: true);
    final offline = await Directory('${root.path}/support/offline-v1/episode').create(recursive: true);
    final cache = await Directory('${root.path}/cache/media_cache').create(recursive: true);
    final key = MediaCache.cacheKeyOf('https://media.example/ep.mp4');
    final file = await File('${legacy.path}/$key').writeAsString('old replay bytes');
    final sidecar = await File('${legacy.path}/$key.len').writeAsString('16');
    final other = await File('${legacy.path}/user-fixture.txt').writeAsString('keep');
    final movie = await File('${offline.path}/video.mp4').writeAsString('user download');
    final broken = await File('${cache.path}/$key.part').writeAsString('interrupted cache');
    final complete = await File('${cache.path}/$key').writeAsString('new replay bytes');

    await Future.wait([
      MediaCache.instance.maintainDiskStorage(),
      MediaCache.instance.maintainDiskStorage(),
    ]);
    expect(await file.exists(), isFalse);
    expect(await sidecar.exists(), isFalse);
    expect(await broken.exists(), isFalse);
    expect(await complete.exists(), isTrue);
    expect(MediaCache.instance.stats, (files: 1, bytes: 16));
    expect(await other.readAsString(), 'keep');
    expect(await movie.readAsString(), 'user download');
    expect(MediaCache.instance.dirPath, cache.path);
    expect(MediaCache.capBytes, 512 * 1024 * 1024);
  });
}
