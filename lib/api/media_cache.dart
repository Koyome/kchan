/// 播放媒体磁盘缓存（**仅移动端启用**）
///
/// ## 为什么需要这一层
///
/// 用户反馈（v2.1.15）：
///   1. 「切换线路后加载明显变慢、缓存像是没了」；
///   2. 「重新进入播放又要重新缓冲」；
///   3. 「拖进度条/开倍速就转圈」；
///   4. 想要「进度条上能看出哪里已经缓存了」。
///
/// 这些问题的共同根因是：**libmpv 的缓存只存在于「当前这个播放器实例」里**。
/// 换线路 / 重进播放 / 看门狗重建播放器 → 旧的 Player 实例被 dispose，
/// 它内存里的 demuxer 缓存随之消失，所有分片重新下载。
///
/// Kazumi 也只在会话内缓存（`PlaybackCachePolicy` 只设
/// `demuxer-max-bytes`），所以「换线路仍然快」在纯 mpv 方案里做不到。
///
/// ## 做法
///
/// 起一个**只监听 127.0.0.1 的本地 HTTP 代理**，把 mpv 的请求接过来：
///
/// ```
///   mpv ──▶ http://127.0.0.1:<port>/p/<id>   (改写过的 m3u8)
///                └─▶ 分片 /s/<id> ──▶ 命中磁盘 → 直接读文件（毫秒级）
///                                └─▶ 未命中   → 回源 + 边下边写盘
/// ```
///
/// 于是：
///   - **分片落盘**，跨播放器实例、跨线路切换、跨 App 重启都还在；
///   - 重新进入同一集 / 切回上一条线路 → 直接读盘，不再回源；
///   - 已缓存的分片区间可以**精确算出来**（进度条的缓存层，见 `cachedRanges`）；
///   - 可以主动 `prefetch`（下一集预热）——纯 mpv 方案做不到这件事。
///
/// ## 安全阀
///
/// 任何一步失败（端口占用 / 目录不可写 / 上游异常）都**退回直连地址**，
/// 播放行为与改动前完全一致 —— 这是「不许因为缓存把播放搞挂」的底线。
///
/// 只在 Android/iOS 调用（`player_page` 里用 `_isAndroid` 把关），
/// 桌面端一行都不会走到这里（红线：电脑端不许改动）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

import 'ad_detect.dart';
import 'ad_probe.dart';
import 'ad_trace_playlist.dart';
import 'ad_playback_log.dart';
import 'diag_log.dart' show kLog;
import '../store/local_store.dart';
import 'playback_probe.dart';

/// 一个待代理的地址（播放列表 / 分片 / 密钥都算）
class _Target {
  _Target(this.id, this.url, this.headers, {required this.playlist});
  final String id;
  final String url;
  final Map<String, String> headers;
  final bool playlist;

  /// 这个分片属于哪些播放列表（用于「已缓存区间」统计）
  final Set<String> owners = {};
  Set<String>? adTraceChildren;
  int adTraceLastRead = 0;
  String? adTraceRedirect;
}

class _Playlist {
  _Playlist(this.text, this.base);

  final String text;
  final Uri base;
  List<String> get lines => text.split(RegExp(r'\r?\n'));
  Future<AdVerification>? verified;
}

/// 播放列表里的一个分片（用于把「已缓存」换算成时间区间）
class _Seg {
  _Seg(this.targetId, this.startMs, this.endMs, this.fileName);
  final String targetId;
  final int startMs;
  final int endMs;

  /// 磁盘文件名（改写播放列表时就算好，避免每秒重复 sha1 整个列表）
  final String fileName;
}

/// [MediaCache.prepare] 的返回值：给播放页用的句柄。
class MediaCacheHandle {
  const MediaCacheHandle({
    required this.playUrl,
    required this.directUrl,
    this.playlistId,
    this.fileCacheKey,
    this.proxied = false,
  });

  /// 交给播放器的地址（命中缓存代理时是 127.0.0.1 的改写地址）
  final String playUrl;

  /// 原始直连地址（代理不可用时用这个）
  final String directUrl;

  /// 播放列表 id（查「已缓存区间」用）
  final String? playlistId;

  /// mp4 缓存文件的 key（查「已缓存前缀」用）
  final String? fileCacheKey;

  /// 是否真的走了代理
  final bool proxied;

  static const direct = MediaCacheHandle(playUrl: '', directUrl: '');
}

/// 进程级单例：整个 App 只开一个本地端口。
class MediaCache {
  MediaCache._();
  static final MediaCache instance = MediaCache._();

  /// 总开关（播放页按平台打开；桌面端永远不打开）
  static bool enabled = false;

  /// 测试用：强制指定缓存目录（避免依赖 path_provider 插件）
  static Directory? overrideDir;

  /// 播放列表就绪后是否自动高并发预取（测试里可关掉）
  static bool autoPrefetch = true;

  /// 磁盘上限：2GB（约 6~8 集 1080p）。超出按 LRU 淘汰。
  static const int capBytes = 2 * 1024 * 1024 * 1024;

  HttpServer? _srv;
  Future<bool>? _starting;
  int _port = 0;
  Directory? _dir;

  final Map<String, _Target> _targets = {};
  final Map<String, String> _targetByKey = {};
  final Map<String, List<_Seg>> _playlistSegs = {};

  /// 【v2.1.18】每条播放列表**实际剔除**的广告秒数。
  /// 播放器侧靠它判断「代理到底剔没剔」：剔了要忽略直连扫描（时间轴已变），
  /// 没剔就说明判据没命中，必须让直连扫描兜底（否则广告照播）。
  final Map<String, int> _adStrippedSec = {};

  /// 多码率主列表 → 子列表映射：mpv 实际拉的是子列表，
  /// 分片与「已缓存区间」都挂在子列表上。
  final Map<String, String> _childOf = {};
  final Map<String, DateTime> _playlistFetchedAt = {};

  /// 监测：每个播放列表被拉取了几次（同一地址多次内容不同 = 随机注入广告）
  final Map<String, int> _probeFetches = {};
  final _adTracePlaylists = <String, ({int key, AdTracePlaylist trace})>{};
  int _adTraceReadOrder = 0;
  int _nextAdLogId = 0;
  final _adLogs = <String, EpisodeAdReport>{};

  String trackAdPlayback(String url, EpisodeAdReport report) {
    final id = (++_nextAdLogId).toString();
    _adLogs[id] = report;
    final uri = Uri.parse(url);
    return uri.replace(queryParameters: {...uri.queryParameters, 'adlog': id}).toString();
  }

  void stopAdTracking(EpisodeAdReport? report) {
    if (report != null) _adLogs.removeWhere((_, value) => identical(value, report));
  }

  /// Used only for HLS the player opened directly. This sample can differ
  /// from the player's manifest, so its results never claim removal.
  Future<void> sampleDirectAdPlaylist(
    String url,
    Map<String, String> headers,
    EpisodeAdReport report, {
    required bool Function() isCurrent,
  }) async {
    final initial = Uri.tryParse(url);
    if (initial == null || !['http', 'https'].contains(initial.scheme)) return;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    Future<({String text, Uri base})> read(Uri uri) async {
      final req = await client.getUrl(uri);
      headers.forEach((name, value) {
        if (uri.origin != initial.origin &&
            ['authorization', 'cookie', 'proxy-authorization'].contains(name.toLowerCase())) return;
        req.headers.set(name, value);
      });
      final response = await req.close();
      if (response.statusCode != HttpStatus.ok) throw const FormatException('playlist response');
      final bytes = <int>[];
      await for (final part in response) {
        if (bytes.length + part.length > 1024 * 1024) {
          throw const FormatException('playlist sample too large');
        }
        bytes.addAll(part);
      }
      final text = utf8.decode(bytes, allowMalformed: true);
      if (!text.trimLeft().startsWith('#EXTM3U')) throw const FormatException('not HLS');
      return (text: text, base: _responseUrl(uri, response));
    }
    try {
      var sample = await read(initial).timeout(const Duration(seconds: 5));
      if (!isCurrent()) return;
      final variant = RegExp(r'^#EXT-X-STREAM-INF:[^\r\n]*\r?\n([^\r\n#][^\r\n]*)',
          multiLine: true).firstMatch(sample.text)?.group(1);
      if (variant != null) {
        final target = sample.base.resolve(variant.trim());
        if (!['http', 'https'].contains(target.scheme)) throw const FormatException('not HTTP');
        sample = await read(target).timeout(const Duration(seconds: 5));
      }
      final trace = AdTracePlaylist(sample.text, sample.base, const {});
      if (!isCurrent()) return;
      report.useRoute('HLS 直连 · 已做旁路抽查，实际播放清单无法确认');
      if (trace.master || trace.segmentCount == 0) {
        report.useRoute('HLS 直连 · 抽查未读到媒体分片，本集检测未完成');
      } else {
        report.record(trace, sample.base.host, '抽查不参与剔除', sample: true);
      }
    } catch (_) {
      if (isCurrent()) report.useRoute('HLS 直连 · 清单抽查失败，本集检测未完成');
    } finally {
      client.close(force: true);
    }
  }
  final Set<String> _have = {}; // 磁盘上已存在的分片文件名
  int _totalBytes = 0;
  int _nextId = 1;
  bool _evicting = false;
  int _segDiag = 0;

  /// 正在写入的 mp4 缓存文件（同一文件不允许并发 append）
  final Set<String> _fileWriting = {};

  /// mp4 缓存进度（字节）：key = 文件名
  final Map<String, int> _fileSizes = {};

  /// 已经开始预取的播放列表（每个列表只跑一次）
  final Set<String> _prefetchStarted = {};

  /// 正在下载的分片文件名（客户端请求与预取共用，避免同一分片重复下载/写坏）
  final Set<String> _inflight = {};
  final Set<String> _prewarming = {};
  final Map<String, int> _fileTotals = {};
  bool _prefetching = false;

  /// 【v2.2.0】同时进行的「播放列表预取」数量上限。
  ///
  /// 旧实现里每条播放列表都会开 16 路并发；用户快速切 3~4 集时就是
  /// 48~64 条长连接同时下载 → CPU/内存/带宽全被挤爆，表现为卡顿甚至被系统杀。
  /// 限到 2 条（当前集 + 刚切走的那一集）既能保住「开场缓存过半」，
  /// 又不会在切换风暴里失控。
  static int _activePrefetchLoops = 0;
  static const int _maxActivePrefetchLoops = 2;

  /// 预热任务是否在跑（避免上一集预热把当前播放的带宽抢光）
  bool get isPrefetching => _prefetching;

  int get port => _port;

  bool get started => _srv != null;

  /// 缓存目录下的统计（设置页展示 / 日志用）
  ({int files, int bytes}) get stats =>
      (files: _have.length, bytes: _totalBytes);

  Future<Directory?> _ensureDir() async {
    if (_dir != null) return _dir;
    try {
      final base = overrideDir ?? await getApplicationSupportDirectory();
      final d = overrideDir != null
          ? base
          : Directory('${base.path}/media_cache');
      if (!await d.exists()) await d.create(recursive: true);
      _dir = d;
      await _loadExisting(d);
      return d;
    } catch (e) {
      kLog('[缓存] 目录不可用（回退直连）: $e');
      return null;
    }
  }

