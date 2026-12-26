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
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:path_provider/path_provider.dart';

import 'ad_detect.dart';
import 'giri_range_cache.dart';
import 'hls_ad_signals.dart';
import 'hls_transport_ads.dart';
import 'ad_probe.dart';
import 'ad_trace_playlist.dart';
import 'offline_media.dart' show OfflineMedia, OfflineMediaException;
import 'diag_log.dart' show kLog;
import 'play_resolver.dart' show hlsMediaType, mediaTypeForUrl;
import '../store/local_store.dart';
import 'ad_removal.dart';
import 'playback_probe.dart';

/// 一个待代理的地址（播放列表 / 分片 / 密钥都算）
class _Target {
  _Target(this.id, this.url, this.headers, {required this.playlist, this.allowMediaCuts = true});
  final String id;
  final String url;
  final Map<String, String> headers;
  final bool playlist;
  Future<_Playlist?>? loading;
  Set<String>? childPlaylists;
  final bool allowMediaCuts;
  String? adLabel;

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
  Future<Set<int>>? transportAds;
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

  final _progressive = <String, GiriRangeCache>{};
  final _followRoots = <String>{};
  final _followChildren = <String, String>{};
  final _followVod = <String>{};
  HttpClient? _segmentClient;
  HttpClient? _warmClient;
  String? _warmOwner;
  int _anchor = -1;
  int _nextWarm = 0;
  int _activeWarm = 0;
  int _windowBytes = 0;

  void releasePlayback(MediaCacheHandle? handle) {
    if (handle == null) return;
    _progressive.remove(handle.playUrl)?.close();
    final root = handle.playlistId;
    if (root == null || !_followRoots.remove(root)) return;
    if (_warmOwner == root || _followChildren[_warmOwner] == root) _stopWindow();
    _followVod.removeWhere((id) => id == root || _followChildren[id] == root);
    _followChildren.removeWhere((_, v) => v == root);
    if (_followRoots.isEmpty) {
      _segmentClient?.close();
      _segmentClient = null;
    }
  }

  void cancelReadAhead(String? root) {
    if (root != null && (_warmOwner == root || _followChildren[_warmOwner] == root)) {
      _stopWindow();
    }
  }

  void _stopWindow() {
    _warmClient?.close(force: true);
    _warmClient = null;
    _warmOwner = null;
    _nextWarm = _activeWarm = _windowBytes = 0;
    _anchor = -1;
  }

  // Advance on player requests, never on a timer or UI percentage. Only
  // post-filter VOD segments participate, including a resolved master variant.
  void _followDemand(_Target target) {
    if (!autoPrefetch || !enabled || _clearing != null) return;
    for (final owner in target.owners) {
      if (!_followVod.contains(owner)) continue;
      final segments = _playlistSegs[owner];
      if (segments == null) continue;
      final at = segments.indexWhere((s) => s.targetId == target.id);
      if (at < 0) continue;
      if (_warmOwner != owner || at < _anchor - 1 || at > _anchor + 5) {
        _stopWindow();
        _warmClient = HttpClient()
          ..maxConnectionsPerHost = 2
          ..connectionTimeout = const Duration(seconds: 7);
        _warmOwner = owner;
      }
      if (at <= _anchor) return;
      _anchor = at;
      _nextWarm = max(at + 1, _nextWarm);
      _windowBytes = 0;
      _fillWindow(_warmClient!, segments);
      return;
    }
  }

  void _fillWindow(HttpClient client, List<_Seg> segments) {
    if (!identical(client, _warmClient) || _clearing != null || !enabled || !autoPrefetch) return;
    while (_activeWarm < 2 && _nextWarm < segments.length &&
        _nextWarm <= _anchor + 4 && _windowBytes < 16 * 1024 * 1024 &&
        segments[_nextWarm].startMs - segments[_anchor].endMs < 20000) {
      final seg = segments[_nextWarm++];
      final next = _targets[seg.targetId];
      if (next == null || _have.contains(seg.fileName) || _inflight.contains(seg.fileName)) continue;
      _activeWarm++;
      unawaited(_downloadOne(client, next.url, next.headers, seg.fileName,
          byteLimit: 8 * 1024 * 1024).then((n) {
        if (!identical(client, _warmClient)) return;
        _activeWarm--;
        _windowBytes += n;
        if (identical(segments, _playlistSegs[_warmOwner])) _fillWindow(client, segments);
      }));
    }
  }

  /// 自动播放缓存超出上限时按最久未使用淘汰。
  static const int capBytes = 512 * 1024 * 1024;

  HttpServer? _srv;
  Future<bool>? _starting;
  int _port = 0;
  Directory? _dir;
  Future<Directory?>? _openingDirectory;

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
  int _segmentEpoch = 0;
  Future<void>? _clearing;
  Completer<void>? _writesDrained;

