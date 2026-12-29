/// 检查平台对应的发布包，Android 在应用内安装，iOS 前往官网下载并自行签名。
///
/// 检查时按平台与版本筛选正式发布的附件。
/// Android 下载完成后通过系统安装器确认安装。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show MethodChannel, MissingPluginException;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

import '../theme.dart' show kAppVersionNumber;
import 'bangumi_api.dart' show BangumiApi;
import 'diag_log.dart' show kLog;

class UpdateInfo {
  final String version; // 2.1.11
  final String tag; // android-v2.1.11
  final String assetName; // Kchan-Android-v2.1.11.apk
  final String assetUrl; // GitHub 原始下载地址
  final int size; // 字节

  const UpdateInfo({
    required this.version,
    required this.tag,
    required this.assetName,
    required this.assetUrl,
    required this.size,
  });
}

/// 【v2.1.12】R2 直链前缀（如 https://dl.kchan.top）。
/// 留空则只用 GitHub 镜像；填上后优先走 Cloudflare 边缘（国内最快）。
const String kR2Base = 'https://dl.kchan.top';

class UpdateService {
  static const _repo = 'Koyome/kchan';
  static const _ch = MethodChannel('me.koyome.kchan/update');

  /// 当前版本（例如 2.1.11+29）
  static Future<String> currentVersion() async {
    if (Platform.isWindows) return kAppVersionNumber;
    try {
      final i = await PackageInfo.fromPlatform();
      return i.version;
    } catch (_) {
      return '';
    }
  }

  static List<int> _parseVersionParts(String v) {
    final clean = v
        .trim()
        .replaceFirst(RegExp(r'^[vV]'), '')
        .split(RegExp(r'[-+]'))
        .first;
    return clean.split('.').map((e) => int.tryParse(e) ?? 0).toList();
  }

  /// 比较 a 与 b（a>b 返回正数；自动忽略 +build / -pre 后缀）
  static int compare(String a, String b) {
    final pa = _parseVersionParts(a);
    final pb = _parseVersionParts(b);
    for (var i = 0; i < 3; i++) {
      final x = i < pa.length ? pa[i] : 0;
      final y = i < pb.length ? pb[i] : 0;
      if (x != y) return x - y;
    }
    return 0;
  }

  /// 只选择对应平台的正式包，忽略预发布包和历史归档附件。
  static UpdateInfo? selectRelease(
    List<dynamic> releases, {
    required String current,
    required bool ios,
    required bool windows,
  }) {
    final pattern = windows
        ? r'^Kchan-Windows-v(\d+\.\d+\.\d+)(?:-Setup\.exe|\.zip)$'
        : ios
        ? r'^Kchan-iOS-v(\d+\.\d+\.\d+)(?:-b\d+)?(?:_no_sign)?\.ipa$'
        : r'^Kchan-Android-v(\d+\.\d+\.\d+)(?:-b\d+)?(?:-universal)?\.apk$';
    final assetVersion = RegExp(pattern, caseSensitive: false);
    UpdateInfo? best;
    for (final rel in releases.whereType<Map>()) {
      if (rel['draft'] == true || rel['prerelease'] == true) continue;
      final assets = rel['assets'];
      if (assets is! List) continue;
      for (final item in assets.whereType<Map>()) {
        final name = (item['name'] ?? '').toString();
        final version = assetVersion.firstMatch(name)?.group(1);
        if (version == null || compare(version, current) <= 0) {
          continue;
        }
        if (best != null) {
          final cmp = compare(version, best.version);
          if (cmp < 0) continue;
          if (cmp == 0) {
            final curIsSetup = name.toLowerCase().endsWith('-setup.exe');
            final bestIsSetup =
                best.assetName.toLowerCase().endsWith('-setup.exe');
            if (!curIsSetup || bestIsSetup) continue;
          }
        }
        best = UpdateInfo(
          version: version,
          tag: (rel['tag_name'] ?? '').toString(),
          assetName: name,
          assetUrl: (item['browser_download_url'] ?? '').toString(),
          size: (item['size'] is num) ? (item['size'] as num).toInt() : 0,
        );
      }
    }
    return best;
  }