  /// 启动时扫一遍已有分片，恢复「已缓存」集合与总大小
  Future<void> _loadExisting(Directory d) async {
    try {
      // 先读 .len（mp4 总大小），这样重启后也能判断「缓存是否完整」
      await for (final ent in d.list(followLinks: false)) {
        if (ent is! File) continue;
        final name = _baseName(ent.path);
        if (!name.endsWith('.len')) continue;
        try {
          final key = name.substring(0, name.length - 4);
          final v = int.tryParse((await ent.readAsString()).trim());
          if (v != null && v > 0) _fileTotals[key] = v;
        } catch (_) {}
      }
      await for (final ent in d.list(followLinks: false)) {
        if (ent is! File) continue;
        final name = _baseName(ent.path);
        if (!name.startsWith('seg-')) continue;
        if (name.endsWith('.len') || name.endsWith('.part')) continue;
        try {
          final len = await ent.length();
          _have.add(name);
          _fileSizes[name] = len;
          _totalBytes += len;
        } catch (_) {}
      }
      kLog('[缓存] 已有分片 ${_have.length} 个，'
          '${(_totalBytes / 1024 / 1024).toStringAsFixed(1)}MB');
    } catch (e) {
      kLog('[缓存] 扫描旧分片失败: $e');
    }
  }

  /// 启动本地代理（幂等）。成功返回 true。
  Future<bool> ensureStarted() async {
    if (_srv != null) return true;
    if (!enabled) return false;
    // 并发调用（initState 的预热 + prepare）只允许起一次端口，
    // 否则会绑出两个 127.0.0.1 端口，前一个泄漏。
    final running = _starting;
    if (running != null) return running;
    final f = _startInternal();
    _starting = f;
    try {
      return await f;
    } finally {
      _starting = null;
    }
  }

  Future<bool> _startInternal() async {
    final d = await _ensureDir();
    if (d == null) return false;
    try {
      final srv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _srv = srv;
      _port = srv.port;
      srv.listen(_handle, onError: (Object e) {
        // 单条连接出错不能让服务挂掉
        kLog('[缓存] 代理连接异常（忽略）: $e');
      });
      kLog('[缓存] 本地代理已启动 http://127.0.0.1:$_port '
          '（上限 ${capBytes ~/ (1024 * 1024)}MB）');
      return true;
    } catch (e) {
      kLog('[缓存] 端口绑定失败（回退直连）: $e');
      _srv = null;
      return false;
    }
  }

  /// 【v2.1.17】强制让代理解析一次播放列表（并触发预取）。
  ///
  /// 走缓存代理时，列表是**播放器请求时才解析**的；而「起播前等缓存过半」的
  /// 门限在创建播放器之前，那时还没解析 → 统计是 0/0，门限会直接跳过（实测）。
  /// 这里主动拉一次本地 `/p/<id>`，把分片表与预取都启动起来。
  /// 【v2.2.0 · xigua/429】带 429 重试的分片拉取（最多 2 次重试，每次等 1.5s）
  Future<HttpClientResponse> _fetchSegmentWith429Retry(
      HttpClient client, _Target t, String? range) async {
    for (var attempt = 0; attempt <= 2; attempt++) {
      final ureq = await client.getUrl(Uri.parse(t.url));
      t.headers.forEach((k, v) => ureq.headers.set(k, v));
      if (range != null) ureq.headers.set(HttpHeaders.rangeHeader, range);
      final resp =
          await ureq.close().timeout(const Duration(seconds: 20));
      if (resp.statusCode != 429 || attempt == 2) return resp;
      kLog('[缓存] 分片收到 429（限流），等 1.5s 重试（第 ${attempt + 1}/2 次）');
      // 429 的 body 也要读完释放连接
      try {
        await resp.drain<void>();
      } catch (_) {}
      await Future<void>.delayed(const Duration(milliseconds: 1500));
    }
    // 不会到这（上面 return 了），但编译器需要
    throw StateError('unreachable');
  }

