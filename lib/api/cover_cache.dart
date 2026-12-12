import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import 'bangumi_api.dart';

typedef _Cover = ({Uint8List bytes, int expires, String? origin});

/// Encoded image bytes are shared across thumbnail, backdrop and artwork sizes.
/// Keys retain the complete source URL, including version and size parameters.
class CoverStore {
  CoverStore({
    http.Client? client,
    Future<Directory> Function()? directory,
    this.diskLimit = 48 * 1024 * 1024,
    this.memoryLimit = 4 * 1024 * 1024,
  }) : _client = client ?? http.Client(),
       _directory = directory ?? getTemporaryDirectory;

  static final shared = CoverStore();
  final http.Client _client;
  final Future<Directory> Function() _directory;
  final int diskLimit, memoryLimit;
  final _pending = <String, Future<_Cover>>{};
  final _memory = <String, _Cover>{};
  final _disk = <String, ({File file, int size, int expires})>{};
  int _memorySize = 0, _diskSize = 0;
  Future<void>? _opening;
  Directory? _dir;
  Future<void> _writing = Future.value();
  int get _now => DateTime.now().millisecondsSinceEpoch;

  Future<void> warm() => _opening ??= _open();

  // File names contain only a digest, expiration time and byte count. Index
  // the dedicated cache asynchronously without reading each file or its stat.
  Future<void> _open() async {
    if (diskLimit <= 0) return;
    try {
      final dir = Directory('${(await _directory()).path}/kchan-cover-v1');
      await dir.create(recursive: true);
      final format = RegExp(r'^([0-9a-f]{64})\.(\d+)\.(\d+)$');
      await for (final file in dir.list(followLinks: false)) {
        if (file is! File) continue;
        final name = file.uri.pathSegments.last;
        final match = format.firstMatch(name);
        if (match == null) {
          if (name.endsWith('.part')) await _delete(file);
          continue;
        }
        final expires = int.tryParse(match[2]!) ?? 0;
        final size = int.tryParse(match[3]!) ?? 0;
        if (expires <= _now || size <= 0 || size > diskLimit) {
          await _delete(file);
          continue;
        }
        await _index(match[1]!, file, size, expires);
      }
      _dir = dir;
    } catch (_) {
      // Cache directory unavailable. Loading from the network still works.
    }
  }

  Future<void> _delete(File file) async {
    try {
      await file.delete();
    } on FileSystemException {
      // The OS may evict temporary files independently.
    }
  }

  Future<void> _drop(String key) async {
    final old = _disk.remove(key);
    if (old == null) return;
    _diskSize -= old.size;
    await _delete(old.file);
  }

  Future<void> _index(String key, File file, int size, int expires) async {
    if (_disk.containsKey(key)) await _drop(key);
    _disk[key] = (file: file, size: size, expires: expires);
    _diskSize += size;
    while (_diskSize > diskLimit || _disk.length > 1000) {
      await _drop(_disk.keys.first);
    }
  }

  Future<void> _save(String key, _Cover cover) async {
    if (cover.bytes.length > diskLimit) return;
    try {
      await warm();
      if (_dir == null || cover.expires <= _now) return;
      final prefix = '${_dir!.path}/$key';
      final temp = File('$prefix.part');
      await temp.writeAsBytes(cover.bytes);
      await _drop(key);
      final file = await temp.rename(
        '$prefix.${cover.expires}.${cover.bytes.length}',
      );
      await _index(key, file, cover.bytes.length, cover.expires);
    } on FileSystemException {
      // A full or purged temporary directory must never fail an image load.
    }
  }

  Future<_Cover?> _read(String key) async {
    final entry = _disk[key];
    if (entry == null) return null;
    if (entry.expires > _now) {
      try {
        final bytes = await entry.file.readAsBytes();
        if (bytes.length == entry.size && _isImage(bytes)) {
          _disk.remove(key);
          _disk[key] = entry;
          return (bytes: bytes, expires: entry.expires, origin: null);
        }
      } on FileSystemException {
        // File disappeared after indexing.
      }
    }
    await _drop(key);
    return null;
  }

  void _remember(String key, _Cover cover) {
    _memorySize -= _memory.remove(key)?.bytes.length ?? 0;
    if (cover.bytes.length > memoryLimit || cover.expires <= _now) return;
    _memory[key] = cover;
    _memorySize += cover.bytes.length;
    while (_memorySize > memoryLimit || _memory.length > 160) {
      _memorySize -= _memory.remove(_memory.keys.first)!.bytes.length;
    }
  }

  static bool _isImage(Uint8List b) {
    if (b.length < 12) return false;
    final magic = ByteData.sublistView(b);
    return (b[0] == 0xff && b[1] == 0xd8 && b[2] == 0xff) ||
        magic.getUint32(0) == 0x89504e47 || // PNG
        magic.getUint32(0) == 0x47494638 || // GIF
        (magic.getUint32(0) == 0x52494646 &&
            magic.getUint32(8) == 0x57454250) ||
        magic.getUint32(4) == 0x66747970 || // AVIF / HEIF
        magic.getUint16(0) == 0x424d; // BMP
  }

