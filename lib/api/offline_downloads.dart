import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../models.dart';
import '../store/local_store.dart';
import 'ad_probe.dart';
import 'danmaku_api.dart';
import 'danmaku_source.dart';
import 'kazumi_rules.dart';
import 'offline_media.dart';
import 'play_resolver.dart';
import 'sefun_playback.dart';
import 'xfdm_web_playback.dart';

class OfflineRequest {
  const OfflineRequest({
    required this.subject,
    required this.rule,
    required this.line,
    required this.page,
    required this.title,
    required this.sort,
    this.danmakuSort,
  });

  final Subject subject;
  final KazumiRule rule;
  final String line;
  final String page;
  final String title;
  final double sort;
  final double? danmakuSort;

  String get id => sha256
      .convert(
        utf8.encode(jsonEncode([subject.id, rule.name, line, page, sort])),
      )
      .toString();

  Map<String, Object?> toJson() => {
    'subject': {
      'id': subject.id,
      'name': subject.name,
      'name_cn': subject.nameCn,
      'images': subject.images.toJson(),
    },
    'rule': rule.toJson(),
    'line': line,
    'page': page,
    'title': title,
    'sort': sort,
    if (danmakuSort != null) 'danmakuSort': danmakuSort,
  };

  factory OfflineRequest.fromJson(Map<String, dynamic> json) => OfflineRequest(
    subject: Subject.fromJson(json['subject'] as Map<String, dynamic>),
    rule: KazumiRule.fromJson(json['rule'] as Map<String, dynamic>),
    line: json['line'] as String,
    page: json['page'] as String,
    title: json['title'] as String,
    sort: (json['sort'] as num).toDouble(),
    danmakuSort: (json['danmakuSort'] as num?)?.toDouble(),
  );
}

enum OfflineState { queued, resolving, downloading, paused, ready, failed }

class OfflineItem {
  OfflineItem(this.request, this._directory);

  final OfflineRequest request;
  final Directory _directory;
  OfflineState state = OfflineState.paused;
  OfflineProgress progress = (
    bytes: 0,
    totalBytes: null,
    completed: 0,
    total: null,
  );
  String? error;
  int removedAds = 0;
  bool danmakuSaved = false;
  bool downloadingDanmaku = false;
  bool danmakuUnavailable = false;
  ResolvedStream? _prepared;

  int get bytes => progress.bytes;
  bool get active =>
      state == OfflineState.resolving || state == OfflineState.downloading;
  double? get fraction {
    if (state == OfflineState.ready) return 1;
    final units = progress.total;
    final total = progress.totalBytes;
    if (units != null && units > 0) return min(.99, progress.completed / units);
    if (total != null && total > 0) return min(.99, progress.bytes / total);
    return null;
  }

  Directory get _content => Directory('${_directory.path}/content');
  File get _danmaku => File('${_directory.path}/danmaku.json');
}

class OfflineCancel {
  bool cancelled = false;
  bool refreshSource = false;
  VoidCallback? onCancel;

  void cancel() {
    cancelled = true;
    onCancel?.call();
  }
}

typedef OfflineResolve =
    Future<ResolvedStream> Function(OfflineRequest, OfflineCancel);

class OfflineDownloads extends ChangeNotifier {
  OfflineDownloads({
    Future<Directory> Function()? storage,
    Future<List<DanmakuItem>> Function(OfflineRequest)? fetchDanmaku,
    Future<Set<int>> Function(List<String>, Uri, Map<String, String>)?
    verifiedAds,
  }) : _storage = storage ?? getApplicationSupportDirectory,
       _fetchDanmaku = fetchDanmaku,
       _verifiedAds = verifiedAds;

  static final instance = OfflineDownloads(
    fetchDanmaku: _matchDanmaku,
    verifiedAds: (lines, base, headers) async =>
        (await AdProbe.verifiedLines(lines, base, headers)).removed,
  );