  /// 解析 R2 快速更新清单（`https://dl.kchan.top/latest.json`）。
  /// 优先直连 Cloudflare 边缘，彻底规避 GitHub API 在国内超时及 60次/小时 限流。
  static UpdateInfo? parseManifest(
    Map<String, dynamic> manifest, {
    required String current,
    required bool ios,
    required bool windows,
  }) {
    final platforms = manifest['platforms'];
    if (platforms is! Map) return null;
    final key = windows ? 'windows' : (ios ? 'ios' : 'android');
    final entry = platforms[key];
    if (entry is! Map) return null;
    final version = (entry['version'] ?? manifest['version'] ?? '').toString().trim();
    final assetName = (entry['assetName'] ?? '').toString().trim();
    if (version.isEmpty || assetName.isEmpty) return null;
    if (compare(version, current) <= 0) return null;
    final tag = (entry['tag'] ?? manifest['tag'] ?? 'v$version').toString().trim();
    final url = (entry['url'] ?? entry['githubUrl'] ?? '').toString().trim();
    final githubUrl = (entry['githubUrl'] ?? '').toString().trim();
    final size = (entry['size'] is num) ? (entry['size'] as num).toInt() : 0;
    return UpdateInfo(
      version: version,
      tag: tag,
      assetName: assetName,
      assetUrl: githubUrl.isNotEmpty ? githubUrl : url,
      size: size,
    );
  }

