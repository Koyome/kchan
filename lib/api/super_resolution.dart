/// 【v2.2.0】实时超分辨率：Anime4K（与 Kazumi 同款的开源 GLSL 超分模型）
///
/// ## 为什么是 Anime4K 而不是别的
///
/// Kazumi 桌面/安卓端的「超分辨率」就是 Anime4K —— 见其源码
/// `lib/pages/player/controller/player_super_resolution.dart`（三档枚举）
/// 与 `lib/utils/constants.dart` 里的两条 shader 链。
/// Anime4K 由 bloc97 以 MIT 协议开源（https://github.com/bloc97/Anime4K），
/// 是 mpv 生态里唯一「纯 GLSL、零额外运行时、移动端可跑」的实时超分方案。
///
/// ## 实现方式（与 Kazumi 完全一致）
///
/// 1. 着色器以 **资产** 形式随包（`assets/shaders/*.glsl`，共 9 个约 410KB）；
/// 2. 运行时**拷贝一次**到应用支持目录 `.../anime_shaders/`（libmpv 只会从
///    文件系统读 glsl，不能从 APK 资产里读）；
/// 3. 通过 mpv 属性 `glsl-shaders` 生效：
///      `change-list glsl-shaders set <a.glsl:b.glsl>`  → 开
///      `change-list glsl-shaders clr`                   → 关
///
/// ## 为什么它不会影响缓存 / 播放
///
/// - 着色器只作用于**渲染阶段**（`vo=gpu` 的 fragment shader）；
/// - 我们的缓存是「本地 HTTP 代理 + 分片落盘」，在**读取阶段**，
///   与渲染完全无关 —— 开关超分不会让已缓存的分片失效、也不会重新下载；
/// - 关闭只是清空 shader 列表，播放器实例不重建、不 seek。
///
/// 唯一代价是 GPU 负载：质量档（VL 模型）在低端机会掉帧，所以界面上要提示。
library;

import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:path_provider/path_provider.dart';

import 'diag_log.dart' show kLog;

/// 超分档位（与 Kazumi 的三档一一对应，便于用户对照）
enum SuperResolutionMode {
  off(0, '关闭', '不启用超分'),
  efficiency(1, '效率档', 'Anime4K 轻量链：省电、发热低、画质明显提升'),
  quality(2, '质量档', 'Anime4K 完整链：画质最好，发热与耗电更高'),
  lightweight(3, '轻量档', '保留 Anime4K 画面修复与放大，减少渲染内存');

  const SuperResolutionMode(this.storageValue, this.label, this.desc);

  /// 持久化用（不要用 index，枚举顺序变了会串档）
  final int storageValue;

  /// 界面显示名
  final String label;

  /// 界面副标题
  final String desc;

  static SuperResolutionMode fromStorage(int v) => SuperResolutionMode.values
      .firstWhere((m) => m.storageValue == v, orElse: () => SuperResolutionMode.off);

  SuperResolutionMode get iosFallback => switch (this) {
    SuperResolutionMode.quality => SuperResolutionMode.efficiency,
    SuperResolutionMode.efficiency => SuperResolutionMode.lightweight,
    _ => SuperResolutionMode.off,
  };
}

/// 着色器清单：与 Kazumi `constants.dart` 的 `mpvAnime4KShaders*` 逐条一致
/// （顺序也不能改：Anime4K 的链是「预处理 → 修复 → 放大」，顺序错了就花屏）
class Anime4KShaders {
  /// 质量档（Kazumi `mpvAnime4KShaders`）
  static const List<String> quality = [
    'Anime4K_Clamp_Highlights.glsl',
    'Anime4K_Restore_CNN_VL.glsl',
    'Anime4K_Upscale_CNN_x2_VL.glsl',
    'Anime4K_AutoDownscalePre_x2.glsl',
    'Anime4K_AutoDownscalePre_x4.glsl',
    'Anime4K_Upscale_CNN_x2_M.glsl',
  ];