  final Future<Directory> Function() _storage;
  final Future<List<DanmakuItem>> Function(OfflineRequest)? _fetchDanmaku;
  final _danmakuTasks = <OfflineItem, Future<void>>{};
  final Future<Set<int>> Function(List<String>, Uri, Map<String, String>)?
  _verifiedAds;
  final _items = <String, OfflineItem>{};
  final _deleting = <OfflineItem>{};
  OfflineResolve? _resolve;
  Future<void>? _loaded;
  static const _maxDownloads = 3;
  final _running = <OfflineItem, ({OfflineCancel stop, Future<void> done})>{};
  final _creating = <String>{};
  late Directory _root;

  List<OfflineItem> get items =>
      List.unmodifiable(_items.values.toList().reversed);

  void setResolver(OfflineResolve? resolver) {
    _resolve = resolver;
    if (resolver == null) {
      for (final item in _running.keys.toList()) {
        pause(item);
      }
      return;
    }
    _start();
  }

  Future<void> load() => _loaded ??= _load();

  Future<void> _load() async {
    final support = await _storage();
    _root = await Directory(
      '${support.path}/offline-v1',
    ).create(recursive: true);
    await for (final entity in _root.list(followLinks: false)) {
      if (entity is! Directory ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(_leaf(entity))) {
        continue;
      }
      try {
        final request = OfflineRequest.fromJson(
          jsonDecode(await File('${entity.path}/request.json').readAsString())
              as Map<String, dynamic>,
        );
        if (request.id != _leaf(entity)) continue;
        final item = OfflineItem(request, entity);
        item.danmakuSaved = await item._danmaku.exists();
        if (await item._content.exists()) {
          await _restoreReady(item);
        }
        _items[request.id] = item;
        await _erase(Directory('${entity.path}/content.part'));
      } catch (_) {
        // An interrupted metadata write cannot become a playable entry.
      }
    }
    notifyListeners();
  }

  Future<int> enqueue(
    Iterable<OfflineRequest> requests, {
    Map<String, ResolvedStream> prepared = const {},
  }) async {
    await load();
    var added = 0;
    for (final request in requests) {
      final existing = _items[request.id];
      if (existing != null) {
        if (!_deleting.contains(existing) &&
            (existing.state == OfflineState.paused ||
                existing.state == OfflineState.failed)) {
          existing._prepared = prepared[request.page];
          retry(existing);
          added++;
        }
        continue;
      }
      if (!_creating.add(request.id)) continue;
      final folder = Directory('${_root.path}/${request.id}');
      final item = OfflineItem(request, folder);
      item._prepared = prepared[request.page];
      try {
        await folder.create();
        final draft = File('${folder.path}/request.tmp');
        await draft.writeAsString(jsonEncode(request.toJson()), flush: true);
        await draft.rename('${folder.path}/request.json');
        _items[request.id] = item;
        item.state = OfflineState.queued;
        added++;
      } catch (_) {
        notifyListeners();
        _start();
        rethrow;
      } finally {
        _creating.remove(request.id);
      }
    }
    notifyListeners();
    _start();
    return added;
  }

  void pause(OfflineItem item) {
    if (!item.active && item.state != OfflineState.queued) return;
    item.state = OfflineState.paused;
    _running[item]?.stop.cancel();
    notifyListeners();
  }

  void retry(OfflineItem item) {
    if (_deleting.contains(item) || _items[item.request.id] != item) return;
    if (item.state != OfflineState.paused &&
        item.state != OfflineState.failed) {
      return;
    }
    item
      ..state = OfflineState.queued
      ..error = null
      ..progress = (bytes: 0, totalBytes: null, completed: 0, total: null);
    notifyListeners();
    _start();
  }

