/// 播放监测日志（排查「广告从哪插进来」专用）
///
/// ## 为什么要单独一份文件
///
/// logcat 会被系统环形缓冲冲掉，用户看一集动画（20+ 分钟）根本留不住；
/// 而且用户不方便抓 logcat。这里直接写**应用外部私有目录**：
///
/// ```
/// /storage/emulated/0/Android/data/me.koyome.kchan/files/kchan_ad_trace.log
/// ```
///
/// 电脑上一条命令就能取回来：
///
/// ```
/// adb pull /sdcard/Android/data/me.koyome.kchan/files/kchan_ad_trace.log
/// ```
///
/// ## 记录什么（只记「能定位广告来源」的信息）
///
/// · `PLAY`  —— 本次播放的源/线路/剧集/直链 host/是否 HLS/请求头键名
/// · `CACHE` —— 是否走本地代理（直连就没法去广告，必须知道）
/// · `PL`    —— 播放器实际拿到的播放列表：分片数、总时长、识别到的广告段、
///             删了多少片/多少秒、内容哈希
/// · `AD_FETCH` / `AD_LIST` —— Android 实际回源及代理输出的结构指纹
/// · `AD_MARK` / `AD_AT` —— 用户看到广告的位置及其对应的分片
/// · `JUMP`  —— 扣除实际采样间隔和倍速后的进度前跳
/// · `SEEK`  —— 用户主动拖动（用来排除误报）
///
/// ## 性能约束
///
/// 内存里攒 1 秒再批量落盘，热路径零 await；文件超过 [maxBytes] 自动轮转一次。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

class PlaybackProbe {
  PlaybackProbe._();

  static const maxBytes = 4 * 1024 * 1024;

  static File? _file;
  static final List<String> _buf = [];
  static Timer? _timer;
  static bool _starting = false;
  static bool _writing = false;
  static String _path = '';

  /// 日志文件绝对路径（未初始化时为空）
  static String get path => _path;

  static bool get tracingAds => Platform.isAndroid && _file != null;

  /// 域名保留用于溯源，路径只记指纹，查询参数和用户信息省略。
  static String origin(String raw) {
    final uri = Uri.tryParse(raw);
    if (uri == null || uri.host.isEmpty) return 'local-or-unknown';
    return '${uri.host}/${hash(uri.path)}';
  }

  static String responseOrigin(String url, HttpClientResponse response) {
    var uri = Uri.tryParse(url);
    for (final redirect in response.redirects) {
      uri = uri?.resolveUri(redirect.location);
    }
    return origin(uri?.toString() ?? '');
  }

  static bool isPositionJump(int deltaMs, int elapsedMs, double speed) {
    if (elapsedMs <= 0 || elapsedMs > 5000) return false;
    return deltaMs < -3000 || deltaMs > elapsedMs * speed + 3500;
  }

  static Future<void> init() async {
    if (_file != null || _starting) return;
    _starting = true;
    try {
      Directory? dir;
      try {
        dir = await getExternalStorageDirectory();
      } catch (_) {}
      dir ??= await getApplicationDocumentsDirectory();
      final name = Platform.isAndroid
          ? 'kchan_ad_trace.log'
          : 'kchan_playback.log';
      final f = File('${dir.path}${Platform.pathSeparator}$name');
      _file = f;
      _path = f.path;
      log(
        'APP',
        'probe start version=2 time=${DateTime.now().toIso8601String()}',
      );
    } catch (_) {
      _file = null;
    } finally {
      _starting = false;
    }
  }

  /// 热路径调用：只入内存队列
  static void log(String tag, String message) {
    if (_file == null) return;
    final now = DateTime.now();
    final ts =
        '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}:'
        '${now.second.toString().padLeft(2, '0')}.'
        '${now.millisecond.toString().padLeft(3, '0')}';
    _buf.add('[$ts] $tag $message');
    _timer ??= Timer(const Duration(seconds: 1), flush);
  }

  static Future<void> flush() async {
    _timer?.cancel();
    _timer = null;
    final f = _file;
    if (f == null || _buf.isEmpty || _writing) return;
    _writing = true;
    final lines = List<String>.of(_buf);
    _buf.clear();
    try {
      final bytes = utf8.encode('${lines.join('\n')}\n');
      if (await f.exists() && await f.length() + bytes.length > maxBytes) {
        final old = File('${f.path}.old');
        if (await old.exists()) await old.delete();
        await f.rename(old.path);
      }
      await f.writeAsBytes(bytes, mode: FileMode.append, flush: true);
    } catch (_) {
    } finally {
      _writing = false;
      if (_buf.isNotEmpty) _timer ??= Timer(const Duration(seconds: 1), flush);
    }
  }

  /// 播放列表内容指纹（用来发现「同一地址两次拉取内容不同」）
  static String hash(String text) {
    var h = 0x811c9dc5;
    for (final c in utf8.encode(text)) {
      h ^= c;
      h = (h * 0x01000193) & 0xFFFFFFFF;
    }
    return h.toRadixString(16).padLeft(8, '0');
  }
}