  void _endSegmentWrite(String name) {
    _inflight.remove(name);
    final drained = _writesDrained;
    if (_inflight.isEmpty && drained != null && !drained.isCompleted) {
      drained.complete();
    }
  }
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
    return _openingDirectory ??= _openCacheDirectory().whenComplete(() {
      _openingDirectory = null;
    });
  }

  Future<Directory?> _openCacheDirectory() async {
    try {
      final override = overrideDir;
      final base = override ?? await getApplicationCacheDirectory();
      final dir = override ?? Directory('${base.path}/media_cache');
      if (!await dir.exists()) await dir.create(recursive: true);
      await _loadExisting(dir);
      _dir = dir;
      return dir;
    } catch (e) {
      kLog('[缓存] 目录不可用（回退直连）: $e');
      return null;
    }
  }

  static final _mediaCacheName = RegExp(
    r'^(?:seg-[0-9a-f]{40}(?:\.len|\.part)?|tmp-\d+-seg-[0-9a-f]{40})$',
  );

  /// 回收旧版写入应用数据区的自动播放缓存。
  Future<void> maintainDiskStorage() async {
    try {
      final dir = await _ensureDir();
      if (dir == null) return;
      await _evictIfNeeded();
      if (overrideDir != null) return;

      final support = await getApplicationSupportDirectory();
      final legacy = Directory('${support.path}/media_cache');
      if (legacy.absolute.path == dir.absolute.path ||
          await FileSystemEntity.type(legacy.path, followLinks: false) !=
              FileSystemEntityType.directory) {
        return;
      }
      await for (final entry in legacy.list(followLinks: false)) {
        if (entry is! File || !_mediaCacheName.hasMatch(_baseName(entry.path))) continue;
        try {
          await entry.delete();
        } on FileSystemException {
          // The next launch can retry a file still held open by the OS.
        }
      }
      try {
        await legacy.delete();
      } on FileSystemException {
        // Leave anything outside the managed filename set in place.
      }
    } catch (e) {
      kLog('[缓存] 存储整理失败: $e');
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
        if (!_mediaCacheName.hasMatch(name)) continue;
        try {
          if (name.startsWith('tmp-') || name.endsWith('.part')) {
            await ent.delete();
            continue;
          }
          if (name.endsWith('.len')) {
            final key = name.substring(0, name.length - 4);
            if (!await File('${d.path}/$key').exists()) {
              await ent.delete();
              _fileTotals.remove(key);
            }
            continue;
          }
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
  /// Only retry before exposing a response to the decoder.
  Future<HttpClientResponse> _fetchSegmentWith429Retry(
      HttpClient client, _Target t, String? range) async {
    for (var attempt = 0; ; attempt++) {
      try {
        final ureq = await client.getUrl(Uri.parse(t.url));
        t.headers.forEach((k, v) => ureq.headers.set(k, v));
        if (range != null) ureq.headers.set(HttpHeaders.rangeHeader, range);
        final resp = await ureq.close().timeout(
          const Duration(seconds: 20),
          onTimeout: () {
            ureq.abort();
            throw const HttpException('Segment response timeout');
          },
        );
        final status = resp.statusCode;
        if (attempt >= 2 || !const {429, 502, 503, 504}.contains(status)) {
          return resp;
        }
        // A stalled error body must not prevent the next request.
        await resp.listen((_) {}).cancel();
        await Future<void>.delayed(
          Duration(milliseconds: status == 429 ? 1500 : 500),
        );
      } on IOException {
        if (attempt >= 2) rethrow;
        await Future<void>.delayed(Duration(milliseconds: 400 * (attempt + 1)));
      }
    }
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
        // ① 代理改写过的子列表
        final sub =
            RegExp(r'^/p/\d+/index\.m3u8$', multiLine: true).firstMatch(body);
        if (sub != null) {
          url = Uri.parse(url).resolve(sub.group(0)!).toString();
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
            final path = Uri.parse(url).pathSegments;
            final target = path.length >= 2 ? _targets[path[1]] : null;
            final baseRaw = target?.url;
            if (baseRaw != null) {
              final abs = Uri.parse(baseRaw).resolve(subUri).toString();
              // 注册子列表并走代理
              final pid = _register(abs, target?.headers ?? const {},
                  playlist: true);
              url = '$baseLocalUrl${_playlistPath(pid)}';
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

  /// 预取开头少量分片，给播放器的按需请求留出带宽。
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
      ..maxConnectionsPerHost = 2;
    const maxSegments = 12;
    const maxBytes = 32 * 1024 * 1024;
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
      await Future.wait(List.generate(2, (_) => worker()));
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
    bool isMp4 = false,
    bool followPlayback = false,
    String? adLabel,
  }) async {
    if (!enabled) {
      return MediaCacheHandle(playUrl: url, directUrl: url);
    }
    // 【v2.2.0 · 去广告硬保证之一】HLS 判定不能只看 `.m3u8` 后缀：
    // 实测有源的播放列表地址完全不带后缀（`.../index?sign=...`），
    // 旧逻辑会直接跳过代理 → 广告整段照播。
    // 现在由调用方把「解析结果类型是 HLS」告诉我们，一起作为判据。
    final playlistish = isHls || (!isMp4 && _looksPlaylist(url));
    // 【v2.1.16】mp4 直链也接管：这类源（7sefun / DM84 等）换线路、
    // 重新进入都要从头下载，是「很卡、没缓存」的主要来源。
    if (!playlistish && !isMp4 && !_looksMp4(url)) {
      return MediaCacheHandle(playUrl: url, directUrl: url);
    }
    if (!await ensureStarted()) {
      return MediaCacheHandle(playUrl: url, directUrl: url);
    }
    try {
      // ═══════════════════════════════════════════════════════════════
      // MP4 优先复用完整文件。仅 Giri 的专用 CDN 开启按需分块，其余保持直连。
      //
      // 实测（7sefun）：mp4 的 moov 在文件末尾，播放器要发 3~4 个 Range
      // 请求（读头→跳尾读 moov→跳回首帧）。把这条路也套一层本地代理，
      // 每个请求都要重新跟一次 302，反而把首帧从 3.7s 拖到 14s。
      //
      // Giri 的分块客户端复用连接，发现重定向或不支持范围请求就退回直连。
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
        if (followPlayback && isMp4 && GiriRangeCache.supports(url)) {
          final random = Random.secure();
          final token = base64Url.encode(List.generate(18, (_) => random.nextInt(256)));
          final local = 'http://127.0.0.1:$_port/giri/$token.mp4';
          _progressive[local] = GiriRangeCache(Uri.parse(url), headers);
          return MediaCacheHandle(playUrl: local, directUrl: url, proxied: true);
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
        final pid = _register(url, Map.unmodifiable(headers),
            playlist: true, adLabel: adLabel);
        if (followPlayback) _followRoots.add(pid);
        final proxied = '$baseLocalUrl${_playlistPath(pid)}';
        var ok = false;
        try {
          ok = await _selfCheck(proxied);
        } finally {
          if (!ok && followPlayback) {
            releasePlayback(MediaCacheHandle(
                playUrl: proxied, directUrl: url, playlistId: pid));
          }
        }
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
    } on HlsAdFilterException {
      rethrow;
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
    String? adLabel,
  }) async {
    try {
      final _Playlist? playlist;
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 10);
      try {
        playlist = await _fetchPrefetchPlaylist(client, Uri.parse(url), headers);
      } finally {
        client.close(force: true);
      }
      if (playlist == null || !_isSingleVod(playlist)) return null;
      final stripped = await _filterPlaylist(
        playlist,
        _Target('local', url, headers, playlist: true)..adLabel = adLabel,
        absoluteUris: true,
        onAdTrace: onAdTrace,
      );
      if (stripped == null) return null;
      final dir = Directory.systemTemp;
      final f = File(
          '${dir.path}${Platform.pathSeparator}kchan_adfree_${DateTime.now().microsecondsSinceEpoch}.m3u8');
      await f.writeAsString(stripped.body, flush: true);
      Store.adRemovals.record(adLabel, stripped.removal);
      kLog('[去广告] 已生成本地去广告播放列表: ${f.path}');
      return f.path;
    } on HlsAdFilterException {
      rethrow;
    } catch (e) {
      kLog('[去广告] 本地清单生成失败: $e');
      return null;
    }
  }

  static bool _isSingleVod(_Playlist playlist) {
    final text = playlist.text;
    return text.contains('#EXTM3U') &&
        text.contains('#EXT-X-ENDLIST') &&
        text.contains('#EXTINF:') &&
        !text.contains('#EXT-X-STREAM-INF:');
  }

  /// Reuse the manifest from the failed attempt but let the player request
  /// segments from the origin. Keep the manifest on HTTP for HLS demuxers.
  Future<String?> filteredFallbackUrl(String playlistId) async {
    final playlist = _playlistMemo[playlistId];
    if (playlist == null || !_isSingleVod(playlist)) return null;
    final url = '$baseLocalUrl${_playlistPath(playlistId)}?originSegments=1';
    return await _selfCheck(url) ? url : null;
  }

  /// 拉一次本地代理，确认真能解出 m3u8
  Future<bool> _selfCheck(String proxiedUrl) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final req = await client.getUrl(Uri.parse(proxiedUrl));
      final resp = await req.close().timeout(const Duration(seconds: 8));
      if (resp.statusCode == HttpStatus.unprocessableEntity) {
        final reason = await utf8.decoder.bind(resp).join();
        throw HlsAdFilterException(reason);
      }
      if (resp.statusCode != 200) {
        kLog('[缓存] 自检 HTTP ${resp.statusCode}');
        return false;
      }
      final body = await utf8.decoder.bind(resp).join();
      return body.contains('#EXTM3U');
    } on HlsAdFilterException {
      rethrow;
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

  static bool _looksPlaylist(String url) =>
      mediaTypeForUrl(url) == hlsMediaType;

  static String _playlistPath(String id) => '/p/$id/index.m3u8';

  static final _hlsMediaExtension = RegExp(
      r'\.(ts|m4s|mp4|m4a|aac|ac3|ec3|eac3|mp3|vtt|webvtt|cmfa|cmfv|m4v|mov)$');

  static String _segmentPath(String id, String url, {String? defaultExtension}) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    final extension = _hlsMediaExtension.firstMatch(path)?.group(1) ??
        defaultExtension;
    return extension == null ? '/s/$id' : '/s/$id/media.$extension';
  }

  String _register(String url, Map<String, String> headers,
      {required bool playlist, String? adLabel, bool allowMediaCuts = true}) {
    final key = '$playlist|$allowMediaCuts|$url|${headers['Referer'] ?? ''}';
    final exist = _targetByKey[key];
    // The same URL can require fresh request headers after a re-resolve.
    if (exist != null && mapEquals(_targets[exist]?.headers, headers)) {
      if (adLabel != null) _targets[exist]?.adLabel = adLabel;
      return exist;
    }
    final id = (_nextId++).toString();
    final t = _Target(id, url, headers, playlist: playlist, allowMediaCuts: allowMediaCuts);
    t.adLabel = adLabel;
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
      if (kind == 'giri') {
        final session = _progressive['http://127.0.0.1:$_port${req.uri.path}'];
        if (session == null || !const {'GET','HEAD'}.contains(req.method)) {
          res.statusCode = HttpStatus.gone;
          await res.close();
        } else {
          await session.serve(req);
        }
        return;
      }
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
    } on HlsAdFilterException catch (e) {
      res.statusCode = HttpStatus.unprocessableEntity;
      res.add(utf8.encode(e.message));
      await res.close();
    } catch (e) {
      kLog('[缓存] 请求处理失败 ${req.uri}: $e');
      try {
        res.statusCode = HttpStatus.badGateway;
        await res.close();
      } catch (_) {}
    }
  }

  Future<void> _servePlaylist(HttpRequest req, _Target t) async {
    final originSegments = req.uri.queryParameters['originSegments'] == '1';
    final playlist =
        originSegments ? _playlistMemo[t.id] : await _fetchPlaylist(t);
    if (playlist == null) {
      req.response.statusCode = HttpStatus.badGateway;
      await req.response.close();
      return;
    }
    final filtered = await _filterPlaylist(playlist, t, absoluteUris: originSegments);
    final res = req.response;
    if (filtered == null) {
      res.statusCode = HttpStatus.notFound;
      await res.close();
      return;
    }
    res.headers.contentType =
        ContentType('application', 'vnd.apple.mpegurl', charset: 'utf-8');
    res.headers.set('Access-Control-Allow-Origin', '*');
    res.headers.set('Cache-Control', 'no-cache');
    final bytes = utf8.encode(filtered.body);
    res.contentLength = bytes.length;
    res.add(bytes);
    await res.close();
    Store.adRemovals.record(t.adLabel, filtered.removal);
  }

  Future<({String body, AdRemoval? removal})?> _filterPlaylist(
    _Playlist playlist,
    _Target t, {
    bool absoluteUris = false,
    void Function(AdTracePlaylist)? onAdTrace,
  }) async {
    final rawLines = playlist.lines;
    // Removing a segment can change implicit byte offsets or encryption IVs.
    final canStripSegments = t.allowMediaCuts &&
        playlist.text.contains('#EXT-X-ENDLIST') &&
        !rawLines.any((raw) {
          final line = raw.trim();
          return line.startsWith('#EXT-X-BYTERANGE:') ||
              line == '#EXT-X-GAP' ||
              line.startsWith('#EXT-X-PART:') ||
              line.startsWith('#EXT-X-SKIP:') ||
              line.startsWith('#EXT-X-DISCONTINUITY-SEQUENCE:') ||
              (line.startsWith('#EXT-X-KEY:') &&
                  line != '#EXT-X-KEY:METHOD=NONE');
        });
    final filterEnabled = Store.settings.adFilterEnabled;
    final verification = filterEnabled
        ? (playlist.verified ??= verifiedAdLines(rawLines, playlist.base))
        : null;
    final transport = filterEnabled
        ? (playlist.transportAds ??= findHlsTransportAds(rawLines, playlist.base, t.headers))
        : null;
    Set<int> probeAdSegs = const {};
    try {
      if (filterEnabled && canStripSegments) {
        probeAdSegs = await _probeAdSegs(t, playlist);
      }
    } catch (e) {
      kLog('[去广告] 码率探针失败（本次不删）: $e');
    }
    return _rewritePlaylist(
      playlist,
      t,
      rawLines,
      probeAdSegs: probeAdSegs,
      transportLines: await transport ?? const {},
      verification: await verification ?? emptyAdVerification,
      canStripSegments: canStripSegments,
      absoluteUris: absoluteUris,
      onAdTrace: onAdTrace,
    );
  }

  /// 拉播放列表（10 秒内同 URL 复用，避免 mpv 频繁刷新打爆源站）
  Future<_Playlist?> _fetchPlaylist(_Target t) async {
    final cached = _playlistFetchedAt[t.id];
    if (cached != null &&
        DateTime.now().difference(cached) < const Duration(seconds: 10)) {
      final memo = _playlistMemo[t.id];
      if (memo != null) return memo;
    }
    final pending = t.loading;
    if (pending != null) return pending;

    // A retry can invalidate this request before its response arrives.
    // Only the current request may populate the memo or clear its slot.
    late final Future<_Playlist?> load;
    load = _readPlaylist(t).then((playlist) {
      if (!identical(t.loading, load) || !identical(_targets[t.id], t)) {
        return null;
      }
      if (playlist != null) {
        _playlistMemo[t.id] = playlist;
        _playlistFetchedAt[t.id] = DateTime.now();
      }
      return playlist;
    }).whenComplete(() {
      if (identical(t.loading, load)) t.loading = null;
    });
    t.loading = load;
    return load;
  }

  Future<_Playlist?> _readPlaylist(_Target t) async {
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
      final bytes = await resp.fold<List<int>>(<int>[], (a, b) => a..addAll(b))
          .timeout(const Duration(seconds: 7));
      var text = utf8.decode(bytes, allowMalformed: true);
      if (!text.trimLeft().startsWith('#EXTM3U')) return null;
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
              final b2 = await res2.fold<List<int>>(<int>[], (a, b) => a..addAll(b))
                  .timeout(const Duration(seconds: 7));
              final t2 = utf8.decode(b2, allowMalformed: true);
              if (!t2.trimLeft().startsWith('#EXTM3U')) continue;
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
      return _Playlist(text, base);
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

  void invalidatePlaylist(String? playlistId) {
    if (playlistId == null) return;
    // _childOf records only one variant for progress reporting. The
    // decoder can select any rendition, including a separate audio track.
    final pending = [playlistId];
    final visited = <String>{};
    while (pending.isNotEmpty) {
      final id = pending.removeLast();
      if (!visited.add(id)) continue;
      final target = _targets[id];
      target?.loading = null;
      _playlistMemo.remove(id);
      _playlistFetchedAt.remove(id);
      final children = target?.childPlaylists;
      if (children != null) pending.addAll(children);
    }
  }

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

  ({String body, AdRemoval? removal})? _rewritePlaylist(
    _Playlist playlist,
    _Target owner,
    List<String> rawLines, {
    Set<int>? probeAdSegs,
    required Set<int> transportLines,
    required AdVerification verification,
    required bool canStripSegments,
    required bool absoluteUris,
    void Function(AdTracePlaylist)? onAdTrace,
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

    final filterEnabled = Store.settings.adFilterEnabled;
    final verified = filterEnabled ? verification.removed : const <int>{};
    final suspect = <int>{
      ...verification.candidates,
      for (final index in probeAdSegs ?? const <int>{})
        if (index >= 0 && index < segs.length) segs[index].uriIdx,
    };
    final signals = filterEnabled
        ? inspectHlsAdSignals(
            rawLines,
            base,
            knownLines: verified,
            suspectedLines: suspect,
            transportLines: transportLines,
          )
        : const HlsAdSignals({}, {}, 0);
    if (signals.unmappedAdBreak ||
        (signals.evidence.isNotEmpty && (!canStripSegments || signals.removesAllMedia))) {
      throw const HlsAdFilterException('检测到广告，但此清单无法安全剔除广告分片');
    }
    final toDrop = <int>{
      ...signals.lines,
      if (filterEnabled) ...hlsInterstitialLines(rawLines),
    };
    if (signals.evidence.isNotEmpty) {
      toDrop.addAll(verified);
      // Preserve the decoder's boundary at the next retained media segment.
      var discontinuity = -1;
      for (var i = 0; i < rawLines.length; i++) {
        if (toDrop.contains(i)) continue;
        final line = rawLines[i].trim();
        if (line == '#EXT-X-DISCONTINUITY') {
          if (discontinuity >= 0) toDrop.add(discontinuity);
          discontinuity = i;
        } else if (line.isNotEmpty && !line.startsWith('#')) {
          discontinuity = -1;
        }
      }
      if (discontinuity >= 0) toDrop.add(discontinuity);
    }
    final adCandidates = signals.evidence.length;
    final dropDecision = !filterEnabled ? 'disabled' : isVod ? 'vod' : 'slidingWindow';
    final removed = segs.where((s) => toDrop.contains(s.uriIdx));
    final removedMs = removed.fold<int>(0, (ms, s) => ms + s.durMs);
    final droppedSec = (removedMs / 1000).round();

    final adRemoval = owner.adLabel == null
        ? null : AdRemoval.fromPlaylist(rawLines, base, toDrop);

    if (absoluteUris) {
      if (toDrop.isEmpty && !filterEnabled) return null;
      try {
        onAdTrace?.call(AdTracePlaylist(text, base, toDrop));
      } catch (_) {
        PlaybackProbe.log('AD_LIST', 'id=local traceUnavailable=true');
      }
      return (body: [
        for (var i = 0; i < entries.length; i++)
          if (!toDrop.contains(i))
            if (entries[i].uri case final uri?)
              _resolve(base.toString(), uri) ?? entries[i].raw
            else
              _rewriteUriAttr(entries[i].raw, base),
        '',
      ].join('\n'), removal: adRemoval);
    }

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
    var variantUri = false;
    final allowChildCuts = owner.allowMediaCuts && !hasLinkedHlsTracks(rawLines);
    final defaultExtension = text.contains('#EXT-X-MAP:') ? 'm4s' : 'ts';
    for (var i = 0; i < entries.length; i++) {
      final e = entries[i];
      if (toDrop.contains(i)) continue;
      if (e.isTag) {
        var l = e.raw;
        if (l.trim().isNotEmpty) {
          if (l.trimLeft().startsWith('#EXT-X-STREAM-INF:')) variantUri = true;
          l = _rewriteUriAttr(l, base, owner: owner);
        }
        out.add(l);
        continue;
      }
      final line = e.uri!;
      final isSub = variantUri || _looksPlaylist(line);
      variantUri = false;
      final abs = _resolve(base.toString(), line);
      if (abs == null) {
        out.add(e.raw);
        continue;
      }
      final id = _register(abs, owner.headers, playlist: isSub,
          adLabel: isSub ? owner.adLabel : null, allowMediaCuts: !isSub || allowChildCuts);
      _targets[id]?.owners.add(owner.id);
      if (_targets[id]?.playlist == true) {
        (owner.childPlaylists ??= <String>{}).add(id);
      }
      final root = _followRoots.contains(owner.id) ? owner.id : _followChildren[owner.id];
      if (root != null && _targets[id]?.playlist == true) _followChildren[id] = root;
      if (isSub) {
        _childOf[owner.id] = id;
        traceChildren?.add(id);
        out.add(_playlistPath(id));
      } else {
        out.add(_segmentPath(id, abs, defaultExtension: defaultExtension));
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
    if (_followRoots.contains(owner.id) || _followChildren.containsKey(owner.id)) {
      if (isVod && kept.isNotEmpty && !text.contains('#EXT-X-BYTERANGE')) {
        _followVod.add(owner.id);
      } else {
        _followVod.remove(owner.id);
      }
    } else {
      _maybeStartPrefetch(owner.id, isVod: isVod);
    }
    return (body: out.join('\n'), removal: adRemoval);
  }

  static final _hlsUriAttribute = RegExp(r'([:,])URI="([^"]+)"');
  static final _hlsAssetAttribute =
      RegExp(r'([:,]X-ASSET-(?:URI|LIST))="([^"]+)"');

  String _rewriteUriAttr(String line, Uri base, {_Target? owner}) {
    if (!line.contains('URI="') && !line.contains('X-ASSET-LIST="')) return line;
    final tag = line.trimLeft().split(':').first;
    if (tag == '#EXT-X-DATERANGE') {
      // Preserve the upstream URL if the user has turned ad filtering off.
      return line.replaceAllMapped(_hlsAssetAttribute, (m) {
        final abs = _resolve(base.toString(), m.group(2)!);
        return abs == null ? m.group(0)! : '${m.group(1)}="$abs"';
      });
    }
    return line.replaceAllMapped(_hlsUriAttribute, (m) {
      final abs = _resolve(base.toString(), m.group(2)!);
      if (abs == null) return m.group(0)!;
      if (owner == null) return '${m.group(1)}URI="$abs"';
      final playlist = tag == '#EXT-X-MEDIA' ||
          tag == '#EXT-X-I-FRAME-STREAM-INF' ||
          tag == '#EXT-X-IMAGE-STREAM-INF' ||
          tag == '#EXT-X-RENDITION-REPORT';
      final id = _register(abs, owner.headers, playlist: playlist,
          adLabel: playlist ? owner.adLabel : null);
      _targets[id]?.owners.add(owner.id);
      if (_targets[id]?.playlist == true) {
        (owner.childPlaylists ??= <String>{}).add(id);
      }
      final root = _followRoots.contains(owner.id) ? owner.id : _followChildren[owner.id];
      if (root != null && _targets[id]?.playlist == true) _followChildren[id] = root;
      final path = playlist
          ? _playlistPath(id)
          : _segmentPath(id, abs,
              defaultExtension: tag == '#EXT-X-MAP' ? 'mp4' : null);
      return '${m.group(1)}URI="$path"';
    });
  }

  static int _parseExtinfMs(String line) =>
      (_parseExtinfSeconds(line) * 1000).round();

  static double _parseExtinfSeconds(String line) {
    final body = line.substring(line.indexOf(':') + 1);
    final comma = body.indexOf(',');
    final numStr = (comma >= 0 ? body.substring(0, comma) : body).trim();
    final seconds = double.tryParse(numStr);
    return seconds != null && seconds.isFinite ? seconds : 0;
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

    final single = hasRange && !range.contains(',') ? _parseRange(range) : null;
    if (!hasRange || single != null) {
      if (req.method != 'HEAD') _followDemand(t);
      if (_have.contains(name) && await f.exists()) {
        try {
          final len = await f.length();
          final start = single?.start ?? 0;
          final end = min(single?.end ?? len - 1, len - 1);
          final res = req.response;
          res.headers.contentType = _contentTypeFor(t.url);
          res.headers.set('Access-Control-Allow-Origin', '*');
          res.headers.set('Accept-Ranges', 'bytes');
          if (start > end) {
            res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
            res.headers.set('Content-Range', 'bytes */$len');
          } else {
            if (single != null) {
              res.statusCode = HttpStatus.partialContent;
              res.headers.set('Content-Range', 'bytes $start-$end/$len');
            }
            res.contentLength = end - start + 1;
            if (req.method != 'HEAD') await res.addStream(f.openRead(start, end + 1));
          }
          await res.close();
          try { await f.setLastModified(DateTime.now()); } catch (_) {}
          return;
        } catch (_) {
          // A concurrent eviction can remove the file between exists and open.
          if (await f.exists()) {
            try { await req.response.close(); } catch (_) {}
            return;
          }
          _have.remove(name);
        }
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
    final m = RegExp(r'^\s*bytes\s*=\s*(\d+)\s*-\s*(\d*)\s*$', caseSensitive: false)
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

  static bool _isErrorDocument(HttpClientResponse response) {
    final mime = response.headers.contentType?.mimeType;
    return mime == 'text/html' || mime == 'application/json';
  }

  Future<void> _proxySegment(
      HttpRequest req, _Target t, File f,
      {required bool hasRange, String? range}) async {
    final pooled = t.owners.any(_followVod.contains);
    final client = pooled ? (_segmentClient ??= HttpClient()
      ..idleTimeout = const Duration(seconds: 20)
      ..connectionTimeout = const Duration(seconds: 10)) :
        (HttpClient()..connectionTimeout = const Duration(seconds: 12));
    final name = _baseName(f.path);
    File? tmp;
    IOSink? sink;
    var wrote = 0;
    var ownsCacheWrite = false;
    final epoch = _segmentEpoch;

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
      // Dart reports the compressed wire size even when delivering decoded bytes.
      final cl = resp.compressionState == HttpClientResponseCompressionState.decompressed
          ? -1 : resp.contentLength;
      if (cl >= 0) res.contentLength = cl;

      // 只有「完整 200 响应」才写盘；Range 请求不缓存（避免存半截文件）
      ownsCacheWrite = epoch == _segmentEpoch && _clearing == null &&
          resp.statusCode == 200 && !_isErrorDocument(resp) &&
          req.method != 'HEAD' && !hasRange && cl != 0 && !_have.contains(name) && _inflight.add(name);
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
      final chunks = resp.timeout(const Duration(seconds: 12));
      await res.addStream(chunks.asyncMap((chunk) async {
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
        if (wrote > 0 && (cl < 0 || cl == wrote) &&
            epoch == _segmentEpoch && await _commit(tmp, f)) {
          tmp = null;
        }
      }
    } catch (e) {
      kLog('[缓存] 分片代理失败 ${t.url}: $e');
      try {
        await sink?.close();
      } catch (_) {}
      try {
        req.response.statusCode = HttpStatus.badGateway;
        req.response.contentLength = 0;
      } catch (_) {}
      try {
        await req.response.close();
      } catch (_) {}
    } finally {
      try {
        if (tmp != null && await tmp.exists()) await tmp.delete();
      } catch (_) {}
      if (ownsCacheWrite) _endSegmentWrite(name);
      if (!pooled) client.close(force: true);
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
        if (!_have.contains(name)) continue;
        try {
          files.add((f: ent, len: await ent.length(), at: await ent.lastModified()));
        } catch (_) {}
      }
      files.sort((a, b) => a.at.compareTo(b.at));
      final target = (capBytes * 0.8).round();
      for (final e in files) {
        if (_totalBytes <= target) break;
        final name = _baseName(e.f.path);
        if (!_have.contains(name) || _inflight.contains(name) ||
            _prewarming.contains(name) || _fileWriting.contains(name)) {
          continue;
        }
        try {
          await e.f.delete();
          if (_have.remove(name)) _totalBytes -= e.len;
          _fileSizes.remove(name);
          if (_fileTotals.remove(name) != null) {
            final sidecar = File('${e.f.path}.len');
            if (await sidecar.exists()) await sidecar.delete();
          }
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

  /// 仅使用有结束标志的点播清单，按实际保留的分片计时。
  int vodDurationMs(String id) {
    for (var depth = 0; depth < 4; depth++) {
      final segments = _playlistSegs[id];
      if (segments != null && segments.isNotEmpty) {
        return (_playlistMemo[id]?.text.contains('#EXT-X-ENDLIST') ?? false)
            ? segments.last.endMs : 0;
      }
      final child = _childOf[id];
      if (child == null) break;
      id = child;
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
        return '$baseLocalUrl${_segmentPath(first.id, first.url)}';
      }
      if (variants != 1 || text.contains('#EXT-X-MEDIA:')) return null;
      final child = _childOf[id];
      if (child == null) return null;
      if (!_playlistSegs.containsKey(child) &&
          !await _selfCheck('$baseLocalUrl${_playlistPath(child)}')) {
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
    if (_prewarming.contains(key)) return null;
    final d = _dir;
    if (d == null) return null;
    final f = File('${d.path}/$key');
    if (!f.existsSync()) return null;
    final total = _fileTotals[key];
    if (total == null) return null;
    final len = f.lengthSync();
    if (len != total) {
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
    bool isMp4 = false,
    int maxBytes = 400 * 1024 * 1024,
    int maxSpeed = 2 * 1024 * 1024, // 2MB/s，别把正在播的视频挤干
  }) async {
    if (!enabled) return;
    if (!isMp4 && !_looksMp4(url)) return;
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
      final target = File('${_dir!.path}/$key');
      final previousLength = await target.exists() ? await target.length() : 0;
      var base = previousLength;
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
      if (resp.statusCode == 206) {
        final range = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$').firstMatch(cr ?? '');
        if (range == null || int.tryParse(range[1]!) != base) return;
        total = int.tryParse(range[3]!);
        if (total == null ||
            int.parse(range[2]!) >= total ||
            (base > 0 && total != _fileTotals[key])) {
          return;
        }
      } else {
        // A full response replaces any older prefix.
        base = 0;
        if (resp.contentLength > 0) total = resp.contentLength;
      }
      if (total == null || total > maxBytes) return;
      if (base == 0) {
        part = File('${_dir!.path}/$key.part');
        sink = part.openWrite();
      } else {
        sink = target.openWrite(mode: FileMode.append);
      }
      var got = base;
      final sw = Stopwatch()..start();
      await for (final chunk in resp) {
        if (got + chunk.length > total) {
          throw const FormatException('MP4 length mismatch');
        }
        sink.add(chunk);
        got += chunk.length;
        _fileSizes[key] = got;
        // 限速：按已用时间补足睡眠
        final wantMs = (got - base) * 1000 ~/ maxSpeed;
        final elapsed = sw.elapsedMilliseconds;
        if (wantMs > elapsed) {
          await Future<void>.delayed(Duration(milliseconds: wantMs - elapsed));
        }
        if (got >= maxBytes) break;
      }
      await sink.close();
      sink = null;
      if (got == total) {
        try {
          await OfflineMedia.validateMp4(part ?? target, total, true);
        } on OfflineMediaException {
          if (part == null) {
            await target.delete();
            _fileSizes.remove(key);
            if (_have.remove(key)) _totalBytes -= previousLength;
          }
          rethrow;
        }
      }
      if (part != null) {
        await part.rename(target.path);
        part = null;
      }
      _fileTotals[key] = total;
      await _writeTotal(key, total);
      _totalBytes += got - (_have.contains(key) ? previousLength : 0);
      _have.add(key);
      unawaited(_evictIfNeeded());
      kLog('[缓存] mp4 预取完成 ${(got / 1024 / 1024).toStringAsFixed(1)}MB '
          '→ ${_baseName(target.path)}');
    } catch (e) {
      kLog('[缓存] mp4 预取中断（已保留前缀）: $e');
    } finally {
      try {
        await sink?.close();
      } catch (_) {}
      client.close(force: true);
      if (part != null) {
        try {
          await part.delete();
        } on FileSystemException {
          // Staging file may have been removed by a cache cleanup.
        }
      }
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
    if (!enabled || _prefetching || _clearing != null) return 0;
    final epoch = _segmentEpoch;
    if (!_looksPlaylist(url)) return 0;
    if (!await ensureStarted() || _prefetching || epoch != _segmentEpoch) return 0;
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
      final lines = playlist.lines;
      final base = playlist.base;
      final filterEnabled = Store.settings.adFilterEnabled;
      final verified = filterEnabled ? await verifiedAdLines(lines, base) : emptyAdVerification;
      final signals = filterEnabled
          ? inspectHlsAdSignals(
              lines,
              base,
              knownLines: verified.removed,
              suspectedLines: verified.candidates,
              transportLines: await findHlsTransportAds(lines, base, headers),
            )
          : const HlsAdSignals({}, {}, 0);
      if (signals.unmappedAdBreak) return 0;
      final urls = <String>[];
      for (final (i, raw) in lines.indexed) {
        final line = raw.trim();
        if (line.isEmpty || line.startsWith('#') || signals.lines.contains(i)) continue;
        final abs = _resolve(base.toString(), line);
        if (abs == null || _looksPlaylist(abs)) continue;
        urls.add(abs);
        if (urls.length >= maxSegments) break;
      }
      // ③ 顺序下载（并发 2，尽量不占满链路）
      final queue = List<String>.of(urls);
      Future<void> worker() async {
        while (epoch == _segmentEpoch && queue.isNotEmpty && got < budgetBytes) {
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
      Map<String, String> headers, String name, {int byteLimit = capBytes}) async {
    if (_clearing != null || _have.contains(name) || !_inflight.add(name)) return 0;
    final epoch = _segmentEpoch;
    File? tmp;
    IOSink? sink;
    var wrote = 0;
    try {
      final req = await client.getUrl(Uri.parse(url));
      headers.forEach((k, v) => req.headers.set(k, v));
      final resp = await req.close().timeout(const Duration(seconds: 20));
      if (resp.statusCode != 200 || resp.contentLength > byteLimit ||
          _isErrorDocument(resp)) {
        await resp.listen((_) {}).cancel();
        return 0;
      }
      final d = _dir;
      if (d == null || epoch != _segmentEpoch) return 0;
      tmp = File('${d.path}/tmp-$name-${DateTime.now().microsecondsSinceEpoch}');
      sink = tmp.openWrite();
      await sink.addStream(resp.timeout(const Duration(seconds: 15)).map((chunk) {
        wrote += chunk.length;
        if (wrote > byteLimit) throw const FileSystemException('Segment too large');
        return chunk;
      }));
      await sink.close();
      sink = null;
      if (wrote == 0 || (resp.compressionState != HttpClientResponseCompressionState.decompressed &&
          resp.contentLength > 0 && wrote != resp.contentLength) ||
          epoch != _segmentEpoch || !await _commit(tmp, File('${d.path}/$name'))) {
        return 0;
      }
      tmp = null;
      return wrote;
    } catch (_) {
      try {
        await sink?.close();
      } catch (_) {}
      return 0;
    } finally {
      try {
        if (tmp != null && await tmp.exists()) await tmp.delete();
      } catch (_) {}
      _endSegmentWrite(name);
    }
  }

  /// 清空缓存（设置页「清除媒体缓存」）
  Future<void> clear() => _clearing ??= _clear().whenComplete(() {
    _clearing = null;
  });

  Future<void> _clear() async {
    // The HTTP response can finish before its temporary file is renamed.
    // Invalidate older downloads, then let local writers close without
    // making the settings screen wait for a slow upstream response.
    _segmentEpoch++;
    _stopWindow();
    _segmentClient?.close();
    _segmentClient = null;
    for (final session in _progressive.values) {
      session.close();
    }
    _progressive.clear();
    _followRoots.clear();
    _followChildren.clear();
    _followVod.clear();
    _childOf.clear();
    if (_inflight.isNotEmpty) {
      final drained = _writesDrained = Completer<void>();
      await drained.future.timeout(const Duration(milliseconds: 500), onTimeout: () {});
      _writesDrained = null;
    }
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
      _prefetchStarted.clear();
      _adStrippedSec.clear();
      _targets.clear();
      _adTracePlaylists.clear();
      _targetByKey.clear();
      _playlistMemo.clear();
      _playlistFetchedAt.clear();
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