  Future<void> delete(OfflineItem item) async {
    if (_items[item.request.id] != item || !_deleting.add(item)) return;
    try {
      pause(item);
      await _running[item]?.done;
      await _danmakuTasks[item];
      await _erase(item._directory);
      _items.remove(item.request.id);
    } finally {
      _deleting.remove(item);
      notifyListeners();
    }
  }

  static Future<List<DanmakuItem>> _matchDanmaku(OfflineRequest request) async {
    final api = DanmakuApi(
      appId: Store.settings.danmakuAppId,
      appSecret: Store.settings.danmakuAppSecret,
      danmuApiBaseUrl: Store.settings.danmakuApiBaseUrl,
    );
    try {
      return await api
          .fetchAll(
            request.subject.displayName,
            request.danmakuSort ?? request.sort,
          )
          .timeout(const Duration(seconds: 30));
    } finally {
      api.dispose();
    }
  }

  Future<void> downloadDanmaku(OfflineItem item) async {
    if (_fetchDanmaku == null ||
        item.danmakuSaved ||
        _deleting.contains(item) ||
        _items[item.request.id] != item)
      return;
    await _danmakuTasks.putIfAbsent(
      item,
      () => Future<void>(() => _saveDanmaku(item)),
    );
  }

  Future<void> _saveDanmaku(OfflineItem item) async {
    item.downloadingDanmaku = true;
    item.danmakuUnavailable = false;
    notifyListeners();
    try {
      final items = await _fetchDanmaku!(item.request);
      if (_deleting.contains(item)) return;
      if (items.isEmpty) {
        item.danmakuUnavailable = true;
        return;
      }
      final draft = File('${item._danmaku.path}.part');
      await draft.writeAsString(
        jsonEncode([
          for (final comment in items)
            [
              comment.timeMs,
              comment.text,
              comment.mode.name,
              comment.color,
              comment.source,
            ],
        ]),
        flush: true,
      );
      await draft.rename(item._danmaku.path);
      item.danmakuSaved = true;
    } catch (_) {
      item.danmakuUnavailable = true;
    } finally {
      _danmakuTasks.remove(item);
      item.downloadingDanmaku = false;
      notifyListeners();
    }
  }

  Future<List<DanmakuItem>> danmakuFor(OfflineItem item) async {
    if (!item.danmakuSaved) return const [];
    try {
      final rows = jsonDecode(await item._danmaku.readAsString()) as List;
      return [
        for (final row in rows)
          DanmakuItem(
            timeMs: row[0] as int,
            text: row[1] as String,
            mode: DanmakuMode.values.byName(row[2] as String),
            color: row[3] as int,
            source: row[4] as String,
          ),
      ];
    } catch (_) {
      item.danmakuSaved = false;
      item.danmakuUnavailable = true;
      notifyListeners();
      return const [];
    }
  }

  void _start() {
    final resolver = _resolve;
    if (resolver == null) return;
    for (final item in _items.values) {
      if (_running.length >= _maxDownloads) break;
      if (item.state != OfflineState.queued ||
          _running.containsKey(item) ||
          _deleting.contains(item)) {
        continue;
      }
      final stop = OfflineCancel();
      // Reserve the slot before the worker can notify listeners or await I/O.
      final done =
          Future<void>(() async {
            if (!stop.cancelled) await _run(item, resolver, stop);
          }).whenComplete(() {
            _running.remove(item);
            _start();
          });
      _running[item] = (stop: stop, done: done);
    }
  }

