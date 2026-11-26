/// HLS 广告块识别（**纯函数**，播放器 / 缓存代理 / 投屏中转共用同一份实现）
///
/// ## 判据（v2.2.2 起收紧）
///
/// [detectAdRanges] 识别**播放列表自己声明的广告区间**：
///   · `#EXT-X-CUE-OUT` … `#EXT-X-CUE-IN` 成对出现；
///   · CUE-OUT 的数字时长或 DURATION 属性可用于未闭合的广告区间。
///
/// 为什么不再用「时长整齐 / discontinuity 块」：
///   实测有源（DM84）**正片本身**就被切成几十个 discontinuity + 整齐 4.17s 小段，
///   按那个判据会把 1~2 分钟正片当广告删掉（用户反馈「原片也被跳过」）。
///   没有 cue 标记的注入广告改用「码率探针」判定（见 media_cache._probeAdSegs）：
///   正片 ≈1.0–1.4 Mbps、广告段 ≈2.6–3.0 Mbps，体积差是唯一可靠信号。
library;

/// 识别结果：时间区间（毫秒）
typedef AdRange = ({int startMs, int endMs});

const _lzAdPath = '/20261003/84_9109598f/2000k/hls/751808405d700000';
const _lzAdDurations = [4.0, 4.0, 4.0, 4.0, 4.0, 4.0, 1.76];
const _mxdmAdDurations = [6.633333, 3.333333, 4.8, 1.7];
const _mxdmAdFiles = [
  [
    '2dbd0132f0b9a3e79a9da36de81e5a93.ts',
    '3b0bdd0575230d026f9f5d784147c4bf.ts',
    '3af3764df5d5cdab881be5dc5f1e6398.ts',
    'aa2fe8e9d92eab53387a7fafb6e60c11.ts',
  ],
  [
    'fb3aad0adf29c104c5de66a08305f1d8.ts',
    'e81a8f31f1767d8989475c9b3667e7d8.ts',
    '26d64a38d4c5bf0cf1f27323fe183b54.ts',
    '71f42f5cc2873d0c8e23250ff607a44f.ts',
  ],
  [
    '900e0e30f885cde09d85074a490e6dc5.ts',
    '09ef906d9676cf60969618cd0e7581f5.ts',
    '3573545e5f9ebfea60f2daf89a5c22bc.ts',
    'b592c028181c7521d087083cb4ede172.ts',
  ],
];
const _fengbaoAdHost = 'v.fengbao14.com';
final _fengbaoAdFirstPart = RegExp(r'^(/video/adjump/time/[0-9]{13})0000000\.ts$');
const _maxVerifiedAdSegments = 20;
const _maxFingerprintCandidates = 2;
typedef _AdSegment = ({int durationLine, int uriLine, double seconds, String url});
typedef _AdBlock = ({Set<int> lines, List<Uri>? fingerprintUrls});
enum AdFingerprintResult { verified, mismatch, timeout, unavailable }

typedef AdVerification = ({
  Set<int> removed,
  Set<int> candidates,
  Map<int, AdFingerprintResult> failures,
});
const emptyAdVerification = (
  removed: <int>{},
  candidates: <int>{},
  failures: <int, AdFingerprintResult>{},
);

final _dateRangeAttribute = RegExp(r'([A-Z0-9-]+)=("[^"]*"|[^,"]*)\s*(?:,|$)');

/// AVPlayer schedules these separate assets itself. Drop only their metadata,
/// including updates to the same ID, so the primary video keeps its timeline.
Set<int> hlsInterstitialLines(List<String> lines) {
  const prefix = '#EXT-X-DATERANGE:';
  final drop = <int>{};
  final ids = <String>{};
  final dateRanges = <int, String>{};
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i].trim();
    if (!line.startsWith(prefix)) continue;
    final attributes = {
      for (final match
          in _dateRangeAttribute.allMatches(line.substring(prefix.length)))
        match.group(1)!: match.group(2)!,
    };
    final id = attributes['ID'];
    if (id != null) dateRanges[i] = id;
    if (attributes['CLASS'] == '"com.apple.hls.interstitial"') {
      drop.add(i);
      if (id != null) ids.add(id);
    }
  }
  for (final range in dateRanges.entries) {
    if (ids.contains(range.value)) drop.add(range.key);
  }
  return drop;
}