  static Future<UpdateInfo?> _checkViaManifest(
    String current, {
    String? manifestUrl,
    bool? ios,
    bool? windows,
  }) async {
    final baseUrl = manifestUrl ?? (kR2Base.isNotEmpty ? '$kR2Base/latest.json' : '');
    if (baseUrl.isEmpty) return null;
    final minuteBucket = DateTime.now().millisecondsSinceEpoch ~/ 60000;
    final uri = Uri.parse(
      baseUrl.contains('?') ? '$baseUrl&t=$minuteBucket' : '$baseUrl?t=$minuteBucket',
    );
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6)
      ..userAgent = BangumiApi.userAgent;
    try {
      final req = await client.getUrl(uri);
      req.headers.set(HttpHeaders.acceptHeader, 'application/json');
      req.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      final res = await req.close().timeout(const Duration(seconds: 8));
      if (res.statusCode != 200) {
        throw HttpException('R2 更新清单返回 HTTP ${res.statusCode}');
      }
      final body = await utf8.decoder.bind(res).join().timeout(const Duration(seconds: 8));
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic> || decoded['platforms'] is! Map) {
        throw const FormatException('R2 更新清单格式异常');
      }
      final isIos = ios ?? Platform.isIOS;
      final isWindows = windows ?? Platform.isWindows;
      final key = isWindows ? 'windows' : (isIos ? 'ios' : 'android');
      final entry = decoded['platforms'][key];
      if (entry is! Map || (entry['assetName'] ?? '').toString().trim().isEmpty ||
          !RegExp(r'^[vV]?\d+\.\d+\.\d+(?:\+\d+)?$')
              .hasMatch((entry['version'] ?? decoded['version'] ?? '').toString().trim())) {
        // A partial publication is not proof that this platform is up to date.
        throw const FormatException('更新清单缺少当前平台的完整发布信息');
      }
      return parseManifest(decoded, current: current, ios: isIos, windows: isWindows);
    } finally {
      client.close(force: true);
    }
  }

  static Future<UpdateInfo?> check({
    String? current,
    String? manifestUrl,
    bool? ios,
    bool? windows,
  }) async {
    final rawCur = current ?? await currentVersion();
    final cur = rawCur.isEmpty ? kAppVersionNumber : rawCur;
    final isIos = ios ?? Platform.isIOS;
    final isWin = windows ?? Platform.isWindows;

    // ① 优先读 R2 轻量清单（国内 ~30–300ms，无 GitHub 60/h 限流）
    Object? manifestErr;
    if (manifestUrl != null || kR2Base.isNotEmpty) {
      try {
        final info = await _checkViaManifest(
          cur,
          manifestUrl: manifestUrl,
          ios: isIos,
          windows: isWin,
        );
        kLog('[更新] R2 清单检查成功：当前 $cur → ${info == null ? "已是最新" : "v${info.version}"}');
        return info;
      } catch (e) {
        manifestErr = e;
        kLog('[更新] R2 清单检查失败，回退 GitHub Releases: $e');
      }
    }

    // ② 兜底：回退 GitHub Releases API
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8)
      ..userAgent = BangumiApi.userAgent;
    try {
      final req = await client.getUrl(Uri.parse(
          'https://api.github.com/repos/$_repo/releases?per_page=10'));
      req.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
      final res = await req.close().timeout(const Duration(seconds: 12));
      if (res.statusCode != 200) {
        throw HttpException('检查更新失败，服务器返回 HTTP ${res.statusCode}');
      }
      final body = await utf8.decoder.bind(res).join().timeout(const Duration(seconds: 10));
      final list = jsonDecode(body);
      if (list is! List) throw const FormatException('无法读取发布信息');
      return selectRelease(list, current: cur, ios: isIos, windows: isWin);
    } catch (ghErr) {
      if (manifestErr != null) {
        kLog('[更新] GitHub 兜底也失败: $ghErr');
      }
      rethrow;
    } finally {
      client.close(force: true);
    }
  }

  static Future<void> openIosDownload() async {
    const browser = MethodChannel('me.koyome.kchan/ios_playback');
    final opened = await browser.invokeMethod<bool>('openWebPage', 'https://kchan.top/');
    if (opened != true) throw StateError('请在浏览器访问 kchan.top 下载 IPA');
  }

  static Future<void> openWindowsPackage(UpdateInfo info) async {
    final uri = Uri.tryParse(info.assetUrl);
    final r2Host = Uri.tryParse(kR2Base)?.host ?? '';
    final validGitHub = uri != null &&
        uri.scheme == 'https' &&
        uri.host == 'github.com' &&
        uri.path.startsWith('/$_repo/releases/download/') &&
        uri.path.endsWith('/${info.assetName}');
    final validR2 = uri != null &&
        uri.scheme == 'https' &&
        r2Host.isNotEmpty &&
        uri.host == r2Host &&
        uri.path.endsWith('/${info.assetName}');
    if (!Platform.isWindows || (!validGitHub && !validR2)) {
      throw StateError('Windows 更新包链接无效');
    }
    var url = uri.toString();
    if (kR2Base.isNotEmpty && !validR2) {
      final r2 = '$kR2Base/${info.assetName}';
      try {
        final size = await _contentLength(r2);
        if (size > 0 && (info.size == 0 || size == info.size)) url = r2;
      } catch (_) {
        // GitHub remains a fallback for releases that predate R2 hosting.
      }
    }
    final result = await Process.run('rundll32', ['url.dll,FileProtocolHandler', url]);
    if (result.exitCode != 0) throw StateError('无法打开默认浏览器');
  }

  /// 优先使用 R2，按字节范围并发下载，保留发布页地址作为回退。
  static Future<File> download(
    UpdateInfo info, {
    void Function(double progress)? onProgress,
    void Function(double bytesPerSec, int got, int total)? onSpeed,
  }) async {
    final dir = await getTemporaryDirectory();
    final upd = Directory('${dir.path}/updates');
    if (!await upd.exists()) await upd.create(recursive: true);
    final out = File('${upd.path}/${info.assetName}');

    final urls = <String>[
      if (kR2Base.isNotEmpty) '$kR2Base/${info.assetName}',
      if (info.assetUrl.isNotEmpty) info.assetUrl,
      'https://bgm.kchan.top/dl/$_repo/${info.tag}/${info.assetName}',
    ];

    // 【v2.1.13】版本守卫：包版本必须高于当前版本，否则直接拒绝（防循环更新）
    final curVer = await currentVersion();
    if (curVer.isNotEmpty && compare(info.version, curVer) <= 0) {
      throw StateError('更新包版本 ${info.version} 不高于当前 $curVer，已阻止安装');
    }
    final errors = <String>[];
    Object? lastErr;
    for (final url in urls) {
      final stagingDir = Directory(
        '${upd.path}/parts_${DateTime.now().microsecondsSinceEpoch}',
      );
      try {
        var total = await _contentLength(url);
        if (total <= 0) total = info.size;
        if (total <= 0) {
          errors.add('$url 无法获知大小');
          continue;
        }
        await stagingDir.create(recursive: true);
        final tmpOut = File('${stagingDir.path}/merged.tmp');
        final sw = Stopwatch()..start();
        var got = 0;

        void reportChunk(int len) {
          got += len;
          onProgress?.call((got / total).clamp(0.0, 1.0));
          final ms = sw.elapsedMilliseconds;
          if (onSpeed != null && ms > 600) {
            onSpeed(got * 1000 / ms, got, total);
          }
        }

        // 并发数：GitHub 单连接有每连接限速，段数越多总带宽越高；分片直写磁盘避免 500MB+ 内存峰值
        final n = total > 40 * 1024 * 1024 ? 12 : 8;
        final seg = (total / n).ceil();
        final partFiles = <File>[];
        try {
          await Future.wait([
            for (var i = 0; i < n; i++)
              () async {
                final start = i * seg;
                final end = ((i + 1) * seg - 1).clamp(0, total - 1);
                if (start > end) return;
                final part = File('${stagingDir.path}/part_$i.tmp');
                partFiles.add(part);
                await _fetchRangeToFile(url, start, end, part, reportChunk);
              }(),
          ]);
          partFiles.sort((a, b) {
            final ai = int.tryParse(RegExp(r'part_(\d+)\.tmp$').firstMatch(a.path)?.group(1) ?? '') ?? 0;
            final bi = int.tryParse(RegExp(r'part_(\d+)\.tmp$').firstMatch(b.path)?.group(1) ?? '') ?? 0;
            return ai.compareTo(bi);
          });
          final sink = tmpOut.openWrite();
          try {
            for (final part in partFiles) {
              await sink.addStream(part.openRead());
            }
            await sink.flush();
          } finally {
            await sink.close();
          }
        } on _RangeNotSupportedException {
          // 服务器忽略 Range 返回 200 时，回退为单流直写磁盘（避免 8~12 并发重复拉整包）
          got = 0;
          await _downloadSingleStream(url, tmpOut, reportChunk);
        }

        final actual = await tmpOut.length();
        if (actual != total) {
          errors.add('$url 大小不符 $actual/$total');
          lastErr = '大小不符 $actual/$total';
          continue;
        }
        if (await out.exists()) await out.delete();
        await tmpOut.rename(out.path);
        kLog('[更新] 已下载 ${info.assetName}（${(actual / 1048576).toStringAsFixed(1)}MB）');
        return out;
      } catch (e) {
        errors.add('$url: $e');
        lastErr = e;
      } finally {
        try {
          if (await stagingDir.exists()) await stagingDir.delete(recursive: true);
        } catch (_) {}
      }
    }
    final detail = errors.isNotEmpty ? errors.join('；') : '$lastErr';
    throw StateError('下载失败：$detail');
  }

  static Future<int> _contentLength(String url) async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final req = await c.headUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.userAgentHeader, BangumiApi.userAgent);
      final res = await req.close().timeout(const Duration(seconds: 10));
      await res.drain<void>();
      if (res.statusCode != 200) return -1;
      return res.contentLength;
    } finally {
      c.close(force: true);
    }
  }

  static Future<void> _fetchRangeToFile(
    String url,
    int start,
    int end,
    File target,
    void Function(int addLen) onChunk,
  ) async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await c.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.userAgentHeader, BangumiApi.userAgent);
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
      final res = await req.close().timeout(const Duration(seconds: 20));
      if (res.statusCode == 200) {
        throw const _RangeNotSupportedException();
      }
      if (res.statusCode != 206) {
        throw StateError('HTTP ${res.statusCode}');
      }
      final sink = target.openWrite();
      try {
        await for (final chunk in res) {
          sink.add(chunk);
          onChunk(chunk.length);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
    } finally {
      c.close(force: true);
    }
  }

  static Future<void> _downloadSingleStream(
    String url,
    File target,
    void Function(int addLen) onChunk,
  ) async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await c.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.userAgentHeader, BangumiApi.userAgent);
      final res = await req.close().timeout(const Duration(seconds: 25));
      if (res.statusCode != 200) {
        throw StateError('HTTP ${res.statusCode}');
      }
      final sink = target.openWrite();
      try {
        await for (final chunk in res) {
          sink.add(chunk);
          onChunk(chunk.length);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
    } finally {
      c.close(force: true);
    }
  }

  /// 调起系统安装器
  static Future<void> install(File apk) async {
    try {
      await _ch.invokeMethod('install', {'path': apk.path});
    } on MissingPluginException {
      throw StateError('当前平台不支持应用内安装');
    }
  }
}

class _RangeNotSupportedException implements Exception {
  const _RangeNotSupportedException();
}