  Future<void> _run(
    OfflineItem next,
    OfflineResolve resolver,
    OfflineCancel stop,
  ) async {
    final draft = Directory('${next._directory.path}/content.part');
    try {
      var prepared = next._prepared;
      next._prepared = null;
      final preparedExpiry = prepared?.expiresAtMs;
      if (preparedExpiry != null &&
          preparedExpiry <= DateTime.now().millisecondsSinceEpoch + 1500) {
        prepared = null;
      }
      final mp4Source = isDirectVideoSource(next.request.rule.name);
      unawaited(downloadDanmaku(next));
      late final OfflineMediaPack pack;
      for (var attempt = 0; ; attempt++) {
        try {
          next.state = OfflineState.resolving;
          notifyListeners();
          if (stop.cancelled) return;
          final stream = prepared ?? await resolver(next.request, stop);
          if (stop.cancelled) return;
          if (stream.isEmpty) {
            throw const OfflineMediaException(
              '所选线路暂时无法解析，请重试或选择其他线路',
              refreshSource: true,
            );
          }
          await _erase(draft);
          await draft.create();
          if (stop.cancelled) return;
          final media = OfflineMedia((progress) {
            if (!stop.cancelled) {
              next.progress = progress;
              notifyListeners();
            }
          }, verifiedAds: _verifiedAds);
          stop.onCancel = media.cancel;
          next.state = OfflineState.downloading;
          next.progress = (
            bytes: 0,
            totalBytes: null,
            completed: 0,
            total: null,
          );
          notifyListeners();
          pack = await media.save(
            Uri.parse(
              isSefunEpisode(next.request.page) ? stream.url : stream.mediaUrl,
            ),
            stream.headers,
            draft,
            hls: stream.type.toLowerCase().contains('mpegurl'),
          );
          break;
        } on OfflineMediaException catch (error) {
          if (stop.cancelled ||
              attempt > 0 ||
              error.statusCode == 429 ||
              (prepared == null && !error.refreshSource && !mp4Source)) {
            rethrow;
          }
          stop.refreshSource = prepared == null;
          prepared = null;
        }
      }
      if (stop.cancelled) return;
      await File('${draft.path}/complete.json').writeAsString(
        jsonEncode({
          'entry': pack.entry,
          'files': pack.files,
          'removedAds': pack.removedAds,
        }),
        flush: true,
      );
      if (stop.cancelled) return;
      await _erase(next._content);
      if (stop.cancelled) return;
      await draft.rename(next._content.path);
      await _restoreReady(next);
      if (next.state == OfflineState.ready) {
        final request = next.request;
        final label = '${request.subject.displayName} · 第 ${request.sort.toStringAsFixed(0)} 集 · ${request.rule.name}';
        for (final removal in pack.adRemovals) {
          Store.adRemovals.record(label, removal, offline: true);
        }
      }
    } catch (error) {
      if (!stop.cancelled) {
        next.state = OfflineState.failed;
        next.error = switch (error) {
          OfflineMediaException() => error.message,
          ResolveException() => error.message,
          XfdmPlaybackRateLimit() => error.toString(),
          FileSystemException() => '无法写入本机，请检查可用存储空间',
          _ => '暂时下载失败，请重试',
        };
      }
    } finally {
      try {
        await _erase(draft);
      } on FileSystemException {
        // A later retry or app restart can clean up a failed staging directory.
      }
      stop.onCancel = null;
      notifyListeners();
    }
  }

  static Future<void> _restoreReady(OfflineItem item) async {
    try {
      final pack = await _readPack(item._content);
      item
        ..removedAds = pack.removedAds
        ..state = OfflineState.ready
        ..progress = (
          bytes: pack.files.values.fold(0, (a, b) => a + b),
          totalBytes: null,
          completed: pack.files.length,
          total: pack.files.length,
        );
    } catch (_) {
      item
        ..state = OfflineState.failed
        ..error = '本地视频缺少文件，请重新下载';
    }
  }

  Future<OfflinePlayback> open(OfflineItem item) async {
    if (item.state != OfflineState.ready) {
      throw const OfflineMediaException('这集尚未下载完成');
    }
    final ({String entry, Map<String, int> files, int removedAds}) pack;
    try {
      pack = await _readPack(item._content);
    } catch (_) {
      item
        ..state = OfflineState.failed
        ..error = '本地视频缺少文件，请重新下载';
      notifyListeners();
      throw const OfflineMediaException('本地视频缺少文件，请重新下载');
    }
    return OfflinePlayback.start(item._content, pack.entry, pack.files);
  }

