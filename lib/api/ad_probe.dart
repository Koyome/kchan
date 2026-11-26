/// 码率探针（共享实现）：手机播放 / 投屏中转 / 下一集预热 用同一套判定
///
/// ## 背景
///
/// 有的源（DM84 这类）把广告**转码后替换进分片**：同域名、路径无 ad 字样、
/// 没有 CUE 标记、时长也不整齐。唯一可靠指纹是**码率**：
/// 实测正片 ≈1.0–1.5 Mbps（打斗场景可到 2.6），广告段 ≈2.6–3.0 Mbps。
///
/// ## 判据（v2.2.2 最终版：邻域对比）
///
/// 绝对阈值都不靠谱：
///   · 全片 p25 会被动作场景抬高 → 广告漏判（只删一半）；
///   · 基线最小值 ×2 又太低 → 正片高码率段被误判 → 单集超 30s → 整集放弃。
///
/// 改用「局部对比」：
///   1. 候选 = **时长 ≤18s 的块**（广告的典型形态；正常块多为 20s+），
///      且不在片头 20s / 片尾 30s 内；
///   2. 取候选块自身（首片+中间片取最大）与**左右各 2 个邻块**的码率；
///   3. 参照 `ref` = 邻块码率中位数；阈值 `thr = max(ref × 1.8, 全片最小 × 1.6)`；
///   4. 候选 > thr → 判广告；
///   5. 区间前后各留保护带（0.5s / 2s），删掉跨在边界上的残留。
///
/// 实测（DM84 第 1 集，逐块码率）：
///   298.9s(8.5s, 2719) 邻块 780/838/1431/2619 → ref 1134, thr 2042 → **AD**
///   307.4s(10.6s, 2619) 邻块 780/838/1097/2719 → ref 967, thr 1741 → **AD**
///   24.3s(2214) / 338.5s(1097) / 1237.5s(2422) → 全部 keep（正片场景）
///
/// ## 速度
///
///   · 候选 + 邻块同批并发（8 路），约 20 次探测、3 轮 RTT；
///   · HEAD 不可用的主机后续直接跳过 HEAD；
///   · 结果按播放列表哈希缓存 30 分钟，投屏/重播 0 延迟；
///   · 任何异常 → 返回空（绝不无证据删除）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

import 'ad_detect.dart';
import 'diag_log.dart' show kLog;
import 'playback_probe.dart';

typedef _FragmentFingerprint = ({
  int bytes,
  String sha,
  String? head,
  String? tail,
});

class AdProbe {
  AdProbe._();

  static const _maxCandidates = 8;
  static const _concurrency = 8;
  static const _cacheTtl = Duration(minutes: 30);
  static const _fingerprintWindow = 32 * 1024;

  /// 候选块时长上限（秒）
  static const _candidateMaxDur = 18.0;

  static final Map<String, ({DateTime at, List<AdRange> ranges})> _cache = {};
  static final Map<String, bool> _headBroken = {};

  // 03:13 真机标记中插，按播放顺序核验过的七个完整 TS 分片。
  static const _lzFingerprints = [
    (bytes: 993016, head: null, tail: null,
      sha: '23e13a36cb8655ed08723cc4db2c3c8d1fabc67524ba253999033d9d5052018f'),
    (bytes: 1215608, head: null, tail: null,
      sha: '1960fbbfd2f2b6fa23326b905feae6e9bb66de90c138d5810dd9be5c4ac3205a'),
    (bytes: 1245876, head: null, tail: null,
      sha: '909004e66c79289f8aa82496fa62d9a978082077048d2bf2ab9ec727d0497b5f'),
    (bytes: 1100552, head: null, tail: null,
      sha: 'd141ae3c958a04bb8de901091ae4f3fda78810ddccbec50ce4133883251e470b'),
    (bytes: 855024, head: null, tail: null,
      sha: '9c15a232114035537eb267ea23f588ed9021102b96f0a3566d6b2c1526f77ae2'),
    (bytes: 1056560, head: null, tail: null,
      sha: '7209ae7e9f20d337ea9f63c4b7606ebef93c7fe1aa2ee325efb519016e2a44f4'),
    (bytes: 616640, head: null, tail: null,
      sha: '1d4a3f8061c28248a74cf8110b948d9ec8ca8d1e35ee5ac28bf61ed8cf1e230b'),
  ];