/// 已核验的中插要求完整的分片组和两侧断点。忽略会变化的查询参数，
/// 允许广告在节目中移动。
///
/// 命中时返回 EXTINF、URI 和入口断点行号，保留恢复正片的断点。
/// 同形状但路径不同的块需要内容校验，避免交给域名等启发式判定。
Future<AdVerification> verifiedAdLines(
  List<String> lines,
  Uri base, {
  Future<AdFingerprintResult> Function(List<Uri>)? checkFingerprint,
}) async {
  final removed = <int>{};
  final needsFingerprint = <int>{};
  final candidates = <_AdBlock>[];
  final failures = <int, AdFingerprintResult>{};
  final block = <_AdSegment>[];
  var leftBoundary = -1;
  var leftSegment = 0;
  var segmentCount = 0;
  var durationLine = -1;
  double? duration;
  _AdBlock? pending;
  var vod = false;

  for (var i = 0; i < lines.length; i++) {
    final line = lines[i].trim();
    if (line.isEmpty) continue;
    if (line == '#EXT-X-DISCONTINUITY') {
      pending = leftBoundary >= 0 && leftSegment > 0
          ? _verifiedAdBlock(block, base, leftBoundary)
          : null;
      block.clear();
      leftBoundary = i;
      leftSegment = segmentCount;
    } else if (line.startsWith('#EXTINF:')) {
      durationLine = i;
      duration = double.tryParse(line.substring(8).split(',').first);
    } else if (line == '#EXT-X-ENDLIST') {
      vod = true;
    } else if (line.startsWith('#')) {
      // 字节范围、初始化片或加密序列号会影响拼接，留给已有过滤逻辑。
      if ((line.startsWith('#EXT-X-KEY:') &&
              line != '#EXT-X-KEY:METHOD=NONE') ||
          line.startsWith('#EXT-X-BYTERANGE:') ||
          line.startsWith('#EXT-X-MAP:')) {
        return emptyAdVerification;
      }
    } else {
      if (duration == null || !duration.isFinite || duration <= 0) {
        return emptyAdVerification;
      }
      // 闭合断点后确实有正片分片，才确认这个块能安全剔除。
      if (pending != null) {
        if (pending.fingerprintUrls == null) {
          removed.addAll(pending.lines);
        } else {
          needsFingerprint.addAll(pending.lines);
          if (candidates.length < _maxFingerprintCandidates) {
            candidates.add(pending);
          }
        }
        pending = null;
      }
      if (leftBoundary >= 0 && block.length <= _maxVerifiedAdSegments) {
        block.add((
          durationLine: durationLine,
          uriLine: i,
          seconds: duration,
          url: line,
        ));
      }
      segmentCount++;
      duration = null;
    }
  }
  if (!vod) return emptyAdVerification;
  if (checkFingerprint != null && candidates.isNotEmpty) {
    await Future.wait(candidates.map((candidate) async {
      final result = await checkFingerprint(candidate.fingerprintUrls!);
      if (result == AdFingerprintResult.verified) {
        removed.addAll(candidate.lines);
      } else {
        for (final line in candidate.lines) {
          failures[line] = result;
        }
      }
    }));
  }
  return (removed: removed, candidates: needsFingerprint, failures: failures);
}

