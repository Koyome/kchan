import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// Session-local cache for Giri's progressive files. MP4 metadata at either
/// end and recent seek targets share a pool of persistent connections.
/// A subscriber can read the first bytes while the block is still arriving.
class GiriRangeCache {
  GiriRangeCache(this.uri, this.headers, {this.blockSize = 1536 * 1024})
    : assert(blockSize > 0 && blockSize <= 2 * 1024 * 1024);

  static bool supports(String url) {
    final u = Uri.tryParse(url);
    return u != null &&
        u.scheme == 'https' &&
        u.userInfo.isEmpty &&
        u.port == 443 &&
        (u.host.endsWith('.girigirilove.com') || u.host.endsWith('.31dm.com')) &&
        u.path.toLowerCase().endsWith('.mp4') &&
        !u.path.toLowerCase().endsWith('/init.mp4');
  }

  final Uri uri;
  final Map<String, String> headers;
  final int blockSize;
  final _client = _newUpstreamClient();
  static HttpClient _newUpstreamClient() => HttpClient()
    ..connectionTimeout = const Duration(seconds: 6)
    ..idleTimeout = const Duration(seconds: 25)
    ..autoUncompress = false
    ..maxConnectionsPerHost = 6;
  final _blocks = <int, _Block>{};
  final _opening = <int, Future<_Block>>{};
  final _repairs = <int, Future<_Block>>{};
  HttpClient? _repairClient;
  static const _demandGap = Duration(seconds: 2);
  static const _progressWindow = 1024;
  int? _total;
  bool _checkedIndex = false;

  // Find a trailing index from the MP4 box sizes. Never guess a tail
  // location for fast-start, fragmented, empty or malformed files.
  static int? trailingIndex(Uint8List prefix, int total) {
    final bytes = ByteData.sublistView(prefix);
    var offset = 0;
    while (offset + 8 <= prefix.length) {
      var size = bytes.getUint32(offset);
      final kind = bytes.getUint32(offset + 4);
      if (offset == 0 && kind != 0x66747970) return null; // ftyp
      if (kind == 0x6d6f6f76 || kind == 0x6d6f6f66) return null; // moov or moof
      if (size == 1) {
        if (offset + 16 > prefix.length) return null;
        size = bytes.getUint64(offset + 8);
        if (size < 16) return null;
      }
      if (size < 8 || size > total - offset) return null;
      offset += size;
      if (kind == 0x6d646174) {
        // mdat
        final tail = total - offset;
        return tail >= 8 && tail <= 4 * 1024 * 1024 ? offset : null;
      }
    }
    return null;
  }

  void _warm(int start, int limit, int count) {
    for (var i = 0; i < count && !_closed && !_direct; i++) {
      final at = start + i * blockSize;
      if (at >= limit || _opening.length >= 5) return;
      unawaited(_block(at).then<void>((_) {}, onError: (_) {}));
    }
  }

  String? _validator;
  bool _closed = false;
  bool _direct = false;

  int get bufferedBytes => _blocks.values.fold(0, (n, block) => n + block.used);

  void close() {
    if (_closed) return;
    _closed = true;
    for (final block in _blocks.values) {
      block.fail();
    }
    _client.close(force: true);
    _repairClient?.close(force: true);
    _repairs.clear();
    _blocks.clear();
    _opening.clear();
  }

  // A replacement may overlap the stalled part of an older block.
  // Prefer bytes already in memory regardless of insertion or access order.
  _Block? _cached(int offset, {bool readyOnly = false}) {
    _Block? best;
    var available = readyOnly ? 0 : -1;
    for (final block in _blocks.values) {
      if (block.failed || offset < block.start || offset >= block.end) continue;
      final count = max(0, block.start + block.used - offset);
      if (count > available) {
        best = block;
        available = count;
      }
    }
    return best;
  }

  Future<_Block> _block(int offset) {
    final cached = _cached(offset);
    if (cached != null) {
      _blocks.remove(cached.start);
      _blocks[cached.start] = cached;
      return Future.value(cached);
    }
    final pending = _opening[offset];
    if (pending != null) return pending;
    // Another request may be opening this exact seek window, including
    // the tail range aligned by the native demuxer.
    for (final entry in _opening.entries) {
      if (offset > entry.key && offset < entry.key + blockSize) {
        return entry.value.then(
          (block) => offset < block.end ? block : _block(offset),
        );
      }
    }
    return _opening[offset] = _open(offset).whenComplete(() {
      _opening.remove(offset);
    });
  }