  // MXdm's 16.47s insert, captured on two CDNs with different encodes.
  static const _mxdmFingerprints = [
    [
      (bytes: 2796124,
        sha: 'b90f351df669c22776527549dd3645c80e086cac9a4e9b9945c875f3fa124073',
        head: '4b2d115f37bcd1b5d6025bf2548d655f5cc7a5dab8b413bb859154936a6b2395',
        tail: '014c3a4a1d4eebc34e1ce98e7df0f53701fe4641696a9038636e105d65462d5d'),
      (bytes: 1488396,
        sha: 'ab9d785c53c2180cec17a3b02b25a2fb7eafbf169f2ded755bb0647eb0d2716a',
        head: 'aa3c8694d3378d2ad64901d808d0c2fe8738b6b2222e9f2eaab425bb843d7747',
        tail: 'f8f423636eeed7e6fc112764e63d0b15405b85259fff1b7bedf42fdf22a5b5ca'),
      (bytes: 1734112,
        sha: 'dd7556d8f6e16212f7671d85a52a201b6aeb45951b7ccab6e160fa61051c23da',
        head: 'e5c6bb9a2746dd64484d4c923d6241a9a1d30690f656f6a19cc440293808e204',
        tail: '1349bd925f16dc36d8d037283ce206f11cea8f708e46c518e23690585e4c5c81'),
      (bytes: 656496,
        sha: 'a5358c6d397931fdbd3d736943cacbe9be5148c92a3b441595592e81a27ead9b',
        head: '0ad48f900daf55d8e6d58185756115d9e753277d9d480478052ad082c617eaed',
        tail: '679316e423340178eb71f051f57a335e21fcf94a383b312be605ab3da676428a'),
    ],
    [
      (bytes: 2794056,
        sha: '5926a62746109f49a10f43a58ac0c597947462e788806c550e7d21cdedfe5175',
        head: '638563fe49d9604cec4cfc6631d98cacf6291b9cd9ef909475d4123f3084a274',
        tail: '6edb4f1544201406c24945bc7db77e7c348fdc810603331f72a37aa45986c372'),
      (bytes: 1501932,
        sha: 'f42d4813ad8085c69a51acdeb6032029ec673b171c0edcacceda2d971677d3c1',
        head: '594331160bc1f6ddc03f174117299167f711c92b0e70d263163cf4a8e121917c',
        tail: '1f9ed30bfc162de3d457d9831b309d51f46e8334377a63ce013ce0221554c71e'),
      (bytes: 1717004,
        sha: 'aec4fced1156e61141677fd4b0c53ff3f93d3cdb8ce0471f618a20d06d148ecd',
        head: 'fb93d501d86a113cc00e96b87fdbd6a9b33d7f444082071417e8e322e1cfd1c3',
        tail: 'c0d94dc0d6c607e4fef06aa2305050b57d467a6b4889a03a11021b3df494507d'),
      (bytes: 652736,
        sha: '65e662ffec160442fccdf93820be19524fc935c02df831a461e7cee526445bc3',
        head: 'ff679e1fad1b2b100626bca99fce32f028c3bf69aef8a4fc95ba566445e84f5a',
        tail: 'cbf081f82b43d0d29f0257a860b4294de4137c732abff99377c754970d767ef2'),
    ],
  ];

  static Future<AdVerification> verifiedLines(
    List<String> lines,
    Uri base,
    Map<String, String> headers,
  ) =>
      verifiedAdLines(lines, base,
          checkFingerprint: (urls) => _matchesKnownContent(urls, headers));