  Future<void> primePlaylist(String playlistUrl) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6);
    try {
      // 多码率主列表只含子列表地址：要**继续往下拉一层**，分片表才在子列表上。
      // 实测 index.m3u8 → 2000k/hls/mixed.m3u8（365 片），
      // 只拉主列表的话 segmentStats 永远是 0/0（门限因此空转 8 秒）。
      var url = playlistUrl;
      for (var depth = 0; depth < 3; depth++) {
        final req = await client.getUrl(Uri.parse(url));
        final resp = await req.close().timeout(const Duration(seconds: 12));
        final body = await utf8.decoder.bind(resp).join();
        // 【v2.2.0】已有分片 → 到位了
        if (body.contains('#EXTINF')) return;
        // ① 代理改写过的子列表（/p/123）
        final sub = RegExp(r'^/p/(\d+)$', multiLine: true).firstMatch(body);
        if (sub != null) {
          url = '$baseLocalUrl/p/${sub.group(1)}';
          continue;
        }
        // 【v2.2.0 · xigua 修复】主列表（#EXT-X-STREAM-INF）：分片在子列表上，
        // 代理的改写只处理分片 URI、不处理子列表引用 → 这里手动跟一层。
        // 拿到子列表的相对/绝对地址，解析出绝对 URL 再走代理。
        if (body.contains('#EXT-X-STREAM-INF')) {
          final lines = body.split('\n');
          String? subUri;
          for (var i = 0; i < lines.length && subUri == null; i++) {
            if (!lines[i].trim().startsWith('#EXT-X-STREAM-INF')) continue;
            for (var j = i + 1; j < lines.length; j++) {
              final l = lines[j].trim();
              if (l.isEmpty || l.startsWith('#')) continue;
              subUri = l;
              break;
            }
          }
          if (subUri != null) {
            // 子列表地址是相对主列表的 → 先取主列表的原始地址再 resolve
            final target = _targets[Uri.parse(url).pathSegments.last];
            final baseRaw = target?.url;
            if (baseRaw != null) {
              final abs = Uri.parse(baseRaw).resolve(subUri).toString();
              // 注册子列表并走代理
              final pid = _register(abs, target?.headers ?? const {},
                  playlist: true);
              url = '$baseLocalUrl/p/$pid';
              kLog('[缓存] 主列表 → 子列表: $abs');
              continue;
            }
          }
        }
        return; // 没有子列表引用也没分片 → 放弃
      }
    } catch (e) {
      kLog('[缓存] 预解析播放列表失败（忽略）: $e');
    } finally {
      client.close(force: true);
    }
  }

  String get baseLocalUrl => 'http://127.0.0.1:$_port';

  /// 播放列表就绪后立刻开始高并发预取（用户要求：开场就要「缓存过半」）。
  ///
  /// 12 路并发直接怼满出口带宽；mpv 自己要的分片若正好在预取队列里，
  /// 会走直连（`_proxySegment` 检测 `_inflight` 后不重复落盘），不会互相写坏。
  void _maybeStartPrefetch(String playlistId, {bool isVod = true}) {
    if (!enabled || !autoPrefetch || !isVod) return;
    if (!_prefetchStarted.add(playlistId)) return;
    if (_activePrefetchLoops >= (Platform.isWindows ? 1 : _maxActivePrefetchLoops)) {
      _prefetchStarted.remove(playlistId);
      kLog('[缓存] 预取已达并发上限（$_activePrefetchLoops 条），本条稍后由'
          '播放器按需拉取');
      return;
    }
    _activePrefetchLoops++;
    unawaited(_prefetchPlaylist(playlistId).whenComplete(() {
      _activePrefetchLoops--;
    }));
  }

  Future<void> _prefetchPlaylist(String playlistId) async {
    final segs = _playlistSegs[playlistId];
    if (segs == null || segs.isEmpty) return;
    final sw = Stopwatch()..start();
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..maxConnectionsPerHost = 24;
    // 上限：超长视频（实测有 2446 片 / 163 分钟）不整盘预取，
    // 否则 2GB 缓存会被一部片子占满、把别的集全部 LRU 淘汰。
    const maxSegments = 900;
    const maxBytes = 900 * 1024 * 1024;
    var next = 0, bytes = 0, done = 0, fail = 0;
    Future<void> worker() async {
      while (true) {
        final i = next++;
        if (i >= segs.length || i >= maxSegments || bytes >= maxBytes) return;
        final s = segs[i];
        final t = _targets[s.targetId];
        if (t == null) continue;
        if (_have.contains(s.fileName) || _inflight.contains(s.fileName)) continue;
        try {
          final n = await _downloadOne(client, t.url, t.headers, s.fileName);
          if (n > 0) {
            bytes += n;
            done++;
          } else {
            fail++;
          }
        } catch (_) {
          fail++;
        }
      }
    }

    try {
      await Future.wait(List.generate(Platform.isWindows ? 3 : 16, (_) => worker()));
    } catch (_) {}
    client.close(force: true);
    final st = segmentStats(playlistId);
    kLog('[缓存] 预取${fail > 0 ? "（$fail 片失败）" : ""}完成 '
        '${(bytes / 1024 / 1024).toStringAsFixed(1)}MB · $done 片 · '
        '${sw.elapsedMilliseconds}ms · 覆盖 ${st.cached}/${st.total} 片');
  }

  /// 把解析结果转成「可以交给播放器」的地址。
  ///
  /// 不是 HLS → 原样返回（不回退行为、不改变 mp4 的播放路径）。
  Future<MediaCacheHandle> prepare(
    String url,
    Map<String, String> headers, {
    bool isHls = false,
  }) async {
    if (!enabled) {
      return MediaCacheHandle(playUrl: url, directUrl: url);
    }
    // 【v2.2.0 · 去广告硬保证之一】HLS 判定不能只看 `.m3u8` 后缀：
    // 实测有源的播放列表地址完全不带后缀（`.../index?sign=...`），
    // 旧逻辑会直接跳过代理 → 广告整段照播。
    // 现在由调用方把「解析结果类型是 HLS」告诉我们，一起作为判据。
    final playlistish = isHls || _looksPlaylist(url);
    // 【v2.1.16】mp4 直链也接管：这类源（7sefun / DM84 等）换线路、
    // 重新进入都要从头下载，是「很卡、没缓存」的主要来源。
    if (!playlistish && !_looksMp4(url)) {
      return MediaCacheHandle(playUrl: url, directUrl: url);
    }
    if (!await ensureStarted()) {
      return MediaCacheHandle(playUrl: url, directUrl: url);
    }
    try {
      // ═══════════════════════════════════════════════════════════════
      // mp4：**不接管播放**，改成「后台整片缓存 + 命中后播本地文件」
      //
      // 实测（7sefun）：mp4 的 moov 在文件末尾，播放器要发 3~4 个 Range
      // 请求（读头→跳尾读 moov→跳回首帧）。把这条路也套一层本地代理，
      // 每个请求都要重新跟一次 302，反而把首帧从 3.7s 拖到 14s。
      //
      // 所以：播放直连（播放页自己跟 302；`seekable=1` 让 mpv 敢跳尾），
      // 缓存改由后台整片下载完成 —— 第二次播放直接播本地文件，秒开且完全不回源。
      // ═══════════════════════════════════════════════════════════════
      if (!playlistish) {
        final key = _fileNameFor(url);
        final cached = _completeFileOf(key);
        if (cached != null) {
          kLog('[缓存] mp4 命中完整缓存，直接播本地文件: ${_baseName(cached.path)}');
          return MediaCacheHandle(
            playUrl: cached.path,
            directUrl: url,
            fileCacheKey: key,
          );
        }
        return MediaCacheHandle(
          playUrl: url,
          directUrl: url,
          fileCacheKey: key,
        );
      }
      // 【自检】代理链路必须先能吐出合法 m3u8，才允许交给播放器。
      // 这一跳是本机回环（毫秒级），但能挡掉「改写出错 → 播放器直接报错」
      // 这类会把用户带进换源循环的事故。
      //
      // 【v2.2.0】自检失败重试一次（上游偶发超时/一次 302 抖动都会让首测失败），
      // 两次都失败才认为代理不可用 —— 因为「代理不可用 = 广告拦不住」。
      for (var attempt = 0; attempt < 2; attempt++) {
        final pid = _register(url, headers, playlist: true);
        final proxied = 'http://127.0.0.1:$_port/p/$pid';
        final ok = await _selfCheck(proxied);
        if (ok) {
          return MediaCacheHandle(
            playUrl: proxied,
            directUrl: url,
            playlistId: pid,
            proxied: true,
          );
        }
        kLog('[缓存] 代理自检未通过（第 ${attempt + 1}/2 次）: '
            '${url.split('?').first}');
        if (attempt == 0) {
          await Future<void>.delayed(const Duration(milliseconds: 400));
        }
      }
      kLog('[缓存] 代理两次自检都失败，转「本地剔除广告」兜底: '
          '${url.split('?').first}');
      return MediaCacheHandle(playUrl: url, directUrl: url);
    } catch (e) {
      kLog('[缓存] 登记播放列表失败（回退直连）: $e');
      return MediaCacheHandle(playUrl: url, directUrl: url);
    }
  }

  /// 【v2.2.0 · 去广告硬保证之二】代理不可用时的兜底：
  /// 自己下载播放列表 → 剔除广告分片 → 分片地址绝对化 → 写成临时 .m3u8 →
  /// 交给播放器的是一个**本地文件**。
  ///
  /// 这样即便本地代理起不来（端口占用/上游首测抖动），广告也**不可能**进播放器：
  /// 它从一开始就不在这份列表里。代价是这一条不走分片缓存（可接受，
  /// 因为代理正常运行的概率远高于失败）。
  ///
  /// 返回本地文件路径；失败返回 null（调用方退回直连并告警）。
  Future<String?> buildStrippedPlaylistFile(
    String url,
    Map<String, String> headers, {
    void Function(AdTracePlaylist)? onAdTrace,
  }) async {
    HttpClient? client;
    try {
      client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 10)
        ..autoUncompress = true;
      try {
        final uri = Uri.parse(url);
        final req = await client.getUrl(uri);
        headers.forEach((k, v) => req.headers.set(k, v));
        final res = await req.close().timeout(const Duration(seconds: 15));
        if (res.statusCode != 200 && res.statusCode != 206) {
          _logAdFetch(url, res, id: 'local', attempt: 1);
          kLog('[去广告] 播放列表 HTTP ${res.statusCode}');
          return null;
        }
        final base = _responseUrl(uri, res);
        final text = await utf8.decoder.bind(res).join();
        _logAdFetch(url, res, id: 'local', attempt: 1, text: text);
        if (!text.contains('#EXTM3U')) return null;
        // 主列表（多码率）不含广告分片：交给播放器自己选码率
        if (text.contains('#EXT-X-STREAM-INF')) {
          kLog('[去广告] 主播放列表（无分片），跳过本地剔除');
          return null;
        }
        final stripped = await _stripForLocalFile(
          text,
          base,
          headers,
          onAdTrace: onAdTrace,
        );
        final dir = Directory.systemTemp;
        final f = File(
            '${dir.path}${Platform.pathSeparator}kchan_adfree_${DateTime.now().millisecondsSinceEpoch}.m3u8');
        await f.writeAsString(stripped, flush: true);
        kLog('[去广告] 已生成本地去广告播放列表: ${f.path}');
        return f.path;
      } finally {
        client.close(force: true);
      }
    } catch (e) {
      kLog('[去广告] 本地剔除失败（将直连）: $e');
      return null;
    }
  }

  /// 剔除广告并把分片地址绝对化，供本地文件兜底使用。
  Future<String> _stripForLocalFile(
    String text,
    Uri base,
    Map<String, String> headers, {
    void Function(AdTracePlaylist)? onAdTrace,
  }) async {
    final lines = const LineSplitter().convert(text);
    final checked = Store.settings.adFilterEnabled
        ? (await AdProbe.verifiedLines(lines, base, headers)).removed
        : const <int>{};
    final filterEnabled = Store.settings.adFilterEnabled;
    final ranges = filterEnabled ? detectAdRanges(text) : const <AdRange>[];
    final verified = filterEnabled ? checked : const <int>{};
    final out = <String>[];
    var accMs = 0.0;
    var pendingDur = 0.0;
    var pendingExtinf = '';
    var dropped = 0;
    var verifiedRemoved = 0;
    final droppedLines = onAdTrace == null ? null : <int>{};
    var lineIndex = -1;
    for (final raw in lines) {
      lineIndex++;
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#')) {
        if (line.startsWith('#EXTINF')) {
          pendingExtinf = raw;
          final body = line.contains(':') ? line.split(':')[1] : '';
          pendingDur = double.tryParse(body.split(',').first) ?? 0;
        } else if (line.startsWith('#EXT-X-ENDLIST') ||
            line.startsWith('#EXT-X-VERSION') ||
            line.startsWith('#EXT-X-TARGETDURATION') ||
            line.startsWith('#EXT-X-MEDIA-SEQUENCE') ||
            line.startsWith('#EXT-X-PLAYLIST-TYPE') ||
            line.startsWith('#EXT-X-DISCONTINUITY')) {
          if (!verified.contains(lineIndex)) out.add(raw);
        }
        // 其余标签（含 EXTINF）在遇到 URI 时一起写出
        continue;
      }
      // 这是一条分片 URI
      final startMs = accMs;
      final endMs = accMs + pendingDur * 1000;
      final isVerifiedAd = verified.contains(lineIndex);
      final isAd = isVerifiedAd ||
          ranges.any((range) => startMs < range.endMs && endMs > range.startMs);
      accMs = endMs;
      if (isAd) {
        dropped++;
        if (isVerifiedAd) verifiedRemoved++;
        droppedLines?.add(lineIndex);
        pendingExtinf = '';
        pendingDur = 0;
        continue;
      }
      if (pendingExtinf.isNotEmpty) {
        out.add(pendingExtinf);
        pendingExtinf = '';
      }
      out.add(base.resolve(line).toString());
      pendingDur = 0;
    }
    if (onAdTrace != null) {
      try {
        onAdTrace(AdTracePlaylist(text, base, droppedLines!));
      } catch (_) {
        PlaybackProbe.log('AD_LIST', 'id=local traceUnavailable=true');
      }
    }
    if (dropped > 0) {
      kLog('[去广告] 本地列表剔除 $dropped 片（已核验 $verifiedRemoved 片）');
      PlaybackProbe.log('PL',
        'localStrip dropped=$dropped verified=$verifiedRemoved ranges=${ranges.length} '
        'hash=${PlaybackProbe.hash(text)}');
    }
    final head = text.contains('#EXTM3U') ? '#EXTM3U' : '#EXTM3U';
    return '$head\n${out.where((l) => l != '#EXTM3U').join('\n')}\n';
  }

  /// 拉一次本地代理，确认真能解出 m3u8
  Future<bool> _selfCheck(String proxiedUrl) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await client.getUrl(Uri.parse(proxiedUrl));
      final resp = await req.close().timeout(const Duration(seconds: 8));
      if (resp.statusCode != 200) {
        kLog('[缓存] 自检 HTTP ${resp.statusCode}');
        return false;
      }
      final body = await utf8.decoder.bind(resp).join();
      return body.contains('#EXTM3U');
    } catch (e) {
      kLog('[缓存] 自检异常: $e');
      return false;
    } finally {
      client.close(force: true);
    }
  }

  static bool _looksMp4(String url) {
    final u = url.toLowerCase();
    return u.contains('.mp4') || u.contains('.m4v') || u.contains('video/mp4');
  }

  static bool _looksPlaylist(String url) {
    final u = url.toLowerCase();
    if (u.contains('.m3u8')) return true;
    // 少数源把 m3u8 藏在 query 里（?url=xxx.m3u8 已在上面的 contains 命中）
    return false;
  }

  String _register(String url, Map<String, String> headers,
      {required bool playlist}) {
    final key = '$playlist|$url|${headers['Referer'] ?? ''}';
    final exist = _targetByKey[key];
    if (exist != null) return exist;
    final id = (_nextId++).toString();
    final t = _Target(id, url, headers, playlist: playlist);
    _targets[id] = t;
    _targetByKey[key] = id;
    return id;
  }

  // ───────────────────────── HTTP 入口 ─────────────────────────

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    try {
      final segs = req.uri.pathSegments;
      if (segs.length < 2) {
        res.statusCode = HttpStatus.notFound;
        await res.close();
        return;
      }
      final kind = segs[0];
      final id = segs[1];
      final t = _targets[id];
      if (t == null) {
        res.statusCode = HttpStatus.gone;
        await res.close();
        return;
      }
      if (kind == 'p') {
        await _servePlaylist(req, t);
      } else if (kind == 'f') {
        await _serveFile(req, t);
      } else {
        await _serveSegment(req, t);
      }
    } catch (e) {
      kLog('[缓存] 请求处理失败 ${req.uri}: $e');
      try {
        res.statusCode = HttpStatus.badGateway;
        await res.close();
      } catch (_) {}
    }
  }

  Future<void> _servePlaylist(HttpRequest req, _Target t) async {
    final playlist = await _fetchPlaylist(t);
    if (playlist == null) {
      req.response.statusCode = HttpStatus.badGateway;
      await req.response.close();
      return;
    }
    final rawLines = playlist.lines;
    final verification = Store.settings.adFilterEnabled
        ? (playlist.verified ??=
            AdProbe.verifiedLines(rawLines, playlist.base, t.headers))
        : null;
    Set<int> probeAdSegs = const {};
    try {
      if (Store.settings.adFilterEnabled) {
        probeAdSegs = await _probeAdSegs(t, playlist);
      }
    } catch (e) {
      kLog('[去广告] 码率探针失败（本次不删）: $e');
    }
    final logId = req.uri.queryParameters['adlog'];
    final report = _adLogs[logId];
    final rewritten = _rewritePlaylist(
      playlist,
      t,
      rawLines,
      probeAdSegs: probeAdSegs,
      verification: await verification ?? emptyAdVerification,
      adLogId: report == null ? null : logId,
      adReport: report,
    );
    final res = req.response;
    res.headers.contentType =
        ContentType('application', 'vnd.apple.mpegurl', charset: 'utf-8');
    res.headers.set('Access-Control-Allow-Origin', '*');
    res.headers.set('Cache-Control', 'no-cache');
    final bytes = utf8.encode(rewritten.body);
    res.contentLength = bytes.length;
    res.add(bytes);
    await res.close();
    if (report != null && identical(_adLogs[logId], report)) {
      try {
        rewritten.log?.call();
      } catch (_) {
        // Diagnostics must not change the response served to the player.
      }
    }
  }

  /// 拉播放列表（10 秒内同 URL 复用，避免 mpv 频繁刷新打爆源站）
  Future<_Playlist?> _fetchPlaylist(_Target t) async {
    final cached = _playlistFetchedAt[t.id];
    if (cached != null &&
        DateTime.now().difference(cached) < const Duration(seconds: 10)) {
      final memo = _playlistMemo[t.id];
      if (memo != null) return memo;
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    try {
      final url = Uri.parse(t.url);
      final ureq = await client.getUrl(url);
      t.headers.forEach((k, v) => ureq.headers.set(k, v));
      ureq.headers.set(HttpHeaders.acceptEncodingHeader, 'gzip');
      final resp = await ureq.close().timeout(const Duration(seconds: 12));
      if (resp.statusCode != 200) {
        _logAdFetch(t.url, resp, id: t.id, attempt: 1);
        kLog('[缓存] 播放列表 HTTP ${resp.statusCode}: ${t.url}');
        return null;
      }
      final bytes = await resp.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
      var text = utf8.decode(bytes, allowMalformed: true);
      var base = _responseUrl(url, resp);
      _logAdFetch(t.url, resp, id: t.id, attempt: 1, text: text);
      // 【v2.2.2 · 分片粒度自适应】该 CDN 每次请求返回的切法可能不同：
      // 有时 4–6s 细片（广告是独立块，能删），有时 20s 粗片（广告被缝进片内，删不了）。
      // 这里在「粗片」时多拉 1–2 次，挑**分片最细**的那份，保证探针能定位广告。
      final md = _medianSegSeconds(text);
      if (md > 8) {
        for (var k = 0; k < 2; k++) {
          try {
            final r2 = await client.getUrl(url);
            t.headers.forEach((k2, v) => r2.headers.set(k2, v));
            final res2 = await r2.close().timeout(const Duration(seconds: 8));
            if (res2.statusCode == 200) {
              final b2 = await res2.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
              final t2 = utf8.decode(b2, allowMalformed: true);
              _logAdFetch(t.url, res2, id: t.id, attempt: k + 2, text: t2);
              final md2 = _medianSegSeconds(t2);
              if (md2 > 0 && md2 < md) {
                text = t2;
                base = _responseUrl(url, res2);
              }
              if (md2 <= 8) break;
            } else {
              _logAdFetch(t.url, res2, id: t.id, attempt: k + 2);
            }
          } catch (_) {}
        }
      }
      final playlist = _Playlist(text, base);
      _playlistMemo[t.id] = playlist;
      _playlistFetchedAt[t.id] = DateTime.now();
      return playlist;
    } catch (e) {
      if (PlaybackProbe.tracingAds) {
        PlaybackProbe.log('AD_FETCH', 'id=${t.id} error=${e.runtimeType}');
      }
      kLog('[缓存] 拉播放列表失败 ${t.url}: $e');
      return null;
    } finally {
      client.close(force: true);
    }
  }

  final Map<String, _Playlist> _playlistMemo = {};

  static Uri _responseUrl(Uri url, HttpClientResponse response) {
    for (final redirect in response.redirects) {
      url = url.resolveUri(redirect.location);
    }
    return url;
  }

  void _logAdFetch(
    String url,
    HttpClientResponse response, {
    required String id,
    required int attempt,
    String? text,
  }) {
    if (!PlaybackProbe.tracingAds) return;
    String? structure;
    if (text != null && text.contains('#EXTM3U')) {
      try {
        structure = AdTracePlaylist(text, Uri.parse(url), const {}).summary;
      } catch (_) {}
    }
    structure ??= 'manifest=${text == null ? '-' : PlaybackProbe.hash(text)}';
    PlaybackProbe.log(
      'AD_FETCH',
      'id=$id attempt=$attempt status=${response.statusCode} '
      'request=${PlaybackProbe.origin(url)} '
      'response=${PlaybackProbe.responseOrigin(url, response)} '
      'redirects=${response.redirects.length} $structure',
    );
  }

  /// 播放列表的**分片时长中位数**（秒）；不是媒体列表/解析失败 → 0
  double _medianSegSeconds(String text) {
    final durs = <double>[];
    for (final raw in const LineSplitter().convert(text)) {
      final s = raw.trim();
      if (!s.startsWith('#EXTINF')) continue;
      final d = double.tryParse(s.substring(8).split(',').first.trim());
      if (d != null && d > 0) durs.add(d);
    }
    if (durs.isEmpty) return 0;
    durs.sort();
    return durs[durs.length ~/ 2];
  }

  /// 把 m3u8 里的分片地址改写成 `/s/<id>`，**并剔除注入广告块**。
  ///
  /// ## 为什么在代理层剔除，而不是让播放器「跳过」
  ///
  /// 用户反馈 v2.1.16 仍会「莫名插广告」。原因有两层：
  ///   1. 播放器侧的扫描是**另外发一次请求**去拿播放列表，而部分资源站
  ///      会**按请求随机注入广告** —— 扫描拿到的那份没有广告，mpv 播的那份有；
  ///   2. 就算扫到了，seek 跳过也总有几十毫秒的广告画面闪过，用户体验很差。
  ///
  /// 现在改为：**在改写 mpv 实际播放的那份播放列表时同步剔除广告分片**，
  /// 广告根本不会进入播放器的时间轴。
  ///
  /// ## 判据（宁可漏杀，不可错杀）
  ///
  /// 一个「块」= 两段 `#EXT-X-DISCONTINUITY` 之间的连续分片。满足全部条件才剔除：
  ///   · 块长 1~20 片、总时长 ≤ 180s；
  ///   · **且** 命中以下任一强信号：
  ///       a. 播放列表里有广告标记（`ad-injected` / `ppvod-ad` / `#EXT-X-CUE-OUT` …）；
  ///       b. 块内分片域名与全片主域名不同（注入块常来自别的 CDN）；
  ///       c. 分片路径含 ad/advert/sponsor/gg 等字样；
  ///       d. 旧规则：块内分片时长整齐划一（正片极少这么整）。
  /// 【v2.2.2】码率探针（实现见 `ad_probe.dart`，与投屏共用同一套判定）
  ///
  /// 这里只负责把「探针给出的时间区间」映射回分片下标，交给 `_rewritePlaylist` 删除。
  Future<Set<int>> _probeAdSegs(_Target t, _Playlist playlist) async {
    if (!Store.settings.adFilterEnabled) return const {};
    final text = playlist.text;
    final List<AdRange> ranges;
    try {
      ranges = await AdProbe.ranges(
        text: text,
        base: playlist.base,
        headers: t.headers,
      );
    } catch (_) {
      return const {};
    }
    if (ranges.isEmpty) return const {};

    // 解析分片 + 累计时间，找出与广告区间重叠的片
    final out = <int>{};
    var acc = 0.0;
    var dur = 0.0;
    var idx = 0;
    for (final raw in const LineSplitter().convert(text)) {
      final s = raw.trim();
      if (s.isEmpty) continue;
      if (s.startsWith('#EXTINF')) {
        dur = double.tryParse(s.substring(8).split(',').first.trim()) ?? 0;
        continue;
      }
      if (s.startsWith('#')) continue;
      final a = acc;
      final b = acc + dur;
      for (final r in ranges) {
        // 【精准模式 A】只有「整片都在区间内」才删；
        // 跨在边界上的那片保留 —— 宁可残留一点广告，也不切正片。
        if (a * 1000 >= r.startMs - 1 && b * 1000 <= r.endMs + 1) {
          out.add(idx);
          break;
        }
      }
      acc = b;
      dur = 0;
      idx++;
    }
    return out;
  }

  ({String body, void Function()? log}) _rewritePlaylist(
    _Playlist playlist,
    _Target owner,
    List<String> rawLines, {
    Set<int>? probeAdSegs,
    required AdVerification verification,
    String? adLogId,
    EpisodeAdReport? adReport,
  }) {
    final text = playlist.text;
    final base = playlist.base;
    final isVod = text.contains('#EXT-X-ENDLIST');

    // ── ① 解析成条目 ────────────────────────────────────────────────
    final entries = <({String raw, bool isTag, String? uri})>[];
    for (final raw in rawLines) {
      final line = raw.trim();
      if (line.isEmpty) {
        entries.add((raw: '', isTag: true, uri: null));
        continue;
      }
      if (line.startsWith('#')) {
        entries.add((raw: raw, isTag: true, uri: null));
      } else {
        entries.add((raw: raw, isTag: false, uri: line));
      }
    }

    // 分片：EXTINF + URI 成对
    final segs = <({int durIdx, int uriIdx, int durMs, bool disc, String uri})>[];
    var pendingDurIdx = -1;
    var pendingDur = 0;
    var disc = false;
    for (var i = 0; i < entries.length; i++) {
      final e = entries[i];
      if (e.isTag) {
        final l = e.raw.trim();
        if (l.startsWith('#EXT-X-DISCONTINUITY')) disc = true;
        if (l.startsWith('#EXTINF')) {
          pendingDurIdx = i;
          pendingDur = _parseExtinfMs(l);
        }
        continue;
      }
      if (e.uri == null) continue;
      segs.add((
        durIdx: pendingDurIdx,
        uriIdx: i,
        durMs: pendingDur > 0 ? pendingDur : 4000,
        disc: disc,
        uri: e.uri!,
      ));
      pendingDurIdx = -1;
      pendingDur = 0;
      disc = false;
    }

    // ── ② 找广告块 ──────────────────────────────────────────────────
    // 三路证据，命中任一即剔除（宁可少杀，不可把正片砍掉）：
    //   A. 被两段 DISCONTINUITY 夹住、且整块时长整齐（+ 强信号或位于片头）
    //   B. 连续 2~20 片的**域名**与前后都不同（CDN 注入块的典型形态，
    //      不依赖 DISCONTINUITY）
    //   C. 分片路径本身带 ad/advert/sponsor 等字样（且前后分片没有）
    final dropSeg = <int>{};
    // 码率探针命中的分片（外部分析结果）直接并入
    if (probeAdSegs != null && probeAdSegs.isNotEmpty) {
      for (final i in probeAdSegs) {
        if (i < 0 || i >= segs.length) continue;
        dropSeg.add(i);
      }
    }
    if (segs.isNotEmpty) {
      final lower = text.toLowerCase();
      final adMarker = lower.contains('ad-injected') ||
          lower.contains('ad-insert') ||
          lower.contains('ppvod-ad') ||
          lower.contains('advertisement') ||
          lower.contains('sponsor') ||
          lower.contains('#ext-x-cue-out');
      String hostOf(String u) {
        try {
          return base.resolve(u).host;
        } catch (_) {
          return '';
        }
      }

      bool adPath(String u) => RegExp(
              r'(^|[/_.-])(ad|ads|adv|advert\w*|sponsor\w*|gg)([/_.-]|$)',
              caseSensitive: false)
          .hasMatch(u);

      final hostCount = <String, int>{};
      for (final s in segs) {
        if (verification.candidates.contains(s.uriIdx) ||
            verification.removed.contains(s.uriIdx)) {
          continue;
        }
        final h = hostOf(s.uri);
        hostCount[h] = (hostCount[h] ?? 0) + 1;
      }
      final mainHost = hostCount.entries.isEmpty
          ? ''
          : (hostCount.entries.reduce((a, b) => a.value >= b.value ? a : b).key);

      void markBlock(int from, int toExclusive) {
        for (var i = from; i < toExclusive; i++) {
          dropSeg.add(i);
        }
      }

      // 全片中位时长（弱信号判据用）
      final durs = segs.map((s) => s.durMs).toList()..sort();
      final medianDur = durs.isEmpty ? 0 : durs[durs.length ~/ 2];

      // A. 被 DISCONTINUITY 夹住的块
      final marks = <int>[];
      for (var i = 0; i < segs.length; i++) {
        if (segs[i].disc) marks.add(i);
      }
      if (marks.isNotEmpty && marks.first != 0) marks.insert(0, 0);
      // 每个块的时长（「中段短插块」判据要用相邻块长度）
      final blockDur = <double>[];
      for (var k = 0; k < marks.length; k++) {
        final a = marks[k];
        final b = k + 1 < marks.length ? marks[k + 1] : segs.length;
        var d = 0.0;
        for (var i = a; i < b; i++) {
          d += segs[i].durMs;
        }
        blockDur.add(d);
      }
      for (var k = 0; k + 1 < marks.length; k++) {
        final a = marks[k], b = marks[k + 1];
        final len = b - a;
        if (len <= 0 || len > 20) continue;
        var total = 0, mn = 1 << 30, mx = 0, hostDiff = 0, pathAd = 0;
        for (var i = a; i < b; i++) {
          final c = segs[i];
          total += c.durMs;
          if (c.durMs < mn) mn = c.durMs;
          if (c.durMs > mx) mx = c.durMs;
          final h = hostOf(c.uri);
          if (mainHost.isNotEmpty && h.isNotEmpty && h != mainHost) hostDiff++;
          if (adPath(c.uri)) pathAd++;
        }
        if (total > 180000) continue;
        final uniform = (mx - mn) < 60;
        // 广告标记是**全片级**的：一旦命中就把所有块都当广告 → 不能这么用。
        // 只保留「块自己」的证据：换域名 / 路径含 ad。
        final strong = hostDiff >= len || pathAd > 0;
        // 【v2.1.17】弱信号只用「时长档位不同」：
        // 注入广告常是 4s 一片，而正片是 5.5/6/10s —— 整块中位时长明显不同。
        // （不能用「位于片头」判断：真正的片头广告和正片都是从 0 开始的，
        //   实测会把前几片正片误判成广告删掉。）
        final avgDur = total / len;
        final durMismatch = medianDur > 0 &&
            ((avgDur - medianDur).abs() / medianDur) > 0.15;
        // 【v2.1.17 · 真机实测补充】中段「短插块」：
        // 实测 MXdm 的播放列表里，正片是几百片连续段，中间夹着 4 片 / 16.5 秒
        // 的独立块（前后都是长块，且两段 CONNECT 处都有 DISCONTINUITY）——
        // 分片时长并不整齐（6.63/3.33/4.8/1.7），靠「整齐」根本抓不到，
        // 但「一小段孤立插在中段」这个形态非常典型。
        // 只处理**中间**的块：首块可能是 OP、末块可能是预告/ED，不碰。
        final isMiddle = k > 0 && k + 1 < marks.length;
        final shortGap = isMiddle &&
            total <= 30000 &&
            len <= 6 &&
            blockDur[k - 1] > 60000 &&
            blockDur[k + 1] > 60000;
        // 【v2.1.17 · 批量实测修正】注入广告和正片经常用**同样的 4s 切片**，
        // 只看「时长档位差」会漏（实测 891 片列表里 859.7~868.1s 那一段）。
        // 规则按块位置分级，避免把片头/片尾的正片切掉：
        //   · 中间块：整齐 + ≤12 片 → 剔除（中插广告的典型形态）
        //   · 片头块：还要「时长档位不同」或命中强信号才剔除（片头也可能是正片）
        //   · 片尾块：只认强信号（预告/ED 不碰）
        // 【v2.2.2 · 修「删正片」】只保留**强信号**：
        // 广告标记 / 换域名 / 路径含 ad。
        // 「时长整齐」「中段短插块」在本项目实测会误杀 —— 有的源正片本身就
        // 被切成几十个 discontinuity + 整齐 4.17s 小段（DM84），照着删会砍掉
        // 1~2 分钟正片。真正的注入广告改用「码率探针」判定（见 _probeAdSegs）。
        final hit = strong;
        if (!hit) continue;
        markBlock(a, b);
      }

      // B. 换域名块（无 DISCONTINUITY 也能抓）
      var i = 1;
      while (i < segs.length - 1) {
        final h = hostOf(segs[i].uri);
        if (h.isEmpty || h == mainHost || dropSeg.contains(i)) {
          i++;
          continue;
        }
        var j = i;
        while (j < segs.length && hostOf(segs[j].uri) == h) {
          j++;
        }
        final len = j - i;
        final prevHost = hostOf(segs[i - 1].uri);
        final nextHost = j < segs.length ? hostOf(segs[j].uri) : prevHost;
        if (len >= 2 && len <= 20 && prevHost != h && nextHost != h) {
          markBlock(i, j);
        }
        i = j;
      }

      // C. 单点广告路径（前后都正常时才算）
      for (var i = 0; i < segs.length; i++) {
        if (dropSeg.contains(i)) continue;
        if (!adPath(segs[i].uri)) continue;
        final prevOk = i == 0 || !adPath(segs[i - 1].uri);
        final nextOk = i == segs.length - 1 || !adPath(segs[i + 1].uri);
        if (prevOk && nextOk) markBlock(i, i + 1);
      }

      // 同形状的块必须通过内容校验，CDN 轮换本身不足以支持删片。
      dropSeg.removeWhere(
          (index) => verification.candidates.contains(segs[index].uriIdx));

      // D. 播放列表明确声明的 CUE 区间仍由共享规则处理。
      final shared = detectAdRanges(text);
      if (shared.isNotEmpty) {
        var acc = 0;
        for (var i = 0; i < segs.length; i++) {
          final start = acc;
          acc += segs[i].durMs;
          if (shared.any((r) => acc > r.startMs && start < r.endMs)) {
            dropSeg.add(i);
          }
        }
      }
    }

    final toDrop = <int>{}; // entries 下标
    for (final si in dropSeg) {
      final c = segs[si];
      if (c.durIdx >= 0) toDrop.add(c.durIdx);
      toDrop.add(c.uriIdx);
    }

    final adCandidates = dropSeg.length;
    final loggedDetection = adReport == null ? null : <int, String>{
      for (final i in dropSeg)
        segs[i].uriIdx: '过滤规则命中',
      for (final i in probeAdSegs ?? const <int>{})
        if (i >= 0 && i < segs.length && dropSeg.contains(i))
          segs[i].uriIdx: '码率探针命中',
      for (final i in verification.candidates) i: '疑似已知素材（需内容校验）',
      for (final i in verification.removed) i: '已核验的广告分片',
    };
    var dropDecision = isVod ? 'vod' : 'slidingWindow';
    final filterEnabled = Store.settings.adFilterEnabled;
    // 只在点播（有 ENDLIST）里剔除：直播列表一直在变，删了会破坏时间轴
    if (!isVod) toDrop.clear();
    // 用户在设置里关了广告过滤 → 一律不删
    if (!filterEnabled) {
      dropDecision = 'disabled';
      toDrop.clear();
      dropSeg.clear();
    }

    // 单集启发式剔除上限 60 秒，保护正片。
    if (toDrop.isNotEmpty) {
      var totalDropMs = 0;
      for (final si in dropSeg) {
        totalDropMs += segs[si].durMs;
      }
      if (totalDropMs > 60000) {
        dropDecision = 'durationLimit';
        kLog('[去广告] 本集判定删除 ${(totalDropMs / 1000).round()}s > 60s，'
            '放弃启发式剔除（防误删正片）');
        PlaybackProbe.log('ADP',
            'abort total=${(totalDropMs / 1000).round()}s > 60s');
        toDrop.clear();
        dropSeg.clear();
      }
    }
    // 精确核验过的分片独立于启发式判定，避免探针漏检或上限令其恢复播放。
    final verified = isVod && filterEnabled ? verification.removed : const <int>{};
    toDrop.addAll(verified);
    final removed = segs.where((s) => toDrop.contains(s.uriIdx));
    final removedMs = removed.fold<int>(0, (ms, s) => ms + s.durMs);
    final droppedSec = (removedMs / 1000).round();

    // ── 播放监测：记录播放器实际拿到的列表 + 删了什么 ──────────────
    try {
      final n = (_probeFetches[owner.id] ?? 0) + 1;
      _probeFetches[owner.id] = n;
      var totalMs = 0;
      for (final s in segs) {
        totalMs += s.durMs;
      }
      final h = PlaybackProbe.hash(text);
      final verifiedRemoved = removed.where((s) => verified.contains(s.uriIdx)).length;
      PlaybackProbe.log(
        'PL',
        'id=${owner.id} n=$n segs=${segs.length} '
            'dur=${(totalMs / 1000).toStringAsFixed(1)}s '
            'vod=$isVod dropped=${removed.length} verified=$verifiedRemoved '
            'dropMs=$removedMs hash=$h host=${Uri.parse(owner.url).host}',
      );
      // 删掉的片：给出前 6 片的原始行号、时长、间断和来源指纹
      var shown = 0;
      for (final c in removed) {
        if (shown >= 6) break;
        PlaybackProbe.log(
          'CAND',
          'id=${owner.id} line=${c.uriIdx} durMs=${c.durMs} '
            'disc=${c.disc} origin=${PlaybackProbe.origin(base.resolve(c.uri).toString())}',
        );
        shown++;
      }
      if (PlaybackProbe.tracingAds) {
        final key = Object.hash(h, dropDecision, adCandidates,
            Object.hashAllUnordered(toDrop));
        if (_adTracePlaylists[owner.id]?.key != key) {
          final snapshot = AdTracePlaylist(text, base, toDrop);
          _adTracePlaylists.remove(owner.id);
          _adTracePlaylists[owner.id] = (key: key, trace: snapshot);
          if (_adTracePlaylists.length > 24) {
            _adTracePlaylists.remove(_adTracePlaylists.keys.first);
          }
          PlaybackProbe.log(
            'AD_LIST',
            'id=${owner.id} upstream=${PlaybackProbe.origin(owner.url)} '
            'decision=$dropDecision candidates=$adCandidates '
            'probe=${probeAdSegs?.length ?? 0} removed=${removed.length} '
            'verified=$verifiedRemoved '
            '${snapshot.summary}',
          );
        }
      }
    } catch (_) {}

    // ── ③ 输出（改写 URI + 重建时间轴）───────────────────────────────
    final out = <String>[];
    final kept = <_Seg>[];
    final traceChildren =
        _adTracePlaylists[owner.id]?.trace.master == true ? <String>{} : null;
    var cursorMs = 0;
    for (var i = 0; i < entries.length; i++) {
      final e = entries[i];
      if (toDrop.contains(i)) continue;
      if (e.isTag) {
        var l = e.raw;
        if (l.trim().isNotEmpty) {
          l = _rewriteUriAttr(l, owner, base, playlistHint: false);
          if (l.startsWith('#EXT-X-ENDLIST')) {
            _playlistFetchedAt[owner.id] = DateTime.now().add(const Duration(minutes: 5));
          }
        }
        out.add(l);
        continue;
      }
      final line = e.uri!;
      final abs = _resolve(base.toString(), line);
      if (abs == null) {
        out.add(e.raw);
        continue;
      }
      final isSub = _looksPlaylist(abs) || line.contains('.m3u8');
      final id = _register(abs, owner.headers, playlist: isSub);
      _targets[id]?.owners.add(owner.id);
      if (isSub) {
        _childOf[owner.id] = id;
        traceChildren?.add(id);
        out.add(adLogId == null ? '/p/$id' : '/p/$id?adlog=$adLogId');
      } else {
        out.add('/s/$id');
        final idx = segs.indexWhere((s) => s.uriIdx == i);
        final dur = idx >= 0 ? segs[idx].durMs : 4000;
        kept.add(_Seg(id, cursorMs, cursorMs + dur, _fileNameFor(abs)));
        cursorMs += dur;
      }
    }
    if (traceChildren != null &&
        (owner.adTraceChildren?.length != traceChildren.length ||
            !owner.adTraceChildren!.containsAll(traceChildren))) {
      PlaybackProbe.log(
          'AD_CHILD', 'id=${owner.id} children=${traceChildren.take(16).join(',')}');
    }
    owner.adTraceChildren = traceChildren;
    _playlistSegs[owner.id] = kept;

    _adStrippedSec[owner.id] = droppedSec;
    // 每个播放列表都留一行体检日志：命中 0 个也算结论（便于批量核对「是否真的扫过」）
    final mediaSegs = segs.where((s) => !s.uri.toLowerCase().contains('.m3u8')).toList();
    final discCount = mediaSegs.where((s) => s.disc).length;
    kLog('[广告] 播放列表体检：共 ${mediaSegs.length} 片 / DISCONTINUITY $discCount 处'
        '${droppedSec > 0 ? " / 剔除 ${droppedSec}s → 剩 ${kept.length} 片" : " / 未发现广告块"}');
    // 播放列表已就绪 → 立刻开始高并发预取
    _maybeStartPrefetch(owner.id, isVod: isVod);
    return (
      body: out.join('\n'),
      log: adReport == null ? null : () {
        final decision = switch (dropDecision) {
          'disabled' => '广告过滤已关闭',
          'slidingWindow' => '流式清单，保留时间轴',
          'durationLimit' => '启发式命中超过时长保护上限',
          _ => '广告过滤已开启',
        };
        adReport.record(
          AdTracePlaylist(text, base, toDrop, detectedLines: loggedDetection!),
          base.host, decision,
        );
      },
    );
  }

  String _rewriteUriAttr(String line, _Target owner, Uri base,
      {required bool playlistHint}) {
    if (!line.contains('URI="')) return line;
    return line.replaceAllMapped(RegExp(r'URI="([^"]+)"'), (m) {
      final abs = _resolve(base.toString(), m.group(1)!);
      if (abs == null) return m.group(0)!;
      final id = _register(abs, owner.headers, playlist: playlistHint);
      _targets[id]?.owners.add(owner.id);
      return 'URI="/s/$id"';
    });
  }

  static int _parseExtinfMs(String line) {
    final body = line.substring(line.indexOf(':') + 1);
    final comma = body.indexOf(',');
    final numStr = (comma >= 0 ? body.substring(0, comma) : body).trim();
    final v = double.tryParse(numStr) ?? 4.0;
    return (v * 1000).round();
  }

  static String? _resolve(String base, String rel) {
    try {
      return Uri.parse(base).resolve(rel.trim()).toString();
    } catch (_) {
      return null;
    }
  }

  // ───────────────────────── 分片 ─────────────────────────

  Future<void> _serveSegment(HttpRequest req, _Target t) async {
    if (PlaybackProbe.tracingAds) {
      final order = ++_adTraceReadOrder;
      t.adTraceLastRead = order;
      for (final id in t.owners) {
        _targets[id]?.adTraceLastRead = order;
      }
    }
    final name = _fileNameFor(t.url);
    final f = File('${_dir!.path}/$name');
    final range = req.headers.value(HttpHeaders.rangeHeader);
    // 【v2.1.16 · 关键】mpv/ffmpeg 拉 HLS 分片时常带 `Range: bytes=0-`
    // （它想确认服务端支持断点续传）。旧实现把「任何 Range」都当作不可缓存，
    // 结果**一个分片都没落盘** —— 换线路/重进播放当然还是重新下载。
    // `bytes=0-` 等价于「整个文件」，按完整请求处理即可（返回 200 全量）。
    final openEnded = range == null || RegExp(r'^\s*bytes\s*=\s*0\s*-\s*$',
            caseSensitive: false)
        .hasMatch(range);
    final hasRange = !openEnded;

    if (!hasRange && _have.contains(name) && await f.exists()) {
      try {
        final len = await f.length();
        final res = req.response;
        res.headers.contentType =
            _contentTypeFor(t.url);
        res.headers.set('Access-Control-Allow-Origin', '*');
        res.headers.set('Accept-Ranges', 'bytes');
        res.contentLength = len;
        await res.addStream(f.openRead());
        await res.close();
        // 命中磁盘也要更新 LRU（否则热门分片会被冷落淘汰）
        try {
          await f.setLastModified(DateTime.now());
        } catch (_) {}
        return;
      } catch (e) {
        kLog('[缓存] 读分片失败（回源重试）: $e');
      }
    }
    await _proxySegment(req, t, f, hasRange: hasRange, range: hasRange ? range : null);
  }

  // ───────────────────────── mp4（整文件 · 前缀缓存）─────────────────────────
  //
  // 为什么不给 mp4 做「任意 Range 缓存」：要维护稀疏文件 + 区间位图，
  // 复杂度高、出错面大。实测播放器的访问模式是：
  //   · 打开时可能先要个尾部（moov）—— 这种跳读不缓存；
  //   · 正常播放都是从当前位置**顺序往后**读 —— 也就是一条「前缀链」。
  // 所以只缓存「从 0 开始连续下载」的那一段：重进播放、往回拖、切回本线路
  // 都能直接读盘；跳着看的部分不缓存但也不影响播放。

  static ({int start, int? end})? _parseRange(String? h) {
    if (h == null) return null;
    final m = RegExp(r'bytes\s*=\s*(\d+)\s*-\s*(\d*)', caseSensitive: false)
        .firstMatch(h);
    if (m == null) return null;
    final s = int.tryParse(m.group(1) ?? '');
    if (s == null) return null;
    final e = (m.group(2) ?? '').isEmpty ? null : int.tryParse(m.group(2)!);
    return (start: s, end: e);
  }

  Future<void> _serveFile(HttpRequest req, _Target t) async {
    final name = _fileNameFor(t.url);
    final f = File('${_dir!.path}/$name');
    var cachedLen = 0;
    try {
      if (_have.contains(name) && await f.exists()) cachedLen = await f.length();
    } catch (_) {}

    final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
    final range = _parseRange(rangeHeader);

    // ⓪ 整个文件都缓存过 → 完全不回源（重进播放/来回拖都走磁盘）
    final total = await _readTotal(name);
    if (total != null && cachedLen > total) {
      // 历史版本并发写入留下过的坏文件 → 截断回真实大小
      try {
        final raf = await f.open(mode: FileMode.append);
        await raf.truncate(total);
        await raf.close();
        cachedLen = total;
      } catch (_) {}
    }
    if (total != null && cachedLen >= total) {
      if (range == null) {
        final res = req.response;
        res.statusCode = 200;
        res.headers.contentType = ContentType('video', 'mp4');
        res.headers.set('accept-ranges', 'bytes');
        res.contentLength = cachedLen;
        await res.addStream(f.openRead());
        await res.close();
      } else {
        final start = range.start;
        final end = (range.end == null || range.end! >= cachedLen)
            ? cachedLen - 1
            : range.end!;
        await _serveFileSlice(req, f, (start: start, end: end));
      }
      return;
    }

    // ① 请求范围完全落在已缓存前缀里 → 直接读盘
    if (cachedLen > 0 && range != null && range.end != null && range.end! < cachedLen) {
      await _serveFileSlice(req, f, range);
      return;
    }
    // ② 从头（或整文件）请求 → 前缀读盘 + 上游续传，边下边写
    final startsAtZero =
        rangeHeader == null || (range != null && range.start == 0);
    if (startsAtZero) {
      await _streamFileWithCache(req, t, f, cachedLen, name);
      return;
    }
    // ③ 跳到前缀之外的 seek → 原样转发（不缓存，保证播放正确）
    await _forwardFileRange(req, t, range);
  }

  Future<void> _serveFileSlice(
      HttpRequest req, File f, ({int start, int? end}) r) async {
    final len = await f.length();
    final end = (r.end! >= len) ? len - 1 : r.end!;
    if (r.start >= len) {
      req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      req.response.headers.set('content-range', 'bytes */$len');
      await req.response.close();
      return;
    }
    final res = req.response;
    res.statusCode = HttpStatus.partialContent;
    res.headers.contentType = ContentType('video', 'mp4');
    res.headers.set('accept-ranges', 'bytes');
    res.headers.set('content-range', 'bytes ${r.start}-$end/$len');
    res.contentLength = end - r.start + 1;
    await res.addStream(f.openRead(r.start, end + 1));
    await res.close();
  }

  Future<void> _streamFileWithCache(HttpRequest req, _Target t, File f,
      int cachedLen, String name) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12)
      ..maxConnectionsPerHost = 4;
    IOSink? sink;
    try {
      // ① 先开上游，拿到**文件总大小**（mpv 需要 Content-Length 才认为可 seek）
      final ureq = await client.getUrl(Uri.parse(t.url));
      t.headers.forEach((k, v) {
        try {
          ureq.headers.set(k, v);
        } catch (_) {}
      });
      if (cachedLen > 0) {
        ureq.headers.set(HttpHeaders.rangeHeader, 'bytes=$cachedLen-');
      }
      final up = await ureq.close().timeout(const Duration(seconds: 25));
      if (up.statusCode != 200 && up.statusCode != 206) {
        kLog('[缓存] mp4 上游 HTTP ${up.statusCode}');
        await up.drain<void>().catchError((_) {});
        req.response.statusCode = HttpStatus.badGateway;
        await req.response.close();
        return;
      }

      // ② 解析总大小
      int? total;
      final cr = up.headers.value('content-range');
      if (cr != null) {
        final m = RegExp(r'/\s*(\d+)').firstMatch(cr);
        if (m != null) total = int.tryParse(m.group(1)!);
      } else if (up.contentLength > 0) {
        total = cachedLen + up.contentLength;
      }
      if (total != null && total > 0) {
        await _writeTotal(name, total);
        _fileTotals[name] = total;
      }

      // ③ 先把响应头写好（Content-Length 已知 → mpv 能 seek）
      final res = req.response;
      res.statusCode = 200;
      res.headers.contentType = ContentType('video', 'mp4');
      res.headers.set('accept-ranges', 'bytes');
      res.headers.set('Access-Control-Allow-Origin', '*');
      if (total != null && total > 0) res.contentLength = total;

      // ④ 输出已缓存前缀（磁盘读，快）
      if (cachedLen > 0) {
        await res.addStream(f.openRead(0, cachedLen));
      }

      // 客户端断开（用户拖进度条/退出）→ 立刻停止回源，别把整部片子拖下来
      var aborted = false;
      unawaited(res.done.then((_) {}, onError: (_) {
        aborted = true;
      }));

      // ⑤ 上游忽略 Range 时跳过已缓存段，避免重复
      var skip = (cachedLen > 0 && up.statusCode == 200) ? cachedLen : 0;
      // 同一文件若已有写入者在跑（自检 + 播放可能并发），本次只转发不落盘，
      // 否则两次 append 会互相覆盖、写出损坏的缓存文件。
      final canWrite = _fileWriting.add(name);
      if (canWrite) sink = f.openWrite(mode: FileMode.append);
      var written = 0;
      var skipLeft = skip;
      try {
        // 用 addStream + map 保留**背压**：客户端读多快，上游就拉多快。
        // 旧写法 `res.add()` 是把数据塞进内存队列，268MB 的片子会一路堆内存，
        // 既浪费内存、又会让播放器一会儿吃到一堆、一会儿又饿着（就是「卡」）。
        final out = up.map((chunk) {
          if (aborted) return const <int>[];
          var data = chunk;
          if (skipLeft > 0) {
            if (data.length <= skipLeft) {
              skipLeft -= data.length;
              return const <int>[];
            }
            data = data.sublist(skipLeft);
            skipLeft = 0;
          }
          sink?.add(data);
          written += data.length;
          return data;
        }).handleError((Object e) {
          kLog('[缓存] mp4 上游读取出错（忽略）: $e');
        });
        await res.addStream(out);
      } finally {
        if (canWrite) _fileWriting.remove(name);
      }
      await sink?.close();
      sink = null;
      await res.close();
      if (written > 0) {
        if (!_have.contains(name)) _have.add(name);
        _totalBytes += written;
        _fileSizes[name] = (_fileSizes[name] ?? 0) + written;
        if (total != null) _fileTotals[name] = total;
        unawaited(_evictIfNeeded());
      }
      kLog('[缓存] mp4 边下边存 +${(written / 1024).toStringAsFixed(0)}KB '
          '（总计 ${(_totalBytes / 1024 / 1024).toStringAsFixed(1)}MB）');
    } catch (e) {
      kLog('[缓存] mp4 代理失败（已发部分数据）: $e');
      try {
        await sink?.close();
      } catch (_) {}
      try {
        await req.response.close();
      } catch (_) {}
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _forwardFileRange(
      HttpRequest req, _Target t, ({int start, int? end})? r) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12);
    try {
      final ureq = await client.getUrl(Uri.parse(t.url));
      t.headers.forEach((k, v) {
        try {
          ureq.headers.set(k, v);
        } catch (_) {}
      });
      final raw = req.headers.value(HttpHeaders.rangeHeader);
      if (raw != null) ureq.headers.set(HttpHeaders.rangeHeader, raw);
      final up = await ureq.close().timeout(const Duration(seconds: 20));
      final res = req.response;
      res.statusCode = up.statusCode;
      final ct = up.headers.contentType;
      if (ct != null) res.headers.contentType = ct;
      final cr = up.headers.value('content-range');
      if (cr != null) res.headers.set('content-range', cr);
      res.headers.set('accept-ranges', 'bytes');
      if (up.contentLength >= 0) res.contentLength = up.contentLength;
      await res.addStream(up);
      await res.close();
    } catch (e) {
      kLog('[缓存] mp4 Range 转发失败: $e');
      try {
        req.response.statusCode = HttpStatus.badGateway;
        await req.response.close();
      } catch (_) {}
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _proxySegment(
      HttpRequest req, _Target t, File f,
      {required bool hasRange, String? range}) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 12);
    final name = _baseName(f.path);
    File? tmp;
    IOSink? sink;
    var wrote = 0;
    var ownsCacheWrite = false;

    // 【v2.2.0 · xigua 修复】xgct-video.bzcdn.net 有请求频率限制：
    // 12 路并发预取 + mpv 按需拉取同时打过去 → 一片一片地收 HTTP 429。
    // mpv 拿到的是 429 响应体（18 字节的错误文本），不是视频数据 → 画面出不来。
    // 修法：收到 429 等一下再试（CDN 的限流窗口通常 1~2 秒就重置）。
    try {
      final resp = await _fetchSegmentWith429Retry(client, t, range);
      if (PlaybackProbe.tracingAds && resp.redirects.isNotEmpty) {
        t.adTraceRedirect = PlaybackProbe.responseOrigin(t.url, resp);
      }
      final res = req.response;
      res.statusCode = resp.statusCode;
      final ct = resp.headers.contentType;
      if (ct != null) res.headers.contentType = ct;
      final cr = resp.headers.value('content-range');
      if (cr != null) res.headers.set('content-range', cr);
      final ar = resp.headers.value('accept-ranges');
      if (ar != null) res.headers.set('accept-ranges', ar);
      res.headers.set('Access-Control-Allow-Origin', '*');
      final cl = resp.contentLength;
      if (cl >= 0) res.contentLength = cl;

      // 只有「完整 200 响应」才写盘；Range 请求不缓存（避免存半截文件）
      ownsCacheWrite = resp.statusCode == 200 &&
          !hasRange && cl != 0 && !_have.contains(name) && _inflight.add(name);
      var cacheable = ownsCacheWrite;
      if (_segDiag < 5) {
        _segDiag++;
        kLog('[缓存] 分片决策 status=${resp.statusCode} cl=$cl '
            'hasRange=$hasRange cacheable=$cacheable');
      }
      if (cacheable) {
        tmp = File(
            '${_dir!.path}/tmp-${DateTime.now().microsecondsSinceEpoch}-$name');
        sink = tmp.openWrite();
      }
      var unflushed = 0;
      await res.addStream(resp.asyncMap((chunk) async {
        final writer = sink;
        if (writer != null) {
          try {
            wrote += chunk.length;
            if (wrote > 512 * 1024 * 1024) {
              throw const FileSystemException('Segment exceeds cache limit');
            }
            writer.add(chunk);
            unflushed += chunk.length;
            if (unflushed >= 256 * 1024) {
              await writer.flush();
              unflushed = 0;
            }
          } catch (_) {
            cacheable = false;
            sink = null;
            try { await writer.close(); } catch (_) {}
          }
        }
        return chunk;
      }));
      await res.close();
      final completedWriter = sink;
      if (cacheable && completedWriter != null && tmp != null) {
        await completedWriter.close();
        sink = null;
        if (await _commit(tmp, f)) tmp = null;
      }
    } catch (e) {
      kLog('[缓存] 分片代理失败 ${t.url}: $e');
      try {
        await sink?.close();
      } catch (_) {}
      try {
        req.response.statusCode = HttpStatus.badGateway;
        await req.response.close();
      } catch (_) {}
    } finally {
      if (ownsCacheWrite) _inflight.remove(name);
      try {
        if (tmp != null && await tmp.exists()) await tmp.delete();
      } catch (_) {}
      client.close(force: true);
    }
  }

  /// 临时文件落位 + 记录大小 + 触发淘汰
  Future<bool> _commit(File tmp, File dest) async {
    try {
      // Windows can lock an existing segment while another request is reading it.
      if (Platform.isWindows && await dest.exists()) return false;
      await tmp.rename(dest.path);
      final name = _baseName(dest.path);
      final len = await dest.length();
      if (!_have.contains(name)) {
        _have.add(name);
        _totalBytes += len;
      }
      unawaited(_evictIfNeeded());
      return true;
    } catch (e) {
      kLog('[缓存] 落盘失败: $e');
      return false;
    }
  }

  /// 取文件名（同时兼容 Windows 的 \\ 与 POSIX 的 /）
  static String _baseName(String p) => p.split(RegExp(r'[\\/]')).last;

  Future<int?> _readTotal(String name) async {
    try {
      final f = File('${_dir!.path}/$name.len');
      if (!await f.exists()) return null;
      final s = await f.readAsString();
      return int.tryParse(s.trim());
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeTotal(String name, int total) async {
    try {
      await File('${_dir!.path}/$name.len').writeAsString('$total');
    } catch (_) {}
  }

  static String _fileNameFor(String url) =>
      'seg-${sha1.convert(utf8.encode(url)).toString()}';

  static ContentType _contentTypeFor(String url) {
    final u = url.toLowerCase();
    if (u.contains('.m4s') || u.contains('.mp4')) {
      return ContentType('video', 'mp4');
    }
    if (u.contains('.aac') || u.contains('.m4a')) {
      return ContentType('audio', 'aac');
    }
    if (u.contains('.key')) return ContentType('application', 'octet-stream');
    return ContentType('video', 'mp2t');
  }

  /// LRU 淘汰：按文件最后修改时间（命中时会刷新）删到上限的 80%
  Future<void> _evictIfNeeded() async {
    if (_evicting || _totalBytes <= capBytes) return;
    _evicting = true;
    try {
      final d = _dir;
      if (d == null) return;
      final files = <({File f, int len, DateTime at})>[];
      await for (final ent in d.list(followLinks: false)) {
        if (ent is! File) continue;
        final name = _baseName(ent.path);
        if (!name.startsWith('seg-')) continue;
        try {
          files.add((f: ent, len: await ent.length(), at: await ent.lastModified()));
        } catch (_) {}
      }
      files.sort((a, b) => a.at.compareTo(b.at));
      final target = (capBytes * 0.8).round();
      for (final e in files) {
        if (_totalBytes <= target) break;
        try {
          await e.f.delete();
          _have.remove(_baseName(e.f.path));
          _totalBytes -= e.len;
        } catch (_) {}
      }
      kLog('[缓存] LRU 淘汰后 ${(_totalBytes / 1024 / 1024).toStringAsFixed(1)}MB');
    } catch (e) {
      kLog('[缓存] 淘汰失败: $e');
    } finally {
      _evicting = false;
    }
  }

  // ───────────────────────── 对外查询 ─────────────────────────

  /// 某个播放列表里**已经落盘**的分片区间（毫秒）。
  ///
  /// 进度条用它画「已缓存」这一层：比 mpv 的 `seekable-ranges` 更准，
  /// 因为它跨播放器实例、跨线路切换都还在。
  List<({int startMs, int endMs})> cachedRanges(String? playlistId) {
    if (playlistId == null) return const [];
    final segs = _segsOf(playlistId);
    if (segs == null || segs.isEmpty) return const [];
    final out = <({int startMs, int endMs})>[];
    int? runStart;
    var runEnd = 0;
    for (final s in segs) {
      final hit = _have.contains(s.fileName);
      if (hit) {
        if (runStart == null) {
          runStart = s.startMs;
        } else if (s.startMs > runEnd + 2000) {
          // 中间断了 2 秒以上 → 断开成两段
          out.add((startMs: runStart, endMs: runEnd));
          runStart = s.startMs;
        }
        runEnd = s.endMs;
      } else if (runStart != null) {
        out.add((startMs: runStart, endMs: runEnd));
        runStart = null;
      }
    }
    if (runStart != null) out.add((startMs: runStart, endMs: runEnd));
    return out;
  }

  /// 按播放器最近请求的分片排序，列出最可能使用的媒体列表。
  Iterable<String> adTraceAt(String playlistId, int positionMs) sync* {
    final pending = <String>[playlistId];
    final seen = <String>{};
    final media = <_Target>[];
    while (pending.isNotEmpty && seen.length < 32) {
      final id = pending.removeLast();
      if (!seen.add(id)) continue;
      final target = _targets[id];
      final trace = _adTracePlaylists[id]?.trace;
      if (target == null || trace == null) continue;
      if (trace.master) {
        pending.addAll(target.adTraceChildren ?? const {});
      } else {
        media.add(target);
      }
    }
    if (media.isEmpty) yield 'root=$playlistId mapping=noMediaPlaylist';
    media.sort((a, b) => b.adTraceLastRead.compareTo(a.adTraceLastRead));
    for (final target in media.take(3)) {
      final trace = _adTracePlaylists[target.id]!.trace;
      _Target? segment;
      if (trace.vod) {
        for (final s in _playlistSegs[target.id] ?? const <_Seg>[]) {
          if (positionMs >= s.startMs && positionMs < s.endMs) {
            segment = _targets[s.targetId];
            break;
          }
        }
      }
      yield 'root=$playlistId id=${target.id} variants=${media.length} '
          'manifest=${trace.manifest} ${trace.near(positionMs)} '
          'requested=${(segment?.adTraceLastRead ?? 0) > 0} '
          'redirect=${segment?.adTraceRedirect ?? '-'}';
    }
  }

  /// 取某个播放列表的分片表：主列表没有分片时跟随它选中的子列表。
  /// 该播放列表（含主列表→子列表）实际剔除的广告秒数
  int adStrippedSec(String? playlistId) {
    if (playlistId == null) return 0;
    var cur = playlistId;
    for (var i = 0; i < 3; i++) {
      final v = _adStrippedSec[cur];
      if (v != null) return v;
      final child = _childOf[cur];
      if (child == null) return 0;
      cur = child;
    }
    return 0;
  }

  List<_Seg>? _segsOf(String id) {
    var cur = id;
    for (var i = 0; i < 3; i++) {
      final segs = _playlistSegs[cur];
      if (segs != null && segs.isNotEmpty) return segs;
      final child = _childOf[cur];
      if (child == null) return segs;
      cur = child;
    }
    return _playlistSegs[cur];
  }

  /// 与播放器共用过滤后的首片。主列表只有一个变体时，提前加载同一份子列表。
  Future<String?> firstVideoSegmentUrl(String playlistId) async {
    var id = playlistId;
    for (var depth = 0; depth < 3; depth++) {
      final text = _playlistMemo[id]?.text;
      if (text == null) return null;
      final variants = '#EXT-X-STREAM-INF:'.allMatches(text).length;
      if (variants == 0) {
        if (!text.contains('#EXT-X-ENDLIST')) return null;
        final segments = _playlistSegs[id];
        if (segments == null || segments.isEmpty) return null;
        final first = _targets[segments.first.targetId];
        if (first == null ||
            !(Uri.tryParse(first.url)?.path.toLowerCase().endsWith('.ts') ??
                false)) {
          return null;
        }
        return '$baseLocalUrl/s/${first.id}';
      }
      if (variants != 1 || text.contains('#EXT-X-MEDIA:')) return null;
      final child = _childOf[id];
      if (child == null) return null;
      if (!_playlistSegs.containsKey(child) &&
          !await _selfCheck('$baseLocalUrl/p/$child')) {
        return null;
      }
      id = child;
    }
    return null;
  }

  /// 该播放列表总分片数 / 已缓存分片数（日志与调试用）
  ({int total, int cached}) segmentStats(String? playlistId) {
    if (playlistId == null) return (total: 0, cached: 0);
    final segs = _segsOf(playlistId);
    if (segs == null) return (total: 0, cached: 0);
    var c = 0;
    for (final s in segs) {
      if (_have.contains(s.fileName)) c++;
    }
    return (total: segs.length, cached: c);
  }

  /// 完整缓存的文件（大小与记录的 total 一致才算完整）
  File? _completeFileOf(String key) {
    final d = _dir;
    if (d == null) return null;
    final f = File('${d.path}/$key');
    if (!f.existsSync()) return null;
    final total = _fileTotals[key];
    if (total == null) return null;
    final len = f.lengthSync();
    if (len < total) {
      // 之前写到一半（例如用户退出）→ 当作前缀，继续用；这里不算完整
      _fileSizes[key] = len;
      return null;
    }
    _fileSizes[key] = len;
    return f;
  }

  /// 后台把整个 mp4 缓存下来（限速 + 上限），失败静默。
  ///
  /// 只在“第一次播放”时跑，占用的是空闲带宽；下次播放直接命中本地文件。
  Future<void> prewarmFile(
    String url,
    Map<String, String> headers, {
    int maxBytes = 400 * 1024 * 1024,
    int maxSpeed = 2 * 1024 * 1024, // 2MB/s，别把正在播的视频挤干
  }) async {
    if (!enabled) return;
    if (!_looksMp4(url)) return;
    if (!await ensureStarted()) return;
    final key = _fileNameFor(url);
    if (_completeFileOf(key) != null) return;
    if (_prewarming.contains(key)) return;
    _prewarming.add(key);

    final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    IOSink? sink;
    File? part;
    try {
      // 已下载的前缀继续续传
      final base = _fileSizes[key] ?? 0;
      final req = await client.getUrl(Uri.parse(url));
      headers.forEach((k, v) {
        try {
          req.headers.set(k, v);
        } catch (_) {}
      });
      if (base > 0) req.headers.set(HttpHeaders.rangeHeader, 'bytes=$base-');
      final resp = await req.close().timeout(const Duration(seconds: 25));
      if (resp.statusCode != 200 && resp.statusCode != 206) {
        kLog('[缓存] mp4 预取 HTTP ${resp.statusCode}（放弃）');
        return;
      }
      int? total;
      final cr = resp.headers.value('content-range');
      if (cr != null) {
        final m = RegExp(r'/\s*(\d+)').firstMatch(cr);
        if (m != null) total = int.tryParse(m.group(1)!);
      } else if (resp.contentLength > 0) {
        total = base + resp.contentLength;
      }
      if (total != null) {
        _fileTotals[key] = total;
        await _writeTotal(key, total);
        if (total > maxBytes) {
          kLog('[缓存] mp4 太大（${(total / 1024 / 1024).toStringAsFixed(0)}MB），不预取');
          await resp.drain<void>().catchError((_) {});
          return;
        }
      }
      final target = File('${_dir!.path}/$key');
      if (base == 0) {
        part = File('${_dir!.path}/$key.part');
        sink = part.openWrite();
      } else {
        sink = target.openWrite(mode: FileMode.append);
      }
      var got = base;
      final sw = Stopwatch()..start();
      var skip = (base > 0 && resp.statusCode == 200) ? base : 0;
      await for (final chunk in resp) {
        var data = chunk;
        if (skip > 0) {
          if (data.length <= skip) {
            skip -= data.length;
            continue;
          }
          data = data.sublist(skip);
          skip = 0;
        }
        sink.add(data);
        got += data.length;
        _fileSizes[key] = got;
        // 限速：按已用时间补足睡眠
        final wantMs = got * 1000 ~/ maxSpeed;
        final elapsed = sw.elapsedMilliseconds;
        if (wantMs > elapsed) {
          await Future<void>.delayed(Duration(milliseconds: wantMs - elapsed));
        }
        if (got >= maxBytes) break;
      }
      await sink.close();
      sink = null;
      if (part != null) {
        await part.rename(target.path);
        part = null;
      }
      _have.add(key);
      kLog('[缓存] mp4 预取完成 ${(got / 1024 / 1024).toStringAsFixed(1)}MB '
          '→ ${_baseName(target.path)}');
    } catch (e) {
      kLog('[缓存] mp4 预取中断（已保留前缀）: $e');
    } finally {
      try {
        await sink?.close();
      } catch (_) {}
      client.close(force: true);
      _prewarming.remove(key);
    }
  }

  /// mp4 缓存进度：已缓存前缀字节数 / 文件总字节数。
  ///
  /// 进度条的「已缓存」层用它换算成时间轴上的浅色区间 ——
  /// mp4 没有 m3u8 那种分片表，但「从头顺序缓存」的前缀比例足够直观。
  ({int cached, int? total}) fileProgress(String? key) {
    if (key == null) return (cached: 0, total: null);
    return (cached: _fileSizes[key] ?? 0, total: _fileTotals[key]);
  }

  // ───────────────────────── 预取（下一集预热）─────────────────────────

  /// 预取一集的前 [budgetBytes] 字节（按分片顺序下，不抢当前播放的带宽）。
  ///
  /// 只对 HLS 生效；单分片下载失败即停止，不做重试（后台任务，失败无感）。
  Future<int> prefetch(
    String url,
    Map<String, String> headers, {
    int budgetBytes = 80 * 1024 * 1024,
    int maxSegments = 160,
  }) async {
    if (!enabled || _prefetching) return 0;
    if (!_looksPlaylist(url)) return 0;
    if (!await ensureStarted()) return 0;
    _prefetching = true;
    var got = 0;
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      // ① 取播放列表（多码率则取第一个子列表）
      var playlist = await _fetchPrefetchPlaylist(client, Uri.parse(url), headers);
      if (playlist == null) return 0;
      if (!playlist.text.contains('#EXTINF') &&
          playlist.text.contains('#EXT-X-STREAM-INF')) {
        final m = RegExp(r'^\s*([^\s#][^\s]*\.m3u8[^\s]*)',
                caseSensitive: false, multiLine: true)
            .firstMatch(playlist.text);
        if (m == null) return 0;
        final sub = playlist.base.resolve(m.group(1)!);
        playlist = await _fetchPrefetchPlaylist(client, sub, headers);
        if (playlist == null) return 0;
      }
      // ② 预取也遵循播放设置，开启过滤时跳过已识别的广告分片。
      final text = playlist.text;
      final lines = playlist.lines;
      final filterEnabled = Store.settings.adFilterEnabled;
      final adRanges = filterEnabled ? detectAdRanges(text) : const <AdRange>[];
      final base = playlist.base;
      final verified = filterEnabled
          ? (await AdProbe.verifiedLines(lines, base, headers)).removed
          : const <int>{};
      if (filterEnabled) {
        try {
          adRanges.addAll(await AdProbe.ranges(
            text: text,
            base: base,
            headers: headers,
          ));
        } catch (_) {}
      }
      final urls = <String>[];
      var accMs = 0.0;
      var pendingMs = 0.0;
      for (var i = 0; i < lines.length; i++) {
        final l = lines[i].trim();
        if (l.startsWith('#EXTINF')) {
          pendingMs =
              (double.tryParse(l.substring(8).split(',').first.trim()) ?? 0) *
                  1000;
          continue;
        }
        if (l.isEmpty || l.startsWith('#')) continue;
        final abs = _resolve(base.toString(), l);
        if (abs == null || _looksPlaylist(abs)) continue;
        final segStart = accMs;
        final segEnd = accMs + pendingMs;
        accMs = segEnd;
        pendingMs = 0;
        final isAd = verified.contains(i) ||
            adRanges.any((r) => segEnd > r.startMs && segStart < r.endMs);
        if (isAd) continue;
        urls.add(abs);
        if (urls.length >= maxSegments) break;
      }
      // ③ 顺序下载（并发 2，尽量不占满链路）
      final queue = List<String>.of(urls);
      Future<void> worker() async {
        while (queue.isNotEmpty && got < budgetBytes) {
          final u = queue.removeAt(0);
          final name = _fileNameFor(u);
          if (_have.contains(name)) continue;
          got += await _downloadOne(client, u, headers, name);
        }
      }

      await Future.wait([worker(), worker()]);
      kLog('[缓存] 预取完成 ${(got / 1024 / 1024).toStringAsFixed(1)}MB '
          '/ ${urls.length} 个分片');
      return got;
    } catch (e) {
      kLog('[缓存] 预取中断（不影响播放）: $e');
      return got;
    } finally {
      client.close(force: true);
      _prefetching = false;
    }
  }

  Future<_Playlist?> _fetchPrefetchPlaylist(
      HttpClient client, Uri url, Map<String, String> headers) async {
    try {
      final req = await client.getUrl(url);
      headers.forEach((k, v) => req.headers.set(k, v));
      final resp = await req.close().timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) return null;
      final bytes = await resp.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
      return _Playlist(
          utf8.decode(bytes, allowMalformed: true), _responseUrl(url, resp));
    } catch (_) {
      return null;
    }
  }

  Future<int> _downloadOne(HttpClient client, String url,
      Map<String, String> headers, String name) async {
    if (_have.contains(name) || !_inflight.add(name)) return 0;
    File? tmp;
    IOSink? sink;
    var wrote = 0;
    try {
      final req = await client.getUrl(Uri.parse(url));
      headers.forEach((k, v) => req.headers.set(k, v));
      final resp = await req.close().timeout(const Duration(seconds: 20));
      if (resp.statusCode != 200) return 0;
      final d = _dir;
      if (d == null) return 0;
      tmp = File('${d.path}/tmp-$name-${DateTime.now().microsecondsSinceEpoch}');
      sink = tmp.openWrite();
      await sink.addStream(resp.map((chunk) {
        wrote += chunk.length;
        return chunk;
      }));
      await sink.close();
      sink = null;
      if (!await _commit(tmp, File('${d.path}/$name'))) return 0;
      tmp = null;
      return wrote;
    } catch (_) {
      try {
        await sink?.close();
      } catch (_) {}
      return 0;
    } finally {
      _inflight.remove(name);
      try {
        if (tmp != null && await tmp.exists()) await tmp.delete();
      } catch (_) {}
    }
  }

  /// 清空缓存（设置页「清除媒体缓存」）
  Future<void> clear() async {
    final d = _dir ?? await _ensureDir();
    if (d == null) return;
    try {
      await for (final ent in d.list(followLinks: false)) {
        if (ent is File) {
          try {
            await ent.delete();
          } catch (_) {}
        }
      }
      _have.clear();
      _totalBytes = 0;
      _playlistSegs.clear();
    _adStrippedSec.clear();
      _targets.clear();
      _adTracePlaylists.clear();
      _targetByKey.clear();
      _playlistMemo.clear();
      kLog('[缓存] 已清空');
    } catch (e) {
      kLog('[缓存] 清空失败: $e');
    }
  }

  /// 让 URL 变成「同一个 key」：测试与日志用
  static String cacheKeyOf(String url) => _fileNameFor(url);

  /// 设备上缓存目录路径（日志用）
  String? get dirPath => _dir?.path;

  /// 避免 Dart 分析器报「未使用的字段」
  int get debugNextId => _nextId;
  int get debugTargetCount => _targets.length;
  int get debugPort => max(_port, 0);
}
