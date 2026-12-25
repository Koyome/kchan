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
  final _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 6)
    ..idleTimeout = const Duration(seconds: 25)
    ..autoUncompress = false
    ..maxConnectionsPerHost = 6;
  final _blocks = <int, _Block>{};
  final _opening = <int, Future<_Block>>{};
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
    _client.close(force: true);
    _blocks.clear();
    _opening.clear();
  }

  Future<_Block> _block(int offset) {
    for (final entry in _blocks.entries.toList().reversed) {
      final block = entry.value;
      if (!block.failed && block.start <= offset && offset < block.end) {
        _blocks.remove(entry.key);
        _blocks[entry.key] = block;
        return Future.value(block);
      }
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

  Future<_Block> _open(int offset) async {
    if (_closed) throw const HttpException('Session ended');
    final req = await _client.getUrl(uri);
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
      throw const HttpException('Invalid range response');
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
      if (_total == null) await _block(suffix ? 0 : from ?? 0);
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
      out.contentLength = last - offset + 1;
      if (request.method == 'HEAD') {
        await out.close();
        return;
      }
      var retries = 0;
      while (offset <= last && !_closed && !disconnected) {
        var readingOrigin = true;
        try {
          final block = await _block(offset);
          final until = min(last + 1, block.end);
          var warmed = false;
          while (offset < until && !_closed && !disconnected) {
            final index = offset - block.start;
            readingOrigin = true;
            await block.available(index);
            readingOrigin = false;
            if (disconnected || _closed) break;
            final next = min(until - block.start, block.used);
            out.add(Uint8List.sublistView(block.bytes, index, next));
            offset = block.start + next;
            final first = !started;
            started = true;
            if (first || offset == until || next ~/ 131072 != index ~/ 131072) {
              await out.flush();
            }
            // Overlap the next four reads with decoding so high-latency CDNs
            // keep the player buffer saturated. A short probe never starts
            // unrelated sequential reads.
            if (!warmed &&
                !disconnected &&
                !_closed &&
                block.end <= last &&
                (block.start != 0 ||
                    next >= min(block.bytes.length ~/ 2, 192 * 1024))) {
              warmed = true;
              _warm(block.end, last + 1, 4);
            }
          }
          retries = 0;
        } catch (_) {
          // A 206 already in progress cannot redirect. Continue at the
          // next undelivered byte, never retry a write to a closed player.
          if (!readingOrigin || !started || _closed || disconnected ||
              _direct || retries >= 2) {
            rethrow;
          }
          retries++;
          if (retries > 1) {
            await Future<void>.delayed(const Duration(milliseconds: 250));
          }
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