  static Future<AdFingerprintResult> _matchesKnownContent(
    List<Uri> urls,
    Map<String, String> headers,
  ) async {
    final variants = switch (urls.length) {
      4 => _mxdmFingerprints,
      7 => const [_lzFingerprints],
      _ => const <List<_FragmentFingerprint>>[],
    };
    if (variants.isEmpty) return AdFingerprintResult.unavailable;
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 2)
      ..autoUncompress = false;
    final sw = Stopwatch()..start();
    try {
      await Future.wait([
        for (var i = 0; i < urls.length; i++)
          _checkKnownSegment(
            client, urls[i], headers, [for (final variant in variants) variant[i]],
          ),
      ], eagerError: true).timeout(const Duration(seconds: 4));
      PlaybackProbe.log('ADP', 'verifiedFingerprint segments=${urls.length} elapsedMs=${sw.elapsedMilliseconds}');
      return AdFingerprintResult.verified;
    } on TimeoutException {
      PlaybackProbe.log('ADP', 'fingerprintTimeout segments=${urls.length} elapsedMs=${sw.elapsedMilliseconds}');
      return AdFingerprintResult.timeout;
    } on FormatException {
      PlaybackProbe.log('ADP', 'fingerprintMismatch segments=${urls.length}');
      return AdFingerprintResult.mismatch;
    } catch (_) {
      PlaybackProbe.log('ADP', 'fingerprintUnavailable segments=${urls.length}');
      return AdFingerprintResult.unavailable;
    } finally {
      client.close(force: true);
    }
  }

  static Future<void> _checkKnownSegment(
    HttpClient client,
    Uri url,
    Map<String, String> headers,
    List<_FragmentFingerprint> expected,
  ) async {
    const headEnd = _fingerprintWindow - 1;
    var response = await _requestFingerprint(
      client, url, headers,
      range: expected.first.head == null ? null : 'bytes=0-$headEnd',
    );
    if (expected.first.head != null &&
        response.statusCode == HttpStatus.partialContent) {
      final headRange = response.headers.value(HttpHeaders.contentRangeHeader);
      final head = await _readFingerprint(response, _fingerprintWindow);
      final matches = expected.where((entry) =>
          headRange == 'bytes 0-$headEnd/${entry.bytes}' &&
          head.bytes == _fingerprintWindow && head.sha == entry.head);
      if (matches.isEmpty) throw const FormatException('Unrecognized fragment head');
      final match = matches.first;
      final tailStart = match.bytes - _fingerprintWindow;
      final tailEnd = match.bytes - 1;
      response = await _requestFingerprint(
        client, url, headers, range: 'bytes=$tailStart-$tailEnd',
      );
      if (response.statusCode == HttpStatus.partialContent) {
        final range = response.headers.value(HttpHeaders.contentRangeHeader);
        if (range != 'bytes $tailStart-$tailEnd/${match.bytes}') {
          throw const FormatException('Unexpected fragment range');
        }
        final tail = await _readFingerprint(response, _fingerprintWindow);
        if (tail.bytes != _fingerprintWindow || tail.sha != match.tail) {
          throw const FormatException('Unrecognized fragment tail');
        }
        return;
      }
    }
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException('Fingerprint response HTTP ${response.statusCode}');
    }
    // A server that ignores Range returns a full response. Verify its full hash.
    if (response.contentLength >= 0 &&
        !expected.any((entry) => entry.bytes == response.contentLength)) {
      throw const FormatException('Unexpected fragment length');
    }
    final limit = expected.map((entry) => entry.bytes).reduce(max);
    final fingerprint = await _readFingerprint(response, limit);
    if (!expected.any((entry) =>
        entry.bytes == fingerprint.bytes && entry.sha == fingerprint.sha)) {
      throw const FormatException('Unrecognized fragment');
    }
  }

  static Future<HttpClientResponse> _requestFingerprint(
    HttpClient client,
    Uri url,
    Map<String, String> headers, {
    String? range,
  }) async {
    final req = await client.getUrl(url);
    headers.forEach((name, value) => req.headers.set(name, value));
    req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    req.headers.removeAll(HttpHeaders.rangeHeader);
    if (range != null) req.headers.set(HttpHeaders.rangeHeader, range);
    final response = await req.close();
    if (range != null &&
        const {400, 403, 416, 501}.contains(response.statusCode)) {
      await response.listen(null).cancel();
      return _requestFingerprint(client, url, headers);
    }
    return response;
  }

  static Future<({int bytes, String sha})> _readFingerprint(
    HttpClientResponse response,
    int limit,
  ) async {
    var size = 0;
    final digest = await sha256.bind(response.map((bytes) {
      size += bytes.length;
      if (size > limit) {
        throw const FormatException('Unexpected fragment length');
      }
      return bytes;
    })).single;
    return (bytes: size, sha: digest.toString());
  }

  /// 【v2.2.2】跨集学习：同一部番的广告插入点基本固定（实测第1集 4:58.9、
  /// 第2集 4:57.1）。某集探针失败（邻块也高、阈值压不下去）时，直接套用
  /// 同一部番其它集测出来的窗口，避免漏删。
  static final Map<String, List<AdRange>> _learned = {};

  /// 学习结果落盘（跨重启仍有效）
  static bool _loaded = false;

  /// 对播放列表做码率探针，返回广告时间区间（可能为空）
  static Future<List<AdRange>> ranges({
    required String text,
    required Uri base,
    required Map<String, String> headers,
    bool enable = true,
  }) async {
    if (!enable) return const [];
    if (!text.contains('#EXT-X-DISCONTINUITY')) return const [];
    if (!text.contains('#EXT-X-ENDLIST')) return const []; // 直播不处理

    await _ensureLoaded();
    final manifest = PlaybackProbe.hash(text);
    final key = '${base.host}:$manifest';
    final memo = _cache[key];
    if (memo != null && DateTime.now().difference(memo.at) < _cacheTtl) {
      return memo.ranges;
    }

    final segs = _parse(text);
    if (segs.length < 10) return const [];
    final totalDur = segs.last.start + segs.last.dur;

    // 分块（DISCONTINUITY 边界）
    final blocks = <List<int>>[];
    var cur = <int>[];
    for (var i = 0; i < segs.length; i++) {
      if (segs[i].disc && cur.isNotEmpty) {
        blocks.add(cur);
        cur = <int>[];
      }
      cur.add(i);
    }
    if (cur.isNotEmpty) blocks.add(cur);

    double blockDur(List<int> b) =>
        b.fold<double>(0, (a, i) => a + segs[i].dur);
    double blockStart(List<int> b) => segs[b.first].start;

    // 候选：时长 ≤18s、不在片头/片尾保护区的块
    final cand = <int>[];
    for (var k = 0; k < blocks.length; k++) {
      if (cand.length >= _maxCandidates) break;
      final d = blockDur(blocks[k]);
      final st = blockStart(blocks[k]);
      if (d > _candidateMaxDur) continue;
      if (st < 20 || st > totalDur - 30) continue;
      cand.add(k);
    }
    if (cand.isEmpty) return const [];

    // 采样集合：候选块（首/中）+ 左右各 2 个邻块（首/中）
    final need = <int>{};
    void addBlockProbe(int k) {
      final b = blocks[k];
      need.add(b.first);
      if (b.length > 1) need.add(b[b.length ~/ 2]);
    }

    for (final k in cand) {
      addBlockProbe(k);
      for (final d in const [-2, -1, 1, 2]) {
        final j = k + d;
        if (j >= 0 && j < blocks.length) addBlockProbe(j);
      }
    }

    final values = <int, double>{};
    final idxList = need.toList();
    for (var i = 0; i < idxList.length; i += _concurrency) {
      final chunk = idxList.sublist(
          i,
          i + _concurrency > idxList.length
              ? idxList.length
              : i + _concurrency);
      await Future.wait(chunk.map((idx) async {
        final v = await _kbps(segs[idx], base, headers);
        if (v != null && v > 0) values[idx] = v;
      }));
    }

    double? maxOfBlock(int k) {
      final b = blocks[k];
      final vals = <double>[
        if (values[b.first] != null) values[b.first]!,
        if (b.length > 1 && values[b[b.length ~/ 2]] != null)
          values[b[b.length ~/ 2]]!,
      ];
      if (vals.isEmpty) return null;
      return vals.reduce((a, b) => a > b ? a : b);
    }

    final allVals = values.values.toList()..sort();
    if (allVals.isEmpty) return const [];
    final baseMin = allVals.first;

    final ranges = <AdRange>[];
    for (final k in cand) {
      final v = maxOfBlock(k);
      if (v == null) continue;
      final refs = <double>[
        for (final d in const [-2, -1, 1, 2])
          if (k + d >= 0 && k + d < blocks.length && maxOfBlock(k + d) != null)
            maxOfBlock(k + d)!,
      ]..sort();
      if (refs.isEmpty) continue;
      final ref = refs[refs.length ~/ 2];
      final thr = max(ref * 1.8, baseMin * 1.6);
      final start = blockStart(blocks[k]);
      final end = segs[blocks[k].last].start + segs[blocks[k].last].dur;
      final isAd = v > thr;
      PlaybackProbe.log(
        'ADP',
        'manifest=$manifest cand@${start.toStringAsFixed(1)}s dur=${(end - start).toStringAsFixed(1)}s '
            'kbps=${v.toStringAsFixed(0)} ref=${ref.toStringAsFixed(0)} '
            'thr=${thr.toStringAsFixed(0)} -> ${isAd ? "AD" : "keep"}',
      );
      if (!isAd) continue;

      // 【精准模式 A】不加保护带：区间严格按分片边界来，
      // 只删「整片都落在区间内」的分片，正片 0 损失（边界片可能残留少量广告）。
      final sMs = (start * 1000).round();
      final eMs = (end * 1000).round();
      ranges.add((startMs: sMs, endMs: eMs));
      kLog('[去广告] 探针命中 ${start.toStringAsFixed(1)}–'
          '${end.toStringAsFixed(1)}s（${v.toStringAsFixed(0)}kbps）');
    }

    // 同番学习窗口：**总是叠加**（探针可能命中错的块，也可能完全没命中）。
    // 同一部番的广告插入点固定（实测第 1 集 4:58.9、第 2 集 4:57.1），
    // 左右各放宽 5 秒，保证边界残留也被覆盖。
    {
      final lk = _learnKey(base);
      final learned = lk == null ? null : _learned[lk];
      if (learned != null && learned.isNotEmpty) {
        const tol = 0;
        for (final r in learned) {
          final s = r.startMs - tol;
          ranges.add((startMs: s < 0 ? 0 : s, endMs: r.endMs + tol));
        }
        PlaybackProbe.log(
          'ADP',
          'manifest=$manifest learned host=${base.host} windows=${learned.length} '
              '(叠加同番其它集, tol=5s)',
        );
      }
    }

    ranges.sort((a, b) => a.startMs.compareTo(b.startMs));
    final merged = <AdRange>[];
    for (final r in ranges) {
      if (merged.isNotEmpty && r.startMs <= merged.last.endMs) {
        final last = merged.removeLast();
        merged.add((startMs: last.startMs, endMs: max(last.endMs, r.endMs)));
      } else {
        merged.add(r);
      }
    }

    if (merged.isNotEmpty) {
      final lk = _learnKey(base);
      if (lk != null) {
        _learned[lk] = merged;
        if (_learned.length > 24) _learned.remove(_learned.keys.first);
        unawaited(_saveLearned());
      }
    }
    _cache[key] = (at: DateTime.now(), ranges: merged);
    if (_cache.length > 32) _cache.remove(_cache.keys.first);
    PlaybackProbe.log(
      'ADP',
      'manifest=$manifest probe host=${base.host} segs=${segs.length} probes=${idxList.length} '
          'baseMin=${baseMin.toStringAsFixed(0)} cand=${cand.length} '
          'hits=${merged.length}',
    );
    return merged;
  }

  /// 同一部番的目录形如 `/20250131/24962_xxx`、`/20250131/24963_xxx`
  /// → key = `host/20250131/2496`（同番共享，不同番大概率不同）
  static Future<void> _ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final dir = await getApplicationDocumentsDirectory();
      final f = File('${dir.path}${Platform.pathSeparator}ad_windows.json');
      if (!await f.exists()) return;
      final raw = jsonDecode(await f.readAsString());
      // 只认 v=2（精准模式 A 的分片对齐窗口）；旧版带保护带的粗糙窗口直接作废
      if (raw is! Map || raw['v'] != 2) return;
      final data = raw['keys'];
      if (data is Map) {
        data.forEach((k, v) {
          if (v is List) {
            final rs = <AdRange>[];
            for (final e in v) {
              if (e is Map) {
                final s = (e['s'] as num?)?.toInt();
                final t2 = (e['e'] as num?)?.toInt();
                if (s != null && t2 != null && t2 > s) {
                  rs.add((startMs: s, endMs: t2));
                }
              }
            }
            if (rs.isNotEmpty) _learned['$k'] = rs;
          }
        });
      }
    } catch (_) {}
  }

  static Future<void> _saveLearned() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final f = File('${dir.path}${Platform.pathSeparator}ad_windows.json');
      final keys = <String, List<Map<String, int>>>{};
      _learned.forEach((k, v) {
        keys[k] = [
          for (final r in v) {'s': r.startMs, 'e': r.endMs},
        ];
      });
      await f.writeAsString(jsonEncode({'v': 2, 'keys': keys}), flush: true);
    } catch (_) {}
  }

  static String? _learnKey(Uri base) {
    final parts = base.pathSegments;
    String? date;
    int? tokIdx;
    for (var i = 0; i < parts.length; i++) {
      if (RegExp(r'^\d{8}$').hasMatch(parts[i])) date ??= parts[i];
      if (tokIdx == null && RegExp(r'^\d{4,}_').hasMatch(parts[i])) {
        tokIdx = i;
      }
    }
    if (date == null || tokIdx == null) return null;
    final tok = parts[tokIdx];
    final prefix = tok.substring(0, 4);
    return '${base.host}/$date/$prefix';
  }

  static void clearCache() {
    _cache.clear();
    _headBroken.clear();
  }

  // ── 内部 ────────────────────────────────────────────────────────────

  static List<({double dur, bool disc, double start, String uri})> _parse(
      String text) {
    final out = <({double dur, bool disc, double start, String uri})>[];
    var dur = 0.0;
    var disc = false;
    var acc = 0.0;
    for (final raw in const LineSplitter().convert(text)) {
      final s = raw.trim();
      if (s.isEmpty) continue;
      if (s.startsWith('#EXT-X-DISCONTINUITY')) {
        disc = true;
        continue;
      }
      if (s.startsWith('#EXTINF')) {
        dur = double.tryParse(s.substring(8).split(',').first.trim()) ?? 0;
        continue;
      }
      if (s.startsWith('#')) continue;
      out.add((dur: dur, disc: disc, start: acc, uri: s));
      acc += dur;
      disc = false;
      dur = 0;
    }
    return out;
  }

  static Future<double?> _kbps(
    ({double dur, bool disc, double start, String uri}) seg,
    Uri base,
    Map<String, String> headers,
  ) async {
    if (seg.dur <= 0) return null;
    final uri = base.resolve(seg.uri);
    final len = await _size(uri, headers);
    if (len == null || len <= 0) return null;
    return len * 8 / seg.dur / 1000;
  }

  /// 分片总字节数：HEAD（可用时）→ `Range: bytes=0-` 的 Content-Range
  static Future<int?> _size(Uri uri, Map<String, String> headers) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 3)
      ..idleTimeout = const Duration(seconds: 6);
    final host = uri.host;
    try {
      if (!(_headBroken[host] ?? false)) {
        try {
          final req = await client.headUrl(uri);
          headers.forEach((k, v) => req.headers.set(k, v));
          final res = await req.close().timeout(const Duration(seconds: 3));
          if (res.statusCode >= 200 && res.statusCode < 300) {
            if (res.contentLength > 0) return res.contentLength;
          } else {
            _headBroken[host] = true;
          }
        } catch (_) {}
      }
      final req = await client.getUrl(uri);
      headers.forEach((k, v) => req.headers.set(k, v));
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
      final res = await req.close().timeout(const Duration(seconds: 4));
      if (res.statusCode < 200 || res.statusCode >= 300) return null;
      final cr = res.headers.value('content-range');
      if (cr != null) {
        final m = RegExp(r'/(\d+)\s*$').firstMatch(cr.trim());
        if (m != null) {
          final total = int.tryParse(m.group(1)!);
          if (total != null && total > 0) return total;
        }
      }
      return res.contentLength > 0 ? res.contentLength : null;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }
}