  static Future<({String entry, Map<String, int> files, int removedAds})>
  _readPack(Directory directory) async {
    final json =
        jsonDecode(await File('${directory.path}/complete.json').readAsString())
            as Map<String, dynamic>;
    final entry = json['entry'] as String;
    final files = Map<String, int>.from(json['files'] as Map);
    if ((entry != 'index.m3u8' && entry != 'video.mp4') ||
        !files.containsKey(entry)) {
      throw const FormatException('Missing offline entry');
    }
    for (final item in files.entries) {
      if (!RegExp(r'^[a-zA-Z0-9_.-]+$').hasMatch(item.key) ||
          item.key == '.' ||
          item.key == '..' ||
          item.value <= 0 ||
          await File('${directory.path}/${item.key}').length() != item.value) {
        throw const FormatException('Incomplete offline file');
      }
    }
    return (
      entry: entry,
      files: files,
      removedAds: (json['removedAds'] as int?) ?? 0,
    );
  }

  static String _leaf(FileSystemEntity entry) =>
      entry.uri.pathSegments.where((name) => name.isNotEmpty).last;

  static Future<void> _erase(Directory directory) async {
    if (await FileSystemEntity.type(directory.path, followLinks: false) ==
        FileSystemEntityType.directory) {
      await directory.delete(recursive: true);
    }
  }
}

class OfflinePlayback {
  OfflinePlayback._(this._server, this.url);
  final HttpServer _server;
  final String url;
  Future<void> close() => _server.close(force: true);

  static Future<OfflinePlayback> start(
    Directory dir,
    String entry,
    Map<String, int> files,
  ) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final random = Random.secure();
    final token = base64Url.encode(
      List.generate(18, (_) => random.nextInt(256)),
    );
    server.listen((request) async {
      final response = request.response;
      try {
        final path = request.uri.pathSegments;
        final name = path.length == 2 && path.first == token ? path.last : '';
        final size = files[name];
        if (size == null) {
          response.statusCode = 404;
          return;
        }
        if (request.method != 'GET' && request.method != 'HEAD') {
          response.statusCode = 405;
          return;
        }
        final file = File('${dir.path}/$name');
        if (await file.length() != size) {
          response.statusCode = 404;
          return;
        }
        var start = 0;
        var end = size - 1;
        final raw = request.headers.value(HttpHeaders.rangeHeader);
        if (raw != null) {
          final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(raw);
          final first = int.tryParse(match?[1] ?? '');
          final last = int.tryParse(match?[2] ?? '');
          if (match == null ||
              (first == null && (last == null || last == 0)) ||
              (first != null &&
                  (first >= size || (last != null && last < first)))) {
            response.statusCode = 416;
            response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes */$size',
            );
            return;
          }
          start = first ?? max(0, size - last!);
          if (first != null && last != null) end = min(last, size - 1);
          response.statusCode = 206;
          response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/$size',
          );
        }
        response.headers.contentType = ContentType.parse(switch (name
            .split('.')
            .last) {
          'm3u8' => 'application/vnd.apple.mpegurl',
          'mp4' || 'm4s' => 'video/mp4',
          'ts' => 'video/mp2t',
          'aac' => 'audio/aac',
          'vtt' => 'text/vtt',
          'mp3' => 'audio/mpeg',
          _ => 'application/octet-stream',
        });
        response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        response.contentLength = end - start + 1;
        if (request.method == 'GET') {
          await response.addStream(file.openRead(start, end + 1));
        }
      } catch (_) {
        // A player can abort a request when seeking or leaving the page.
      } finally {
        try {
          await response.close();
        } catch (_) {}
      }
    });
    return OfflinePlayback._(
      server,
      'http://127.0.0.1:${server.port}/$token/$entry',
    );
  }
}