  /// 效率档（Kazumi `mpvAnime4KShadersLite`）
  static const List<String> efficiency = [
    'Anime4K_Clamp_Highlights.glsl',
    'Anime4K_Restore_CNN_M.glsl',
    'Anime4K_Restore_CNN_S.glsl',
    'Anime4K_Upscale_CNN_x2_M.glsl',
    'Anime4K_AutoDownscalePre_x2.glsl',
    'Anime4K_AutoDownscalePre_x4.glsl',
    'Anime4K_Upscale_CNN_x2_S.glsl',
  ];

  static const List<String> lightweight = [
    'Anime4K_Clamp_Highlights.glsl',
    'Anime4K_Restore_CNN_S.glsl',
    'Anime4K_Upscale_CNN_x2_S.glsl',
  ];

  static List<String> of(SuperResolutionMode mode, {bool ios = false}) => switch (mode) {
        SuperResolutionMode.off => const [],
        SuperResolutionMode.efficiency when ios => const [
          'Anime4K_Clamp_Highlights.glsl',
          'Anime4K_Restore_CNN_S.glsl',
          'Anime4K_Upscale_CNN_x2_M.glsl',
        ],
        SuperResolutionMode.efficiency => efficiency,
        SuperResolutionMode.quality => quality,
        SuperResolutionMode.lightweight => lightweight,
      };
}

/// 着色器落地与下发
class SuperResolution {
  static bool get supported =>
      Platform.isAndroid || Platform.isIOS || Platform.isWindows;

  static Directory? _dir;
  static Directory? _shaderCacheDir;
  static bool _extracting = false;
  static Future<void>? _preparing;
  static Future<void> _applyChain = Future<void>.value();
  static int _applySeq = 0;

  /// Persistent directory for libmpv's compiled GPU shader cache so toggling
  /// Anime4K modes reuses precompiled binaries instead of stalling playback.
  static String? get shaderCachePath => _shaderCacheDir?.path;

  /// Fast, idempotent lookup of the persistent GPU shader cache directory so
  /// the very first playback session uses the same persistent cache as later
  /// launches (iOS purges `Directory.systemTemp` across restarts).
  static Future<String?> ensureShaderCachePath() async {
    final existing = _shaderCacheDir;
    if (existing != null) return existing.path;
    try {
      final base = await getApplicationSupportDirectory()
          .timeout(const Duration(milliseconds: 400));
      final cacheDir = Directory('${base.path}/mpv_shader_cache');
      if (!await cacheDir.exists()) {
        await cacheDir.create(recursive: true);
      }
      _shaderCacheDir = cacheDir;
      return cacheDir.path;
    } catch (_) {
      return null;
    }
  }

  /// 把资产里的 glsl 拷到应用支持目录（幂等，只拷一次；已存在则跳过）
  static Future<void> ensureReady() {
    if (_dir != null) return Future.value();
    return _preparing ??= _extract();
  }

  static Future<void> _extract() async {
    if (_extracting) return;
    _extracting = true;
    try {
      final base = await getApplicationSupportDirectory();
      final cacheDir = Directory('${base.path}/mpv_shader_cache');
      if (!await cacheDir.exists()) {
        await cacheDir.create(recursive: true);
      }
      _shaderCacheDir = cacheDir;
      final dir = Directory('${base.path}/anime_shaders');
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      var copied = 0;
      final all = {...Anime4KShaders.quality, ...Anime4KShaders.efficiency};
      for (final name in all) {
        final f = File('${dir.path}/$name');
        if (await f.exists() && (await f.length()) > 512) continue;
        final data = await rootBundle.load('assets/shaders/$name');
        await f.writeAsBytes(data.buffer.asUint8List(), flush: true);
        copied++;
      }
      // 【v2.2.0 · 渲染完整性】逐个复核文件是否真的落盘。
      // 少一个文件时 libmpv 会**静默**跳过整条链 —— 表现为「开了超分但画面没变化」，
      // 用户根本无从判断。所以这里宁可把超分标成不可用，也不能假装成功。
      final missing = <String>[];
      for (final name in all) {
        final f = File('${dir.path}/$name');
        if (!await f.exists() || (await f.length()) < 512) missing.add(name);
      }
      if (missing.isNotEmpty) {
        kLog('[超分] 着色器缺失 ${missing.length} 个，超分不可用: ${missing.join(",")}');
        _dir = null;
        return;
      }
      _dir = dir;
      kLog('[超分] 着色器就绪：${dir.path}（共 ${all.length} 个，本次新拷 $copied 个）');
    } catch (e) {
      kLog('[超分] 着色器准备失败（超分将不可用，不影响播放）: $e');
      _dir = null;
    } finally {
      _extracting = false;
      _preparing = null;
    }
  }