  // A two-byte MP4 probe may leave an entire block in flight. Time the
  // byte the demuxer actually needs, not traffic elsewhere in that block.
  Future<_Block> _demand(
    int offset, {
    _Block? current,
    bool headersOnly = false,
    int? slowThrough,
  }) async {
    if (_closed) throw const HttpException('Session ended');
    Future<_Block> read() async {
      final block = current ?? await _block(offset);
      final index = min(slowThrough ?? offset, block.end - 1) - block.start;
      if (!headersOnly && index >= block.used) await block.available(index);
      return block;
    }

    final original = read();
    if (slowThrough == null || _direct) {
      try {
        return await original.timeout(_demandGap);
      } on IOException {
        if (_direct || _closed) rethrow;
        return _replacement(offset);
      } on TimeoutException {
        if (_direct || _closed) rethrow;
      }
    }

    // A slow connection can recover while the replacement is opening.
    // Deliver the first success; a failure on one must not cancel the other.
    final ready = Completer<_Block>();
    var failures = 0;
    for (final attempt in [original, _replacement(offset)]) {
      attempt.then<void>(
        (block) {
          if (!ready.isCompleted) ready.complete(block);
        },
        onError: (Object error, StackTrace stack) {
          if (++failures == 2) ready.completeError(error, stack);
        },
      );
    }
    return ready.future.timeout(_demandGap * 2);
  }

  // Do not queue the missing byte behind speculative read-ahead.
  Future<_Block> _replacement(int offset) {
    final cached = _cached(offset, readyOnly: true);
    if (cached != null) return Future.value(cached);
    return _repairs[offset] ??= _repair(offset).whenComplete(() {
      _repairs.remove(offset);
    });
  }