_AdBlock? _verifiedAdBlock(List<_AdSegment> block, Uri base, int boundary) {
  if (block.length < 2 || block.length > _maxVerifiedAdSegments) return null;
  final urls = <Uri>[];
  for (final segment in block) {
    final relative = Uri.tryParse(segment.url);
    if (relative == null) return null;
    final uri = base.resolveUri(relative);
    if ((uri.scheme != 'http' && uri.scheme != 'https') || uri.host.isEmpty) {
      return null;
    }
    urls.add(uri);
  }
  final lines = {
    boundary,
    for (final item in block) ...[item.durationLine, item.uriLine],
  };

  final first = urls.first;
  if (first.host == _fengbaoAdHost) {
    final asset = _fengbaoAdFirstPart.firstMatch(first.path)?.group(1);
    // 这条线路把广告重新切片，素材编号可以变化。同一组内必须是该广告
    // 目录下同一素材的完整连续序号，播放列表还需用两个断点框住整组。
    if (asset != null) {
      var total = 0.0;
      for (var i = 0; i < block.length; i++) {
        if (urls[i].host != _fengbaoAdHost ||
            urls[i].path != '$asset${i.toString().padLeft(7, '0')}.ts') {
          return null;
        }
        total += block[i].seconds;
      }
      return total <= 60 ? (lines: lines, fingerprintUrls: null) : null;
    }
  }

  if (_matchesDurations(block, _mxdmAdDurations)) {
    // Same creative, independently encoded on two CDNs. With changed paths,
    // classify from the bytes rather than the surrounding show's bitrate.
    final knownFiles = _mxdmAdFiles.any((files) {
      for (var i = 0; i < files.length; i++) {
        if (!urls[i].path.endsWith('/${files[i]}')) return false;
      }
      return true;
    });
    return (lines: lines, fingerprintUrls: knownFiles ? null : urls);
  }

  if (!_matchesDurations(block, _lzAdDurations)) return null;
  var samePaths = true;
  for (var i = 0; i < block.length; i++) {
    if (urls[i].path != '$_lzAdPath$i.ts') samePaths = false;
  }
  return (lines: lines, fingerprintUrls: samePaths ? null : urls);
}

bool _matchesDurations(List<_AdSegment> block, List<double> expected) {
  if (block.length != expected.length) return false;
  for (var i = 0; i < block.length; i++) {
    if (block[i].seconds != expected[i]) return false;
  }
  return true;
}

const _cueOut = '#EXT-X-CUE-OUT';
const _cueIn = '#EXT-X-CUE-IN';
const _maxCueSeconds = 150.0;
final _cueDuration = RegExp(
  r'(?:^|,)\s*DURATION\s*=\s*(?:"([\d.]+)"|([\d.]+))\s*(?=,|$)',
  caseSensitive: false,
);

/// Keep any fragment that straddles a declared ad boundary.
bool containsWholeAdSegment(List<AdRange> ranges, double startMs, double endMs) {
  if (ranges.isEmpty || !startMs.isFinite || !endMs.isFinite) return false;
  final start = startMs.round();
  final end = endMs.round();
  return end > start &&
      ranges.any((range) => start >= range.startMs && end <= range.endMs);
}

