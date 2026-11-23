/// 应用内更新（Android）
///
/// ## 为什么需要
///
/// 修 bug、加线路规则，用户不必再手动找安装包 —— App 自己检查版本、
/// 下载、调起系统安装器。
///
/// ## 流程
///
/// 1. `check()`：读 GitHub Release，找**带 .apk 资产**的最新版本，
///    与当前 `versionName` 比较（语义化版本）
/// 2. `download()`：优先走自建反代 `/dl/...`（国内快），失败回落 GitHub 原始地址
/// 3. `install()`：交给 MainActivity 的 FileProvider + ACTION_VIEW，
///    用户点一次系统确认即可（非系统应用无法静默安装）
///
/// 说明：完全静默安装需要系统签名权限，普通 App 做不到；
/// 这里做到的是「用户在 App 内一键完成下载与安装跳转」。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show MethodChannel, MissingPluginException;
import 'package:http/http.dart' as http;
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

  /// 比较 a 与 b（a>b 返回正数）
  static int compare(String a, String b) {
    final pa = a.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    final pb = b.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    for (var i = 0; i < 3; i++) {
      final x = i < pa.length ? pa[i] : 0;
      final y = i < pb.length ? pb[i] : 0;
      if (x != y) return x - y;
    }
    return 0;
  }

  /// 检查是否有新版本。返回 null 表示已是最新或检查失败。
  static Future<UpdateInfo?> check() async {
    final assetVersion = Platform.isWindows
        ? RegExp(r'^Kchan-Windows-v(\d+\.\d+\.\d+)\.zip$', caseSensitive: false)
        : RegExp(r'v?(\d+\.\d+\.\d+)');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 6)
      ..userAgent = BangumiApi.userAgent;
    try {
      final req = await client.getUrl(Uri.parse(
          'https://api.github.com/repos/$_repo/releases?per_page=10'));
      req.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
      final res = await req.close().timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) {
        kLog('[更新] 检查失败 HTTP ${res.statusCode}');
        return null;
      }
      final body = await utf8.decoder.bind(res).join().timeout(const Duration(seconds: 10));
      final list = jsonDecode(body);
      if (list is! List) return null;

      final cur = await currentVersion();
      UpdateInfo? best;
      for (final rel in list) {
        if (rel is! Map) continue;
        final assets = rel['assets'];
        if (assets is! List) continue;
        for (final a in assets) {
          if (a is! Map) continue;
          final name = (a['name'] ?? '').toString();
          if (!Platform.isWindows && !name.toLowerCase().endsWith('.apk')) continue;
          final m = assetVersion.firstMatch(name);
          if (m == null) continue;
          final v = m.group(1)!;
          if (compare(v, cur) <= 0) continue;
          if (best != null && compare(v, best.version) <= 0) continue;
          best = UpdateInfo(
            version: v,
            tag: (rel['tag_name'] ?? '').toString(),
            assetName: name,
            assetUrl: (a['browser_download_url'] ?? '').toString(),
            size: (a['size'] is num) ? (a['size'] as num).toInt() : 0,
          );
        }
      }
      kLog('[更新] 当前 ${cur.isEmpty ? "?" : cur}，最新 ${best?.version ?? "无"}');
      return best;
    } catch (e) {
      kLog('[更新] 检查异常: $e');
      return null;
    } finally {
      client.close(force: true);
    }
  }

  static Future<void> openWindowsPackage(UpdateInfo info) async {
    final uri = Uri.tryParse(info.assetUrl);
    if (!Platform.isWindows ||
        uri == null ||
        uri.scheme != 'https' ||
        uri.host != 'github.com' ||
        !uri.path.startsWith('/$_repo/releases/download/') ||
        !uri.path.endsWith('/${info.assetName}')) {
      throw StateError('Windows 更新包链接无效');
    }
    var url = uri.toString();
    if (kR2Base.isNotEmpty) {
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

  /// 下载 APK 到 cache/updates。优先走自建反代。
  static Future<File> _downloadLegacy(
    UpdateInfo info, {
    void Function(double progress)? onProgress,
  }) async {
    final dir = await getTemporaryDirectory();
    final upd = Directory('${dir.path}/updates');
    if (!await upd.exists()) await upd.create(recursive: true);
    final out = File('${upd.path}/${info.assetName}');

    // 反代地址（与 worker.js 的 /dl/ 路由一致）
    final proxied =
        'https://bgm.kchan.top/dl/$_repo/${info.tag}/${info.assetName}';
    final urls = [proxied, if (info.assetUrl.isNotEmpty) info.assetUrl];
    final errors = <String>[];

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
      ..userAgent = BangumiApi.userAgent;

    final curVer = await currentVersion();
    if (curVer.isNotEmpty && compare(info.version, curVer) <= 0) {
      throw StateError('更新包版本 ${info.version} 不高于当前 $curVer，已阻止安装');
    }
    Object? lastErr;
    for (final u in urls) {
      try {
        final req = await client.getUrl(Uri.parse(u));
        final res = await req.close().timeout(const Duration(seconds: 20));
        if (res.statusCode != 200) {
          lastErr = 'HTTP ${res.statusCode}';
          continue;
        }
        final total = res.contentLength;
        var got = 0;
        final sink = out.openWrite();
        await for (final chunk in res) {
          sink.add(chunk);
          got += chunk.length;
          if (total > 0) onProgress?.call(got / total);
        }
        await sink.flush();
        await sink.close();
        client.close(force: true);
        kLog('[更新] 已下载 ${info.assetName}（${(got / 1024 / 1024).toStringAsFixed(1)}MB）');
        return out;
      } catch (e) {
        errors.add('$e');
        lastErr = e;
      }
    }
    client.close(force: true);
    throw StateError('下载失败：$lastErr');
  }


  /// 【v2.1.12 · 下载提速】直链优先 + 4 连接分段下载
  ///
  /// 旧实现走自建反代单连接：47MB 要 4 分钟。
  /// 现在：
  ///   · **优先 GitHub 直链**（反代适合小请求，大文件反而多一跳）
  ///   · 用 HTTP Range 切成 4 段并发拉，再按顺序拼接
  ///   · onSpeed 回调让 UI 显示实时速度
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

    if (curVer.isNotEmpty && compare(info.version, curVer) <= 0) {
      throw StateError('更新包版本 ${info.version} 不高于当前 $curVer，已阻止安装');
    }
    final errors = <String>[];
    Object? lastErr;
    for (final url in urls) {
      try {
        var total = await _contentLength(url);
        if (total <= 0) total = info.size;
        if (total <= 0) continue;
        // 并发数：GitHub 单连接有每连接限速，段数越多总带宽越高
        final n = info.size > 40 * 1024 * 1024 ? 12 : 8;
        final seg = (total / n).ceil();
        final parts = <int, List<int>>{};
        var got = 0;
        final sw = Stopwatch()..start();

        await Future.wait([
          for (var i = 0; i < n; i++)
            () async {
              final start = i * seg;
              final end = ((i + 1) * seg - 1).clamp(0, total - 1);
              if (start > end) return;
              final bytes = await _fetchRange(url, start, end, (len) {
                got += len;
                onProgress?.call(got / total);
                final ms = sw.elapsedMilliseconds;
                if (onSpeed != null && ms > 600) {
                  onSpeed(got * 1000 / ms, got, total);
                }
              });
              parts[i] = bytes;
            }(),
        ]);

        final sink = out.openWrite();
        for (var i = 0; i < n; i++) {
          sink.add(parts[i] ?? const <int>[]);
        }
        await sink.flush();
        await sink.close();
        final actual = await out.length();
        if (actual != total) {
          errors.add('$url 大小不符 $actual/$total');
          lastErr = '大小不符 $actual/$total';
          continue;
        }
        kLog('[更新] 已下载 ${info.assetName}（${(actual / 1048576).toStringAsFixed(1)}MB）');
        return out;
      } catch (e) {
        errors.add('$e');
        lastErr = e;
      }
    }
    throw StateError('下载失败：$lastErr');
  }

  static Future<int> _contentLength(String url) async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    try {
      final req = await c.headUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.userAgentHeader, BangumiApi.userAgent);
      final res = await req.close().timeout(const Duration(seconds: 10));
      return res.contentLength;
    } finally {
      c.close(force: true);
    }
  }

  static Future<List<int>> _fetchRange(
    String url,
    int start,
    int end,
    void Function(int addLen) onChunk,
  ) async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await c.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.userAgentHeader, BangumiApi.userAgent);
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
      final res = await req.close().timeout(const Duration(seconds: 20));
      if (res.statusCode != 200 && res.statusCode != 206) {
        throw StateError('HTTP ${res.statusCode}');
      }
      final buf = <int>[];
      await for (final chunk in res) {
        buf.addAll(chunk);
        onChunk(chunk.length);
      }
      return buf;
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