  Future<_Block> _repair(int offset) async {
    final client = _repairClient ??= _newUpstreamClient()
      ..maxConnectionsPerHost = 2;
    // Preserve the existing retry budget for a response already in flight.
    final limit = _total == null ? 1 : 2;
    for (var attempt = 1; ; attempt++) {
      try {
        final block = await _open(offset, repair: client).timeout(_demandGap);
        if (block.used == 0) await block.available(0).timeout(_demandGap);
        return block;
      } on IOException {
        if (_direct || _closed || attempt >= limit) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 250));
        if (_direct || _closed) rethrow;
        final cached = _cached(offset, readyOnly: true);
        if (cached != null) return cached;
      }
    }
  }

  Future<_Block> _open(int offset, {HttpClient? repair}) async {
    if (_closed) throw const HttpException('Session ended');
    final req = await (repair ?? _client).getUrl(uri);
    // No probe GET or additional redirect chain. A CDN that needs redirects
    // or does not support byte ranges falls back to native direct playback.
    req.followRedirects = false;
    for (final entry in headers.entries) {
      if (const {
        'user-agent',
        'referer',
        'origin',
        'accept',
        'cookie',
      }.contains(entry.key.toLowerCase())) {
        req.headers.set(entry.key, entry.value);
      }
    }
    final count = blockSize;
    final last = _total == null
        ? offset + count - 1
        : min(offset + count, _total!) - 1;
    req.headers.set('range', 'bytes=$offset-$last');
    req.headers.set('accept-encoding', 'identity');
    final res = await req.close().timeout(
      const Duration(seconds: 8),
      onTimeout: () {
        req.abort();
        throw const HttpException('Origin timeout');
      },
    );
    // Late headers from either connection must not replace usable bytes.
    final newer = _cached(offset, readyOnly: true);
    if (newer != null && (repair == null ||
        newer.used == newer.bytes.length ||
        newer.start + newer.used - offset >= _progressWindow)) {
      unawaited(res.listen((_) {}).cancel());
      return newer;
    }
    final range = RegExp(
      r'^bytes (\d+)-(\d+)/(\d+)$',
      caseSensitive: false,
    ).firstMatch(res.headers.value('content-range') ?? '');
    final first = int.tryParse(range?[1] ?? '');
    final end = int.tryParse(range?[2] ?? '');
    final total = int.tryParse(range?[3] ?? '');
    final validator =
        res.headers.value('etag') ?? res.headers.value('last-modified');
    final type = res.headers.contentType?.mimeType;
    if (_closed ||
        res.statusCode != 206 ||
        first != offset ||
        end == null ||
        total == null ||
        end < offset ||
        end >= total ||
        end > last ||
        (res.contentLength >= 0 && res.contentLength != end - offset + 1) ||
        (res.headers.value('content-encoding') ?? 'identity') != 'identity' ||
        type == 'text/html' ||
        type == 'application/json' ||
        (_total != null && _total != total) ||
        (_validator != null && validator != null && _validator != validator)) {
      await res.listen((_) {}).cancel();
      if (res.statusCode == 200 || res.isRedirect || res.statusCode == 206) {
        _direct = true;
      }
      if (res.statusCode == 408 || res.statusCode >= 500) {
        throw const HttpException('Temporary upstream error');
      }
      throw const FormatException('Invalid range response');
    }
    _validator ??= validator;
    _total = total;
    final block = _Block(offset, end + 1);
    _blocks[offset] = block;
    // At most 32 MiB retained per active episode, no permanent storage.
    final maxBlocks = min(48, (32 * 1024 * 1024) ~/ blockSize);
    while (_blocks.length > maxBlocks) {
      _blocks.remove(_blocks.keys.first);
    }
    unawaited(_pump(block, res));
    return block;
  }

  Future<void> _pump(_Block block, HttpClientResponse response) async {
    try {
      await for (final bytes in response.timeout(const Duration(seconds: 8))) {
        if (_closed) break;
        block.append(bytes);
        if (block.start == 0 && !_checkedIndex && block.used >= 64) {
          _checkedIndex = true;
          final index = trailingIndex(
            Uint8List.sublistView(block.bytes, 0, block.used),
            _total!,
          );
          if (index != null && index > blockSize) {
            // Chromium and FFmpeg may seek to a 32 KiB boundary before moov.
            _warm(index ~/ 32768 * 32768, _total!, 3);
          }
        }
      }
      if (block.used == block.bytes.length) return;
    } catch (_) {
      // Wake any reader and discard the incomplete block below.
    }
    if (identical(_blocks[block.start], block)) _blocks.remove(block.start);
    block.fail();
  }

  /// Responses have the exact requested bounds. Native clients commonly
  /// request bytes=0-1, an open-ended read, and a tail read in quick succession.
  Future<void> serve(HttpRequest request) async {
    final out = request.response;
    final raw = request.headers.value('range')?.trim();
    final range = RegExp(
      r'^bytes=(\d*)-(\d*)$',
      caseSensitive: false,
    ).firstMatch(raw ?? '');
    var started = false;
    var disconnected = false;
    unawaited(
      out.done.then<void>(
        (_) {
          disconnected = true;
        },
        onError: (_) {
          disconnected = true;
        },
      ),
    );
    try {
      if (_direct ||
          raw != null &&
              (range == null || range[1]!.isEmpty && range[2]!.isEmpty)) {
        return await out.redirect(uri, status: HttpStatus.temporaryRedirect);
      }
      final from = int.tryParse(range?[1] ?? '');
      final to = int.tryParse(range?[2] ?? '');
      final suffix = range != null && from == null;
      if (_total == null) {
        await _demand(suffix ? 0 : from ?? 0, headersOnly: true);
      }
      final length = _total!;
      var offset = suffix ? max(0, length - (to ?? 0)) : from ?? 0;
      final last = suffix ? length - 1 : min(to ?? length - 1, length - 1);
      out.headers.set('accept-ranges', 'bytes');
      if (offset >= length || last < offset) {
        out.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        out.headers.set('content-range', 'bytes */$length');
        await out.close();
        return;
      }
      out.statusCode = range == null ? 200 : 206;
      out.headers.contentType = ContentType('video', 'mp4');
      if (range != null) {
        out.headers.set('content-range', 'bytes $offset-$last/$length');
      }
      // HttpResponse otherwise buffers small MP4 headers even across flush().
      out.bufferOutput = false;
      out.contentLength = last - offset + 1;
      if (request.method == 'HEAD') {
        await out.close();
        return;
      }
      // Count only time waiting on the origin, never player backpressure.
      // A trickle of single bytes must not restart the deadline indefinitely.
      final waiting = Stopwatch();
      var windowStart = offset;
      _Block? current;
      _Block? warmed;
      while (offset <= last && !_closed && !disconnected) {
        final previous = current;
        final inBlock = previous != null && offset < previous.end;
        final _Block block;
        if (inBlock && offset - previous.start < previous.used) {
          block = previous;
        } else {
          final slow = inBlock && waiting.elapsed >= _demandGap;
          waiting.start();
          block = await _demand(
            offset,
            current: inBlock ? previous : null,
            slowThrough: slow ? min(last, windowStart + _progressWindow - 1) : null,
          );
          waiting.stop();
          if (slow || !identical(previous, block)) {
            windowStart = offset;
            waiting.reset();
          }
        }
        if (_closed || disconnected) break;
        current = block;
        final index = offset - block.start;
        final next = min(last + 1 - block.start, block.used);
        out.add(Uint8List.sublistView(block.bytes, index, next));
        offset = block.start + next;
        if (offset - windowStart >= _progressWindow) {
          windowStart = offset;
          waiting.reset();
        }
        final first = !started;
        started = true;
        if (first ||
            offset == last + 1 ||
            offset == block.end ||
            next ~/ 131072 != index ~/ 131072) {
          await out.flush();
        }
        if (!identical(warmed, block) &&
            !disconnected &&
            !_closed &&
            block.end <= last &&
            (block.start != 0 ||
                next >= min(block.bytes.length ~/ 2, 192 * 1024))) {
          warmed = block;
          _warm(block.end, last + 1, 4);
        }
      }
      await out.close();
    } catch (_) {
      try {
        if (!started && !_closed && !disconnected) {
          out.headers.removeAll('content-range');
          out.contentLength = 0;
          await out.redirect(uri, status: HttpStatus.temporaryRedirect);
        } else {
          await out.close();
        }
      } catch (_) {}
    }
  }
}

class _Block {
  _Block(this.start, this.end) : bytes = Uint8List(end - start);
  final int start;
  final int end;
  final Uint8List bytes;
  int used = 0;
  bool failed = false;
  Completer<void>? _more;

  Future<void> available(int index) async {
    while (used <= index) {
      if (failed) throw const HttpException('Incomplete media block');
      await (_more ??= Completer<void>()).future;
    }
  }

  void append(List<int> data) {
    bytes.setRange(used, used + data.length, data);
    used += data.length;
    _wake();
  }

  void fail() {
    failed = true;
    _wake();
  }

  void _wake() {
    _more?.complete();
    _more = null;
  }
}