/// 从 m3u8 文本里识别**播放列表声明的**广告区间。
///
/// 解析不了 / 没有 cue 标记 → 返回空列表（调用方照常处理）。
List<AdRange> detectAdRanges(String text) {
  final lines = text.split(RegExp(r'\r?\n'));
  var acc = 0.0;
  double? outStart;
  double? outDuration;
  final ranges = <AdRange>[];

  for (final raw in lines) {
    final l = raw.trim();
    if (l.isEmpty) continue;
    if (l == _cueOut || l.startsWith('$_cueOut:')) {
      outStart ??= acc;
      if (l.length > _cueOut.length) {
        final payload = l.substring(_cueOut.length + 1).trim();
        final duration = _cueDuration.firstMatch(payload);
        final d = double.tryParse(duration?.group(1) ?? duration?.group(2) ?? payload);
        if (d != null && d > 0 && d <= _maxCueSeconds) outDuration ??= d;
      }
      continue;
    }
    if (l == _cueIn || l.startsWith('$_cueIn:')) {
      if (outStart != null && acc > outStart) {
        // 区间上限：超过 150s 的「广告」多半是 cue 标错，不删
        if (acc - outStart <= _maxCueSeconds) {
          ranges.add((
            startMs: (outStart * 1000).round(),
            endMs: (acc * 1000).round(),
          ));
        }
      }
      outStart = null;
      outDuration = null;
      continue;
    }
    if (l.startsWith('#EXTINF')) {
      final body = l.split(':').length > 1 ? l.split(':')[1] : '';
      final d = double.tryParse(body.split(',').first.trim());
      if (d == null || !d.isFinite || d <= 0) continue;
      acc += d;
      // 只有 CUE-OUT（没有 CUE-IN）但声明了时长：到点自动闭合
      if (outStart != null && outDuration != null) {
        if (acc >= outStart + outDuration) {
          ranges.add((
            startMs: (outStart * 1000).round(),
            endMs: ((outStart + outDuration) * 1000).round(),
          ));
          outStart = null;
          outDuration = null;
        }
      }
    }
  }
  return ranges;
}

/// 把命中 [detectAdRanges] 的分片**物理删除**（连同它的 `#EXTINF` / `#EXT-X-DISCONTINUITY`）。
///
/// 返回新文本与被删片数。广告不会进入播放器时间轴，因此：
///   · 不会「播到一半跳一下」；
///   · 也不会因为 seek 把原片内容一起跳过（用户最在意的一点）。
///
/// 关键细节：`#EXT-X-KEY` / `#EXT-X-MAP` 这类**全局标签不能跟着广告片一起删**，
/// 否则后续正片会解密失败/缺初始化段。这里只删 `EXTINF` + URI + DISCONTINUITY。
({String text, int dropped}) stripAdSegments(String text) =>
    stripAdRanges(text, detectAdRanges(text));

/// 按**给定的**广告区间删除分片（探针结果 + CUE 标记可以合并后一起传进来）
({String text, int dropped}) stripAdRanges(String text, List<AdRange> ranges) {
  if (ranges.isEmpty) return (text: text, dropped: 0);

  final lines = text.split(RegExp(r'\r?\n'));
  final out = <String>[];
  final carry = <String>[]; // 不能随广告片删除的全局标签
  String? extinf;
  var disc = false;
  var acc = 0.0;
  var dropped = 0;

  void flushCarry() {
    if (carry.isEmpty) return;
    out.addAll(carry);
    carry.clear();
  }

  for (final raw in lines) {
    final line = raw.trim();
    if (line.isEmpty) {
      out.add('');
      continue;
    }
    if (line.startsWith('#EXTINF')) {
      extinf = line;
      continue;
    }
    if (line.startsWith('#EXT-X-DISCONTINUITY')) {
      disc = true;
      continue;
    }
    if (line.startsWith('#')) {
      carry.add(line);
      continue;
    }

    final dur = extinf == null
        ? 4.0
        : (double.tryParse(
                (extinf!.split(':').length > 1 ? extinf!.split(':')[1] : '')
                    .split(',')
                    .first
                    .trim()) ??
            4.0);
    final start = acc;
    final end = acc + dur;
    // 【精准模式 A】整片包含才删（边界片保留，正片 0 损失）
    final hit = containsWholeAdSegment(ranges, start * 1000, end * 1000);
    acc = end;
    if (hit) {
      dropped++;
      extinf = null;
      disc = false;
      continue;
    }
    flushCarry();
    if (disc) {
      out.add('#EXT-X-DISCONTINUITY');
      disc = false;
    }
    if (extinf != null) out.add(extinf!);
    out.add(line);
    extinf = null;
  }
  flushCarry();
  return (text: out.join('\n'), dropped: dropped);
}