  Future<_Cover> _fetch(String candidate, String url, Duration timeout) async {
    final abort = Completer<void>();
    final request = http.AbortableRequest(
      'GET',
      Uri.parse(candidate),
      abortTrigger: abort.future,
    );
    request.headers[HttpHeaders.userAgentHeader] = BangumiApi.userAgent;
    Future<_Cover> download() async {
      final response = await _client.send(request);
      const max = 8 * 1024 * 1024;
      if (response.statusCode != 200 || (response.contentLength ?? 0) > max) {
        await response.stream.listen(null).cancel();
        throw HttpException('Cover HTTP ${response.statusCode}');
      }
      final data = BytesBuilder(copy: false);
      await for (final chunk in response.stream) {
        data.add(chunk);
        if (data.length > max) throw const FormatException('Cover too large');
      }
      final bytes = data.takeBytes();
      if (!_isImage(bytes)) throw const FormatException('Invalid cover');
      final control = (response.headers['cache-control'] ?? '').toLowerCase();
      final age = int.tryParse(response.headers['age'] ?? '') ?? 0;
      final maxAge = int.tryParse(
        RegExp(r'\bmax-age\s*=\s*"?(\d+)').firstMatch(control)?[1] ?? '',
      );
      final limit = Uri.parse(url).path.contains('/pic/')
          ? 7 * 86400
          : 6 * 3600;
      final seconds =
          control.contains('no-store') || control.contains('no-cache')
          ? 0
          : ((maxAge ?? limit) - age).clamp(0, limit);
      return (bytes: bytes, expires: _now + seconds * 1000, origin: candidate);
    }

    try {
      return await download().timeout(timeout);
    } on TimeoutException {
      abort.complete();
      rethrow;
    }
  }

  Future<_Cover> _load(String key, String url, List<String> urls) async {
    // Never put a directory scan, cache write or a HEAD probe on the cold path.
    unawaited(warm());
    if (_disk.containsKey(key)) {
      final hit = await _read(key);
      if (hit != null) return hit;
    }
    for (final candidate in urls) {
      try {
        final cover = await _fetch(
          candidate,
          url,
          Duration(seconds: candidate == urls.last ? 7 : 3),
        );
        ImageProxy.reportProxyReachable(candidate);
        if (cover.expires > _now) {
          _writing = _writing.then((_) => _save(key, cover));
        }
        return cover;
      } catch (error) {
        if (error is TimeoutException || error is http.ClientException) {
          ImageProxy.markHostFailed(candidate);
          ImageProxy.reportProxyUnreachable(candidate);
        }
        if (candidate == urls.last) rethrow;
      }
    }
    throw const FormatException('No cover candidates');
  }

  Future<_Cover> _get(String url, List<String> urls) {
    final key = sha256.convert(utf8.encode(url)).toString();
    final hit = _memory.remove(key);
    if (hit != null) {
      if (hit.expires > _now) {
        _memory[key] = hit;
        return SynchronousFuture(hit);
      }
      _memorySize -= hit.bytes.length;
    }
    return _pending.putIfAbsent(
      key,
      () => _load(key, url, urls)
          .then((cover) {
            _remember(key, cover);
            return cover;
          })
          .whenComplete(() {
            _pending.remove(key);
          }),
    );
  }

  Future<void> _invalidate(String url, _Cover failed) async {
    final key = sha256.convert(utf8.encode(url)).toString();
    final current = _memory[key];
    if (current != null && !identical(current.bytes, failed.bytes)) return;
    _memorySize -= _memory.remove(key)?.bytes.length ?? 0;
    _writing = _writing.then((_) => _drop(key));
    await _writing;
  }

  @visibleForTesting
  Future<Uint8List> bytes(String url, List<String> candidates) async =>
      (await _get(url, candidates)).bytes;

  @visibleForTesting
  Future<void> flush() => _writing;
}

class CoverImage extends ImageProvider<CoverImage> {
  const CoverImage(this.url, {this.subjectId = 0});
  final String url;
  final int subjectId;

  @override
  Future<CoverImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(CoverImage key, ImageDecoderCallback decode) =>
      MultiFrameImageStreamCompleter(codec: key._decode(decode), scale: 1);

  Future<ui.Codec> _decode(ImageDecoderCallback decode) async {
    final store = CoverStore.shared;
    final urls = Platform.isAndroid
        ? ImageProxy.androidCoverCandidates(url, subjectId: subjectId)
        : ImageProxy.candidates(url, subjectId: subjectId);
    var candidates = ImageProxy.coverOrder(urls);
    while (true) {
      final cover = await store._get(url, candidates);
      try {
        return await decode(
          await ui.ImmutableBuffer.fromUint8List(cover.bytes),
        );
      } catch (_) {
        await store._invalidate(url, cover);
        if (cover.origin != null) {
          candidates = candidates.where((u) => u != cover.origin).toList();
        }
        if (candidates.isEmpty) rethrow;
      }
    }
  }

  @override
  bool operator ==(Object other) => other is CoverImage && other.url == url;

  @override
  int get hashCode => url.hashCode;
}
