import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'ad_detect.dart' show AdRange, detectAdRanges, verifiedAdLines,
    containsWholeAdSegment, hlsInterstitialLines;
import 'ad_removal.dart';

typedef OfflineProgress = ({
  int bytes,
  int? totalBytes,
  int completed,
  int? total,
});

typedef OfflineMediaPack = ({
  String entry,
  Map<String, int> files,
  int removedAds,
  List<AdRemoval> adRemovals,
});

class OfflineMedia {
  static const _connections = 6;
  static const _rangeBytes = 4 * 1024 * 1024;

  OfflineMedia(
    this.onProgress, {
    Future<Set<int>> Function(List<String>, Uri, Map<String, String>)?
    verifiedAds,
  }) : _verifiedAds = verifiedAds;

  final void Function(OfflineProgress) onProgress;
  final Future<Set<int>> Function(List<String>, Uri, Map<String, String>)?
  _verifiedAds;
  final _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 12)
    ..maxConnectionsPerHost = _connections
    ..autoUncompress = false;
  final _files = <String, int>{};
  final _resources = <_Resource>[];
  final _plans = <String, String>{};
  final _seen = <Uri>{};
  final _resourceNames = <(Uri, int?, int?, bool), String>{};
  late Directory _directory;
  late Map<String, String> _headers;
  late Uri _origin;
  var _cancelled = false;
  var _bytes = 0;
  var _completed = 0;
  var _removedAds = 0;
  final _adRemovals = <AdRemoval>[];
  final _movieTick = Stopwatch()..start();

  void cancel() {
    _cancelled = true;
    _client.close(force: true);
  }

  Future<OfflineMediaPack> save(
    Uri url,
    Map<String, String> headers,
    Directory directory, {
    required bool hls,
  }) async {
    _directory = directory;
    _headers = headers;
    _origin = url;
    try {
      final playlistHint = hls || url.path.toLowerCase().endsWith('.m3u8');
      var response = await _retry(() => _openMedia(url, playlistHint));
      final mediaType = response.headers.contentType?.mimeType ?? '';
      final playlist =
          mediaType.contains('mpegurl') ||
          (mediaType != 'video/mp4' &&
              (playlistHint ||
                  _finalUri(
                    url,
                    response,
                  ).path.toLowerCase().endsWith('.m3u8')));
      final entry = playlist ? 'index.m3u8' : 'video.mp4';
      if (playlist) {
        if (response.statusCode != 200) {
          await response.listen(null).cancel();
          response = await _retry(() => _get(url));
        }
        await _planPlaylist(url, entry, response: response);
        _progress();
        var cursor = 0;
        Future<void> worker() async {
          try {
            while (!_cancelled && cursor < _resources.length) {
              final resource = _resources[cursor++];
              final length = await _retry(() => _saveResource(resource));
              _files[resource.name] = length;
              _completed++;
              _bytes += length;
              _progress();
            }
          } catch (_) {
            cancel();
            rethrow;
          }
        }

        await Future.wait(
          List.generate(min(_connections, _resources.length), (_) => worker()),
        );
        _check();
        for (final plan in _plans.entries) {
          final file = _file(plan.key);
          await file.writeAsString(plan.value, flush: true);
          _files[plan.key] = await file.length();
        }
      } else {
        await _saveMovie(url, response);
      }
      _check();
      return (
        entry: entry,
        files: Map<String, int>.unmodifiable(_files),
        removedAds: _removedAds,
        adRemovals: List<AdRemoval>.unmodifiable(_adRemovals),
      );
    } finally {
      _client.close(force: true);
    }
  }

  Future<HttpClientResponse> _openMedia(Uri url, bool playlist) async {
    if (playlist) return _get(url, refreshable: true);
    try {
      return await _get(
        url,
        range: 'bytes=0-${_rangeBytes - 1}',
        refreshable: true,
      );
    } on OfflineMediaException catch (error) {
      if (!const {400, 403, 416, 501}.contains(error.statusCode)) rethrow;
      return _get(url, refreshable: true);
    }
  }

  void _progress() => onProgress((
    bytes: _bytes,
    totalBytes: null,
    completed: _completed,
    total: _resources.length,
  ));

  File _file(String name) => File('${_directory.path}/$name');

  void _check() {
    if (_cancelled) throw const OfflineMediaException('下载已暂停');
  }

  Future<T> _retry<T>(Future<T> Function() attempt) async {
    for (var i = 0; ; i++) {
      _check();
      try {
        return await attempt();
      } on OfflineMediaException catch (error) {
        if (!error.retryable || i == 2) rethrow;
      } on TimeoutException {
        if (i == 2) throw const OfflineMediaException('下载超时，请重试');
      } on SocketException {
        if (i == 2) throw const OfflineMediaException('网络中断，请重试');
      } on HttpException {
        if (i == 2) throw const OfflineMediaException('媒体传输中断，请重试');
      }
      if (!_cancelled) {
        await Future<void>.delayed(Duration(milliseconds: 250 * (i + 1)));
      }
    }
  }

  Future<HttpClientResponse> _get(
    Uri uri, {
    String? range,
    String? validator,
    bool refreshable = false,
  }) async {
    _check();
    if ((uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      throw const OfflineMediaException('播放地址无法离线保存');
    }
    final request = await _client
        .getUrl(uri)
        .timeout(const Duration(seconds: 15));
    for (final header in _headers.entries) {
      final key = header.key.toLowerCase();
      if ((key == 'cookie' || key == 'authorization') &&
          uri.origin != _origin.origin) {
        continue;
      }
      if (key != 'range' &&
          key != 'if-range' &&
          key != 'host' &&
          key != 'accept-encoding') {
        request.headers.set(header.key, header.value);
      }
    }
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
    if (validator != null) {
      request.headers.set(HttpHeaders.ifRangeHeader, validator);
    }
    final response = await request.close().timeout(const Duration(seconds: 20));
    if (response.statusCode != 200 && response.statusCode != 206) {
      await response.listen(null).cancel();
      throw OfflineMediaException(
        '媒体服务器返回 HTTP ${response.statusCode}',
        retryable: response.statusCode >= 500,
        statusCode: response.statusCode,
        refreshSource:
            refreshable &&
            const {401, 403, 404, 410}.contains(response.statusCode),
      );
    }
    final type = response.headers.contentType?.mimeType;
    if (type != null && (type.contains('html') || type.contains('json'))) {
      await response.listen(null).cancel();
      throw OfflineMediaException(
        '源站返回了网页或接口错误，可尝试刷新视频地址',
        refreshSource: refreshable,
      );
    }
    return response;
  }

  static Uri _finalUri(Uri initial, HttpClientResponse response) {
    for (final redirect in response.redirects) {
      initial = initial.resolveUri(redirect.location);
    }
    return initial;
  }

  Future<({String text, Uri base})> _readPlaylist(
    Uri url,
    HttpClientResponse? first,
  ) async {
    final response = first ?? await _get(url);
    final all = BytesBuilder(copy: false);
    await for (final part in response.timeout(const Duration(seconds: 20))) {
      _check();
      all.add(part);
      if (all.length > 4 * 1024 * 1024) {
        throw const OfflineMediaException('播放清单过大');
      }
    }
    if (response.statusCode != 200 ||
        (response.contentLength >= 0 && response.contentLength != all.length)) {
      throw const OfflineMediaException('播放清单未传输完整', retryable: true);
    }
    return (
      text: utf8.decode(all.takeBytes()).replaceFirst('\ufeff', ''),
      base: _finalUri(url, response),
    );
  }

  static final _attributes = RegExp(r'(?:^|,)\s*([A-Z0-9-]+)=("[^"]*"|[^,]+)');
  static final _uri = RegExp(r'\bURI="[^"]*"');

  static Map<String, String> _attrs(String line) => {
    for (final match in _attributes.allMatches(
      line.substring(line.indexOf(':') + 1),
    ))
      match[1]!: match[2]!.trim().replaceAll('"', ''),
  };

  Future<void> _planPlaylist(
    Uri url,
    String name, {
    HttpClientResponse? response,
    bool synchronized = false,
    int depth = 0,
  }) async {
    if (depth > 4 || !_seen.add(url)) {
      throw const OfflineMediaException('播放清单循环或嵌套过深');
    }
    var pending = response;
    final page = await _retry(() {
      final first = pending;
      pending = null;
      return _readPlaylist(url, first);
    });
    final lines = const LineSplitter()
        .convert(page.text)
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
    if (lines.isEmpty || lines.first != '#EXTM3U') {
      throw const OfflineMediaException('未取得有效的 HLS 播放清单');
    }
    if (lines.any(
      (line) =>
          line.startsWith('#EXT-X-DEFINE:') ||
          line.startsWith('#EXT-X-CONTENT-STEERING:'),
    )) {
      throw const OfflineMediaException('此线路的动态清单暂不支持离线保存');
    }

    final variants = <({int bandwidth, String tag, Uri url})>[];
    for (var i = 0; i + 1 < lines.length; i++) {
      if (!lines[i].startsWith('#EXT-X-STREAM-INF:')) continue;
      final attrs = _attrs(lines[i]);
      if (lines[i + 1].startsWith('#')) {
        throw const OfflineMediaException('多码率清单缺少视频线路');
      }
      variants.add((
        bandwidth: int.tryParse(attrs['BANDWIDTH'] ?? '') ?? 0,
        tag: lines[i],
        url: page.base.resolve(lines[i + 1]),
      ));
    }
    if (variants.isEmpty) {
      _plans[name] = await _planSegments(lines, page.base, synchronized);
      _seen.remove(url);
      return;
    }

    variants.sort((a, b) => b.bandwidth.compareTo(a.bandwidth));
    final chosen = variants.first;
    final attributes = _attrs(chosen.tag);
    final renditionTags = <String>[];
    var hasExternalTrack = false;
    for (final line in lines.where(
      (line) => line.startsWith('#EXT-X-MEDIA:'),
    )) {
      final media = _attrs(line);
      if (media['TYPE'] == null ||
          media['GROUP-ID'] == null ||
          attributes[media['TYPE']] != media['GROUP-ID']) {
        continue;
      }
      renditionTags.add(line);
      if (media['URI'] != null) hasExternalTrack = true;
    }
    final linked = synchronized || hasExternalTrack;
    final out = <String>[
      '#EXTM3U',
      ...lines.where(
        (line) =>
            line.startsWith('#EXT-X-VERSION:') ||
            line == '#EXT-X-INDEPENDENT-SEGMENTS',
      ),
    ];
    for (final tag in renditionTags) {
      final uri = _attrs(tag)['URI'];
      if (uri == null) {
        out.add(tag);
      } else {
        final local =
            '${name.substring(0, name.length - 5)}-track${out.length}.m3u8';
        await _planPlaylist(
          page.base.resolve(uri),
          local,
          synchronized: linked,
          depth: depth + 1,
        );
        out.add(tag.replaceFirst(_uri, 'URI="$local"'));
      }
    }
    final video = '${name.substring(0, name.length - 5)}-video.m3u8';
    await _planPlaylist(
      chosen.url,
      video,
      synchronized: linked,
      depth: depth + 1,
    );
    out.addAll([chosen.tag, video]);
    _plans[name] = '${out.join('\n')}\n';
    _seen.remove(url);
  }

  Future<String> _planSegments(
    List<String> lines,
    Uri base,
    bool synchronized,
  ) async {
    if (!lines.contains('#EXT-X-ENDLIST') ||
        lines.any(
          (line) =>
              line == '#EXT-X-GAP' ||
              line.startsWith('#EXT-X-PART:') ||
              line.startsWith('#EXT-X-SKIP:') ||
              line == '#EXT-X-I-FRAMES-ONLY',
        )) {
      throw const OfflineMediaException('此线路未提供完整的点播清单');
    }
    final verify = _verifiedAds;
    final dropped = <int>{
      ...await (verify == null
          ? verifiedAdLines(lines, base).then((result) => result.removed)
          : verify(lines, base, _headers)),
    };
    final cues = detectAdRanges(lines.join('\n'));
    final ranges = [...cues, ..._datedAdRanges(lines)];
    var duration = 0.0;
    var seconds = 0.0;
    var durationLine = -1;
    var segmentCount = 0;
    var cueStart = -1.0;
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (line == '#EXT-X-CUE-OUT' || line.startsWith('#EXT-X-CUE-OUT:')) {
        cueStart = seconds;
        if (!cues.any((range) => range.startMs == (seconds * 1000).round())) {
          throw const OfflineMediaException('此线路的广告时段缺少可验证的结束边界');
        }
      } else if (line == '#EXT-X-CUE-IN' || line.startsWith('#EXT-X-CUE-IN:')) {
        if (cueStart < 0 ||
            !cues.any(
              (range) =>
                  range.startMs == (cueStart * 1000).round() &&
                  range.endMs == (seconds * 1000).round(),
            )) {
          throw const OfflineMediaException('此线路的广告边界不一致');
        }
        cueStart = -1;
      } else if (line.startsWith('#EXTINF:')) {
        if (durationLine >= 0) {
          throw const OfflineMediaException('清单中有不完整的媒体分片');
        }
        durationLine = i;
        duration = double.tryParse(line.substring(8).split(',').first) ?? 0;
      } else if (!line.startsWith('#')) {
        if (durationLine < 0 || !duration.isFinite || duration <= 0) {
          throw const OfflineMediaException('清单中有不完整的媒体分片');
        }
        segmentCount++;
        final end = seconds + duration;
        if (containsWholeAdSegment(ranges, seconds * 1000, end * 1000)) {
          dropped.addAll([durationLine, i]);
        } else if (ranges.any(
          (range) =>
              (seconds * 1000).round() < range.endMs &&
              (end * 1000).round() > range.startMs,
        )) {
          throw const OfflineMediaException('此线路的广告和正片在同一个分片内');
        }
        seconds = end;
        durationLine = -1;
      }
    }
    if (segmentCount == 0 || durationLine >= 0) {
      throw const OfflineMediaException('此清单没有完整的分片');
    }
    final cuts = dropped.where((i) => !lines[i].startsWith('#')).length;
    if (cuts == segmentCount) {
      throw const OfflineMediaException('过滤后没有可观看的分片');
    }
    if (cuts > 0 &&
        (synchronized ||
            lines.any(
              (line) =>
                  line.startsWith('#EXT-X-KEY:') ||
                  line.startsWith('#EXT-X-MAP:') ||
                  line.startsWith('#EXT-X-BYTERANGE:'),
            ))) {
      throw const OfflineMediaException('此线路的广告与独立轨道或分片边界绑定，无法安全剔除');
    }
    _removedAds += cuts;
    dropped.addAll(hlsInterstitialLines(lines));
    final adRemoval = AdRemoval.fromPlaylist(lines, base, dropped);
    if (adRemoval != null) _adRemovals.add(adRemoval);

    final out = <String>[];
    String? byteRange;
    Uri? lastUri;
    int? lastEnd;
    var discontinuity = false;
    for (var i = 0; i < lines.length; i++) {
      if (dropped.contains(i)) continue;
      final line = lines[i];
      if (line.startsWith('#EXT-X-DATERANGE:')) {
        // Optional timeline metadata can contain separate ad asset URLs.
        continue;
      }
      if (line.startsWith('#EXT-X-CUE-') ||
          line.startsWith('#EXT-X-PRELOAD-HINT:') ||
          line.startsWith('#EXT-X-RENDITION-REPORT:')) {
        continue;
      }
      if (cuts > 0 &&
          (line.startsWith('#EXT-X-PROGRAM-DATE-TIME:') ||
              line.startsWith('#EXT-X-START:'))) {
        continue;
      }
      if (line == '#EXT-X-DISCONTINUITY') {
        discontinuity = true;
        continue;
      }
      if (discontinuity && line.startsWith('#EXTINF:')) {
        out.add('#EXT-X-DISCONTINUITY');
        discontinuity = false;
      }
      if (line.startsWith('#EXT-X-BYTERANGE:')) {
        byteRange = line.substring('#EXT-X-BYTERANGE:'.length);
        continue;
      }
      if (line.startsWith('#EXT-X-KEY:') || line.startsWith('#EXT-X-MAP:')) {
        final attrs = _attrs(line);
        final key = line.startsWith('#EXT-X-KEY:');
        if (key && attrs['METHOD'] == 'NONE') {
          out.add(line);
          continue;
        }
        if (key &&
            (attrs['METHOD'] != 'AES-128' ||
                (attrs['KEYFORMAT'] ?? 'identity') != 'identity')) {
          throw const OfflineMediaException('此线路需要流媒体许可证，无法以本地文件播放');
        }
        final uri = attrs['URI'];
        if (uri == null || !_uri.hasMatch(line)) {
          throw const OfflineMediaException('清单缺少解码资源');
        }
        final range = attrs['BYTERANGE'];
        final span = range == null ? null : _span(range, null);
        final local = _resource(
          base.resolve(uri),
          span,
          key: key,
          fallback: key ? 'key' : 'mp4',
        );
        out.add(
          line
              .replaceFirst(_uri, 'URI="$local"')
              .replaceFirst(RegExp(r',\s*BYTERANGE="[^"]+"'), ''),
        );
      } else if (!line.startsWith('#')) {
        final uri = base.resolve(line);
        final span = byteRange == null
            ? null
            : _span(byteRange, lastUri == uri ? lastEnd : null);
        out.add(_resource(uri, span, fallback: 'ts'));
        lastUri = uri;
        lastEnd = span == null ? null : span.$1 + span.$2;
        byteRange = null;
      } else {
        if (RegExp(
          r'(?:^|,)URI=',
        ).hasMatch(line.substring(line.indexOf(':') + 1))) {
          throw const OfflineMediaException('清单包含无法移到本机的外部依赖');
        }
        out.add(line);
      }
    }
    return '${out.join('\n')}\n';
  }

  static List<AdRange> _datedAdRanges(List<String> lines) {
    final entries = <String, Map<String, String>>{};
    for (final line in lines.where(
      (line) => line.startsWith('#EXT-X-DATERANGE:'),
    )) {
      final data = _attrs(line);
      entries.putIfAbsent(data['ID'] ?? '', () => {}).addAll(data);
    }
    final ads = entries.values.where(
      (entry) =>
          entry.containsKey('SCTE35-OUT') &&
          entry['CLASS'] != 'com.apple.hls.interstitial',
    );
    if (ads.isEmpty) return const [];

    const datePrefix = '#EXT-X-PROGRAM-DATE-TIME:';
    const invalid = OfflineMediaException('此线路的广告时段缺少可验证的起止时间');
    int? origin;
    var seconds = 0.0;
    var duration = 0.0;
    for (final line in lines) {
      if (line.startsWith(datePrefix)) {
        final date = DateTime.tryParse(line.substring(datePrefix.length));
        if (date == null || !date.isUtc) throw invalid;
        final next = date.millisecondsSinceEpoch - (seconds * 1000).round();
        if (origin != null && (origin - next).abs() > 2) throw invalid;
        origin ??= next;
      } else if (line.startsWith('#EXTINF:')) {
        duration = double.tryParse(line.substring(8).split(',').first) ?? 0;
        if (!duration.isFinite || duration <= 0) throw invalid;
      } else if (!line.startsWith('#')) {
        seconds += duration;
      }
    }
    if (origin == null) throw invalid;
    final result = <AdRange>[];
    for (final ad in ads) {
      final start = DateTime.tryParse(ad['START-DATE'] ?? '');
      final end = DateTime.tryParse(ad['END-DATE'] ?? '');
      final declared = double.tryParse(ad['DURATION'] ?? '');
      if (start == null ||
          !start.isUtc ||
          (ad.containsKey('END-DATE') && (end == null || !end.isUtc)) ||
          (ad.containsKey('DURATION') &&
              (declared == null || !declared.isFinite || declared <= 0))) {
        throw invalid;
      }
      final calculated = end?.difference(start).inMilliseconds;
      final length = declared == null ? calculated : (declared * 1000).round();
      if (length == null ||
          length <= 0 ||
          length > 150000 ||
          (calculated != null && (calculated - length).abs() > 1)) {
        throw invalid;
      }
      final first = start.millisecondsSinceEpoch - origin;
      if (first < 0 || first + length > (seconds * 1000).round()) throw invalid;
      result.add((startMs: first, endMs: first + length));
    }
    return result;
  }

  static (int, int) _span(String raw, int? nextOffset) {
    final match = RegExp(r'^(\d+)(?:@(\d+))?$').firstMatch(raw);
    final length = int.tryParse(match?[1] ?? '');
    final start = int.tryParse(match?[2] ?? '') ?? nextOffset;
    if (length == null || length <= 0 || start == null || start < 0) {
      throw const OfflineMediaException('媒体清单的字节范围无效');
    }
    return (start, length);
  }

  String _resource(
    Uri url,
    (int, int)? span, {
    bool key = false,
    required String fallback,
  }) {
    return _resourceNames.putIfAbsent((url, span?.$1, span?.$2, key), () {
      final extension = key
          ? 'key'
          : RegExp(
                  r'\.(ts|m4s|mp4|aac|vtt|mp3)$',
                  caseSensitive: false,
                ).firstMatch(url.path)?.group(1)?.toLowerCase() ??
                fallback;
      final name = 'media${_resources.length}.$extension';
      _resources.add(_Resource(url, name, span, key));
      return name;
    });
  }

  Future<int> _saveResource(_Resource item) async {
    final span = item.span;
    final response = await _get(
      item.url,
      range: span == null ? null : 'bytes=${span.$1}-${span.$1 + span.$2 - 1}',
    );
    final expected = item.key ? 16 : span?.$2 ?? response.contentLength;
    if (span == null
        ? response.statusCode != 200
        : !_matchesRange(response, span.$1, span.$1 + span.$2 - 1)) {
      await response.listen(null).cancel();
      throw const OfflineMediaException('媒体服务器未返回完整的指定分片');
    }
    final count = await _write(
      response,
      _file('${item.name}.part'),
      expected: expected,
    );
    await _file('${item.name}.part').rename(_file(item.name).path);
    return count;
  }

  static final _contentRange = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$');
  static RegExpMatch? _range(HttpClientResponse response) => _contentRange
      .firstMatch(response.headers.value(HttpHeaders.contentRangeHeader) ?? '');
  static bool _matchesRange(
    HttpClientResponse response,
    int start,
    int end, {
    int? total,
  }) {
    if (response.statusCode != 206) return false;
    final range = _range(response);
    final length = int.tryParse(range?[3] ?? '');
    return int.tryParse(range?[1] ?? '') == start &&
        int.tryParse(range?[2] ?? '') == end &&
        length != null &&
        end < length &&
        (total == null || length == total);
  }

  void _movieProgress(int bytes, int? total, {bool force = false}) {
    if (!force && _movieTick.elapsedMilliseconds < 150) return;
    _movieTick.reset();
    onProgress((bytes: bytes, totalBytes: total, completed: 0, total: null));
  }

  Future<int> _saveRanges(
    Uri url,
    HttpClientResponse first,
    File part, {
    required int workers,
  }) async {
    final head = _range(first);
    final prefixEnd = int.tryParse(head?[2] ?? '');
    final size = int.tryParse(head?[3] ?? '');
    if (prefixEnd == null ||
        size == null ||
        !_matchesRange(first, 0, prefixEnd)) {
      await first.listen(null).cancel();
      throw const _RangeUnavailable();
    }

    final source = _finalUri(url, first);
    final etag = first.headers.value(HttpHeaders.etagHeader);
    final modified = first.headers.value(HttpHeaders.lastModifiedHeader);
    final validator = etag?.startsWith('"') == true ? etag : modified;
    final span = prefixEnd >= 65535
        ? min(_rangeBytes, prefixEnd + 1)
        : _rangeBytes;
    var cursor = prefixEnd + 1;
    var received = 0;
    var stopped = false;
    await part.writeAsBytes(const []);
    _movieProgress(0, size, force: true);

    Future<void> writeRange(
      int start,
      int end, [
      HttpClientResponse? initial,
    ]) async {
      var next = start;
      var pending = initial;
      while (next <= end && !stopped) {
        await _retry(() async {
          final HttpClientResponse response;
          try {
            response =
                pending ??
                await _get(
                  source,
                  range: 'bytes=$next-$end',
                  validator: validator,
                  refreshable: true,
                );
          } on OfflineMediaException catch (error) {
            final rejectedParallelRange =
                workers > 1 && error.statusCode == HttpStatus.forbidden;
            if (rejectedParallelRange ||
                const {400, 416, 501}.contains(error.statusCode)) {
              throw const _RangeUnavailable();
            }
            rethrow;
          }
          pending = null;
          final actualEnd = int.tryParse(_range(response)?[2] ?? '');
          final tag = response.headers.value(HttpHeaders.etagHeader);
          final date = response.headers.value(HttpHeaders.lastModifiedHeader);
          if (actualEnd == null ||
              actualEnd < next ||
              actualEnd > end ||
              !_matchesRange(response, next, actualEnd, total: size) ||
              (etag != null && tag != null && tag != etag) ||
              (modified != null && date != null && date != modified) ||
              (validator == null && _finalUri(source, response) != source)) {
            await response.listen(null).cancel();
            throw const _RangeUnavailable();
          }
          var reported = 0;
          try {
            await _write(
              response,
              part,
              offset: next,
              flush: false,
              expected: actualEnd - next + 1,
              onBytes: (bytes) {
                received += bytes - reported;
                reported = bytes;
                _movieProgress(received, size);
              },
            );
          } catch (_) {
            received -= reported;
            _movieProgress(received, size, force: true);
            rethrow;
          }
          next = actualEnd + 1;
        });
      }
    }

    Future<void> worker({bool prefix = false}) async {
      try {
        if (prefix) await writeRange(0, prefixEnd, first);
        while (!stopped && cursor < size) {
          final start = cursor;
          final end = min(size, start + span);
          cursor = end;
          await writeRange(start, end - 1);
        }
      } catch (_) {
        stopped = true;
        rethrow;
      }
    }

    await Future.wait([
      worker(prefix: true),
      for (var i = 1; i < workers && prefixEnd + 1 + (i - 1) * span < size; i++)
        worker(),
    ]);
    _check();
    if (received != size || await part.length() != size) {
      throw const OfflineMediaException('分段视频长度不完整');
    }
    final file = await part.open(mode: FileMode.append);
    try {
      await file.flush();
    } finally {
      await file.close();
    }
    _movieProgress(size, size, force: true);
    return size;
  }

  Future<void> _saveMovie(Uri url, HttpClientResponse initial) async {
    final part = _file('video.mp4.part');
    HttpClientResponse? pending = initial;
    if (initial.statusCode == 206) {
      try {
        final size = await _saveRanges(
          url,
          initial,
          part,
          workers: _connections,
        );
        await _finishMovie(part, size, knownLength: true);
        return;
      } on _RangeUnavailable {
        if (await part.exists()) await part.delete();
        _movieProgress(0, null, force: true);
        pending = await _retry(() => _get(url, refreshable: true));
        if (pending.statusCode == 206) {
          try {
            final size = await _saveRanges(url, pending, part, workers: 1);
            await _finishMovie(part, size, knownLength: true);
            return;
          } on _RangeUnavailable {
            throw const OfflineMediaException(
              '源站只提供片段，无法取得可校验的完整视频',
              refreshSource: true,
            );
          }
        }
      }
    }
    int? total;
    String? validator;
    await _retry(() async {
      final saved = await part.exists() ? await part.length() : 0;
      final canResume =
          validator != null && total != null && saved > 0 && saved < total!;
      final response =
          pending ??
          await _get(
            url,
            range: canResume ? 'bytes=$saved-' : null,
            validator: canResume ? validator : null,
            refreshable: true,
          );
      pending = null;
      var offset = 0;
      if (response.statusCode == 206) {
        final expectedValidator = validator;
        final returnedValidator = response.headers.value(
          expectedValidator?.startsWith('"') == true
              ? HttpHeaders.etagHeader
              : HttpHeaders.lastModifiedHeader,
        );
        if (!canResume ||
            !_matchesRange(response, saved, total! - 1, total: total) ||
            (returnedValidator != null &&
                returnedValidator != expectedValidator)) {
          await response.listen(null).cancel();
          validator = null;
          throw const OfflineMediaException('续传区间与本地文件不一致', retryable: true);
        }
        offset = saved;
      } else {
        total = response.contentLength > 0 ? response.contentLength : null;
        final etag = response.headers.value(HttpHeaders.etagHeader);
        validator = etag != null && !etag.startsWith('W/')
            ? etag
            : response.headers.value(HttpHeaders.lastModifiedHeader);
      }
      void progress(int written) =>
          _movieProgress(offset + written, total, force: true);
      progress(0);
      final count = await _write(
        response,
        part,
        offset: offset == 0 ? null : offset,
        expected: total == null ? -1 : total! - offset,
        onBytes: progress,
      );
      final size = offset + count;
      await _finishMovie(part, size, knownLength: total != null);
    });
  }

  Future<void> _finishMovie(
    File part,
    int size, {
    required bool knownLength,
  }) async {
    await validateMp4(part, size, knownLength);
    _check();
    await part.rename(_file('video.mp4').path);
    _files['video.mp4'] = size;
  }

  Future<int> _write(
    HttpClientResponse body,
    File file, {
    int? offset,
    bool flush = true,
    required int expected,
    void Function(int)? onBytes,
  }) async {
    var count = 0;
    final watch = Stopwatch()..start();
    final output = await file.open(
      mode: offset == null ? FileMode.write : FileMode.append,
    );
    final buffer = BytesBuilder(copy: false);
    try {
      if (offset != null) await output.setPosition(offset);
      await for (final bytes in body.timeout(const Duration(seconds: 20))) {
        _check();
        count += bytes.length;
        if (expected >= 0 && count > expected) {
          throw const OfflineMediaException('服务器返回了错误的文件大小', retryable: true);
        }
        buffer.add(bytes);
        if (buffer.length < 256 * 1024) continue;
        await output.writeFrom(buffer.takeBytes());
        if (watch.elapsedMilliseconds >= 180) {
          onBytes?.call(count);
          watch.reset();
        }
      }
      if (buffer.isNotEmpty) await output.writeFrom(buffer.takeBytes());
      if (count == 0 || (expected >= 0 && count != expected)) {
        throw const OfflineMediaException('文件未传输完整', retryable: true);
      }
      if (flush) await output.flush();
      onBytes?.call(count);
      return count;
    } on HttpException {
      if (!_cancelled && buffer.isNotEmpty)
        await output.writeFrom(buffer.takeBytes());
      rethrow;
    } on SocketException {
      if (!_cancelled && buffer.isNotEmpty)
        await output.writeFrom(buffer.takeBytes());
      rethrow;
    } on TimeoutException {
      if (!_cancelled && buffer.isNotEmpty)
        await output.writeFrom(buffer.takeBytes());
      rethrow;
    } finally {
      await output.close();
    }
  }

  static Future<void> validateMp4(
    File file,
    int length,
    bool knownLength,
  ) async {
    final input = await file.open();
    var header = false;
    var media = false;
    var offset = 0;
    try {
      while (offset + 8 <= length) {
        await input.setPosition(offset);
        final bytes = await input.read(8);
        var size = ByteData.sublistView(bytes).getUint32(0);
        final type = ascii.decode(bytes.sublist(4), allowInvalid: true);
        var atomHeader = 8;
        if (size == 1) {
          final extension = await input.read(8);
          if (extension.length != 8) break;
          size = ByteData.sublistView(extension).getUint64(0);
          atomHeader = 16;
        } else if (size == 0) {
          if (!knownLength) break;
          size = length - offset;
        }
        if (size < atomHeader || size > length - offset) break;
        header |= type == 'moov';
        media |= type == 'mdat' && size > atomHeader;
        offset += size;
      }
    } finally {
      await input.close();
    }
    if (offset != length || !header || !media) {
      throw const OfflineMediaException('视频容器不完整或不是可离线播放的 MP4');
    }
  }
}

class _Resource {
  const _Resource(this.url, this.name, this.span, this.key);
  final Uri url;
  final String name;
  final (int, int)? span;
  final bool key;
}

class _RangeUnavailable implements Exception {
  const _RangeUnavailable();
}

class OfflineMediaException implements Exception {
  const OfflineMediaException(
    this.message, {
    this.retryable = false,
    this.statusCode,
    this.refreshSource = false,
  });
  final String message;
  final bool retryable;
  final int? statusCode;
  final bool refreshSource;
  @override
  String toString() => message;
}