  /// 是否已就绪（UI 用来判断要不要显示「不可用」）
  static bool get ready => _dir != null;

  /// mpv 当前实际挂着的着色器数量（-1 = 读不到）
  static Future<int> effectiveCount(dynamic platform) async {
    try {
      final v = await platform.getProperty('glsl-shaders');
      if (v == null) return -1;
      final s = v.toString().trim();
      if (s.isEmpty) return 0;
      // 【实测】media_kit 的 getProperty 把字符串列表读回来时是**逗号分隔**的
      // （真机日志：`/…/A.glsl,/…/B.glsl,…`），不是 mpv 命令行里的 `:`。
      // 之前只按 `:` 切 → 永远只数到 1 个，误判成「没生效」。
      // 这里把三种可能的分隔符都认上。
      final parts = s
          .split(Platform.isWindows ? RegExp(r'[,;]') : RegExp(r'[,;:]'))
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      return parts.length;
    } catch (_) {
      return -1;
    }
  }

  /// 下发到 mpv。返回是否成功（失败绝不能让播放受影响）。
  ///
  /// 串行排队并用单调序号淘汰过期的并发切换，防止旧调用覆盖新档位。
  /// [platform] 传 media_kit 的 `NativePlayer`（`player.platform`）。
  static Future<bool> apply(dynamic platform, SuperResolutionMode mode) {
    if (!supported) return Future.value(false);
    final seq = ++_applySeq;
    final run = _applyChain.catchError((_) {}).then((_) async {
      if (seq != _applySeq) return false;
      return _applySerial(platform, mode, seq);
    });
    _applyChain = run.then((_) {}, onError: (_) {});
    return run;
  }

  static Future<bool> _applySerial(
    dynamic platform,
    SuperResolutionMode mode,
    int seq,
  ) async {
    try {
      if (mode == SuperResolutionMode.off) {
        await platform.setProperty('glsl-shaders', '');
        // Android & iOS both initialize on copy-mode hwdec so toggling SR
        // never tears down MediaCodec/VideoToolbox or waits for a keyframe.
        kLog('[超分] 已关闭');
        return true;
      }
      await ensureReady();
      if (seq != _applySeq) return false;
      final dir = _dir;
      if (dir == null) return false;
      // 【v2.3.5】Android 与 iOS 均在播放器初始化时即采用 copy 模式硬解
      // （mediacodec-copy / videotoolbox-copy），切换超分档位只改
      // `glsl-shaders`，绝不运行时重切 hwdec（避免重建解码器黑屏/卡顿）。
      final sep = Platform.isWindows ? ';' : ':';
      final shaders = Anime4KShaders.of(mode, ios: Platform.isIOS);
      final paths = shaders
          .map((n) => '${dir.path}/$n')
          .join(sep);
      // 【关键】必须用 setProperty 而不是 change-list：
      // change-list 的 value 是**单个**列表项，传 "a:b:c" 会被当成一个
      // 不存在的路径（日志实测：下发 7 个 → mpv 实际生效 1 个 = 完全没效果）。
      await platform.setProperty('glsl-shaders', paths);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      if (seq != _applySeq) return false;
      // 读回校验：确认 mpv 真的收下了这条链（顺便把原始值打出来，便于定位）
      final count = await effectiveCount(platform);
      if (seq != _applySeq) return false;
      kLog('[超分] 已启用「${mode.label}」：下发 ${shaders.length} 个，'
          'mpv 实际生效 ${count < 0 ? "未知" : count} 个');
      if (count == 0) {
        // 收下了却没生效：把状态退回关闭，避免 UI 显示「质量档」其实没效果
        try {
          await platform.setProperty('glsl-shaders', '');
        } catch (_) {}
        return false;
      }
      return true;
    } catch (e) {
      kLog('[超分] 下发失败（忽略，不影响播放）: $e');
      return false;
    }
  }
}
