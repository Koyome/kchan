/// 播放器后端抽象：media-kit(libmpv) 为主，video_player(fvp/libmdk) 兜底
///
/// ## 为什么要有这层抽象
///
/// 用户要求换用 media-kit 仓库的播放器。但本项目 Windows 构建链是 MinGW
/// 手搓（无 CMake），media-kit 的原生插件是我们手编的 DLL——万一某台机器
/// 加载失败（缺 DLL / 老显卡 ANGLE 初始化失败），**绝不能让 app 变成「点不开
/// 视频」**。所以：运行时优先尝试 media-kit，失败自动回落到原 video_player+fvp
/// 链路，两条路共用同一套对外接口 [VideoHandle]。
///
/// ## 对齐 media-kit 的优化点（照抄 media-kit 仓库的做法）
///
///  - 硬解默认开启（VideoControllerConfiguration.enableHardwareAcceleration）；
///  - `Video` 控件关闭内置 controls（我们有自己的手势层与控制条）；
///  - HLS 走 libmpv 原生 demux（比 ExoPlayer/mdk 对国内 CDN 的容错更好）；
///  - seekBeforePlay：libmpv 支持起播前 seek（跳过前贴广告不闪广告帧）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File, HttpClient, HttpStatus, Platform;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
// The pinned Android controller has no public switch for its automatic seek.
// ignore: implementation_imports
import 'package:media_kit_video/src/video_controller/android_video_controller/android_video_controller.dart'
    show AndroidVideoController;
import 'package:video_player/video_player.dart';

import 'android_env.dart';
import 'buffering_stabilizer.dart';
import 'diag_log.dart' show kLog;
import 'super_resolution.dart';

/// media-kit 是否初始化成功（main.dart 里调 [initPlayerBackend] 后生效）
bool mediaKitReady = false;

void initPlayerBackend() {
  try {
    MediaKit.ensureInitialized();
    mediaKitReady = true;
    kLog('[播放器] media-kit(libmpv) 初始化成功');
  } catch (e) {
    mediaKitReady = false;
    kLog('[播放器] media-kit 初始化失败，回落 fvp: $e');
  }
}

/// 统一的播放器句柄。player_page 只认它，不关心底层是 libmpv 还是 mdk。
abstract class VideoHandle implements Listenable {
  bool get initialized;
  bool get hasVideoOutput;
  bool get hasError;
  String? get errorText;
  bool get isPlaying;
  bool get isBuffering;
  bool get isCompleted;
  Duration get position;
  Duration get duration;
  double get speed;

  /// 宽高（未知为 0）
  int get width;
  int get height;
  double get aspectRatio => (width > 0 && height > 0) ? width / height : 16 / 9;

  Widget videoWidget({required BoxFit fit});

  Future<void> play();
  Future<void> pause();
  Future<void> seekTo(Duration d);
  Future<void> setSpeed(double v);
  void setVolume(double v);

  /// 【v2.1.9 · 解码器稳定性】视频输出是否仍在出帧。
  ///
  /// 返回 `null` = 该后端不支持探测（调用方跳过判断，绝不误判）。
  ///
  /// 实测症状：**看久了突然黑屏，但有声音、进度也在走，退出全屏又恢复** ——
  /// 这是视频输出链路（D3D 交换链 / 纹理）掉了，而音频与解复用仍正常。
  /// 探测手段是 mpv 的 `estimated-vf-fps`：输出健康时是实际帧率，
  /// **输出掉链时是 0**。用它才能客观区分「真黑屏」与「画面本来就是黑的」。
  Future<double?> videoOutputFps();

  /// 【v2.1.16 · 进度条缓存层】当前播放器**已缓存、可直接 seek** 的时间区间。
  ///
  /// 数据来自 mpv 的 `demuxer-cache-state.seekable-ranges`：
  ///   - 网络流播过/预读过的部分都在里面；
  ///   - 拖动进度条时，落在区间内的是「秒跳」，区间外才要重新缓冲。
  ///
  /// 后端不支持时返回空列表（UI 就只画「已播放」那一层，绝不误报）。
  Future<List<({Duration start, Duration end})>> bufferedRanges();

  /// 尝试在不重建播放器的前提下**刷新视频输出**（促其重新协商输出表面）。
  /// 返回是否成功。
  Future<bool> refreshVideoOutput();

  /// 【v2.2.0】实时超分（Anime4K）。返回是否真正生效。
  ///
  /// 只影响渲染阶段 —— 不重建播放器、不 seek、不动缓存，
  /// 所以开关它绝不会让已有缓存失效或打断播放。
  bool get supportsSuperResolution;

  Future<bool> setSuperResolution(SuperResolutionMode mode);

  Future<void> dispose();

  static String _asciiSafeUrl(String url) {
    if (!url.startsWith('http')) return url;
    if (!url.codeUnits.any((c) => c > 0x7E || c <= 0x20)) return url;
    return Uri.tryParse(url)?.toString() ?? url;
  }

  /// 创建并完成初始化（失败抛异常，调用方决定是否回落）
  static Future<VideoHandle> network(
    String url, {
    Map<String, String> headers = const {},
    bool preferAvPlayer = false,
    bool preferNativeMp4 = false,
    bool diskCachedHls = false,
    bool requireMediaKit = false,
    bool requireNative = false,
    bool startPaused = false,
    bool preferCopyHwdec = false,
    String? firstVideoSegment,
  }) async {
    url = _asciiSafeUrl(url);
    // 【诊断】`KCHAN_FORCE_FVP=1` 强制走 fvp 后端。
    // 用途：区分「渲染管线问题」与「某个后端的问题」——
    // 实测 Windows 上出现「控制条正常但视频区透明/全黑」，
    // 需要确定是 media-kit 这条链路还是 Flutter 纹理层的问题。
    // 【v2.1.12 · 真机实测】Android 上优先用 fvp（ExoPlayer/Media3）。
    //
    // iQOO Z9 Turbo+（MTK, Android 14）实测：同一个 CDN 地址，
    // 我们的 HttpClient 预检能过，但 libmpv 报 Failed to open（它的
    // HTTP/TLS 栈打不开），表现为有声音没画面。
    // ExoPlayer 是 Android 原生播放器，对这些 CDN 兼容性更好。
    // 仍可用 KCHAN_FORCE_MEDIAKIT=1 强制回 media-kit 做对照。
    // 【v2.1.12】恢复「mpv 优先」：只有 mpv 才有磁盘缓存与断线重连
    // （Kazumi 的缓存机制就建立在 libmpv 上）。mpv 打不开的 CDN
    // 会在 `_init` 里 5 秒内判定失败，自动回落 fvp，不会卡住用户。
    final forceFvp = !requireMediaKit && Platform.environment['KCHAN_FORCE_FVP'] == '1';
    Future<VideoHandle> openNative(Duration timeout) async {
      final handle = FvpHandle(url, headers);
      try {
        await handle._init().timeout(timeout);
      } catch (_) {
        unawaited(handle.dispose().catchError((Object error) {
          kLog('[播放器] 释放启动失败的后端：$error');
        }));
        rethrow;
      }
      kLog('[播放器] 使用 video_player(${Platform.isIOS ? 'AVPlayer' : 'fvp'}) 后端');
      return handle;
    }

    if (requireNative) return openNative(const Duration(seconds: 8));

    Object? nativeFailure;
    if (Platform.isIOS && preferNativeMp4 && !preferAvPlayer &&
        !forceFvp && !requireMediaKit && mediaKitReady) {
      try {
        return await openNative(const Duration(seconds: 8));
      } catch (error) {
        nativeFailure = error;
        kLog('[播放器] AVPlayer 直链启动失败，尝试 media-kit');
      }
    }

    if (forceFvp) {
      kLog('[播放器] KCHAN_FORCE_FVP=1 → 强制使用 fvp 后端');
    } else if (mediaKitReady && !(Platform.isIOS && preferAvPlayer)) {
      final handle = MediaKitHandle(
        url,
        headers,
        diskCachedHls: diskCachedHls,
        preferCopyHwdec: preferCopyHwdec,
      );
      try {
        await handle._init(firstVideoSegment: firstVideoSegment, startPaused: startPaused);
        kLog('[播放器] 使用 media-kit(libmpv) 后端');
        return handle;
      } catch (error) {
        try {
          await handle.dispose().timeout(const Duration(seconds: 6));
        } catch (_) {}
        if (requireMediaKit || nativeFailure != null) rethrow;
        kLog('[播放器] media-kit 起播失败，回落 fvp: $error');
      }
    }
    if (requireMediaKit) throw StateError('mpv 当前不可用');
    if (Platform.isIOS || Platform.isAndroid || Platform.isWindows) {
      return openNative(const Duration(seconds: 15));
    }
    final f = FvpHandle(url, headers);
    await f._init();
    return f;
  }
}

// ───────────────────────── media-kit(libmpv) 实现 ─────────────────────────

class MediaKitHandle extends ChangeNotifier implements VideoHandle {
  /// 【v2.1.12】零拷贝失败标记：一旦某台机型零拷贝不出帧，全局回退 copy
  static bool zeroCopyFailed = false;

  /// 由播放页在「零拷贝 12 秒未出帧」时调用，之后所有播放器用 copy
  static void markZeroCopyFailed() {
    if (!zeroCopyFailed) {
      zeroCopyFailed = true;
      kLog('[播放器] 零拷贝解码未出帧 → 全局回退 mediacodec-copy');
    }
  }

  MediaKitHandle(
    this._url,
    this._headers, {
    bool diskCachedHls = false,
    this.preferCopyHwdec = false,
  }) : _bufferBytes = playerBufferBytesFor(diskCachedHls: diskCachedHls);
  final int _bufferBytes;
  final bool preferCopyHwdec;

  final String _url;
  final Map<String, String> _headers;

  bool get _isAndroid => !kIsWeb && Platform.isAndroid;

  late final Player _player;
  late final VideoController _vc;
  AndroidVideoController? _androidOutput;
  bool _disposed = false;
  final DateTime _createdAt = DateTime.now();
  DateTime? _firstVideoAt;

  bool _initialized = false;
  bool _firstVideoOutput = false;
  bool _hasError = false;
  String? _errorText;
  bool _playing = false;
  bool _rawBuffering = false;
  bool _completed = false;
  bool _notifying = false;
  late final BufferingStabilizer _bufferingStabilizer = BufferingStabilizer(
    onChanged: () {
      if (!_disposed && !_notifying) notifyListeners();
    },
  );
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  double _rate = 1.0;
  int _width = 0;
  int _height = 0;

  void _syncBuffering() {
    _notifying = true;
    try {
      _bufferingStabilizer.update(
        rawBuffering: _rawBuffering,
        playing: _playing,
        completed: _completed,
        position: _position,
      );
    } finally {
      _notifying = false;
    }
  }

  @override
  bool get initialized => _initialized;
  @override
  bool get hasVideoOutput => _firstVideoOutput && width > 0 && height > 0;
  @override
  bool get hasError => _hasError;
  @override
  String? get errorText => _errorText;
  @override
  bool get isPlaying => _playing;
  @override
  bool get isBuffering => _bufferingStabilizer.isBuffering;
  @override
  bool get isCompleted => _completed;
  @override
  Duration get position => _position;
  @override
  Duration get duration => _duration;
  @override
  double get speed => _rate;
  @override
  int get width => _width;
  @override
  int get height => _height;
  @override
  double get aspectRatio =>
      (_width > 0 && _height > 0) ? _width / _height : 16 / 9;

  Future<void> _bindAndroidSurfaceWithoutSeeking(String? firstVideoSegment) async {
    // VideoController schedules its platform setup on the next Flutter frame.
    WidgetsBinding.instance.ensureVisualUpdate();
    final output = await _vc.platform.future;
    if (output is! AndroidVideoController || _disposed) return;
    _androidOutput = output;
    output.wid.removeListener(output.widListener);

    Future<void> bind() => output.lock.synchronized(() async {
          if (_disposed) return;
          final window = output.wid.value ?? 0;
          final size = output.rect.value;
          final width = size?.width.toInt() ?? 1;
          final height = size?.height.toInt() ?? 1;
          final renderer = output.configuration.vo!;
          // Clear the old renderer before replacing the native window.
          await output.setProperty('vo', 'null');
          if (_disposed) return;
          await output.setProperties({
            'android-surface-size': '${width}x$height',
            'wid': window.toString(),
            'vo': window == 0 ? 'null' : renderer,
            if (renderer == 'mediacodec_embed')
              'vid': window == 0 ? 'no' : 'auto',
          });
        });

    void onWindowChanged() {
      unawaited(bind().catchError((Object error) {
        if (!_disposed) kLog('[播放器] Android 画面重新绑定失败: $error');
      }));
    }

    output.wid.addListener(onWindowChanged);
    _player.platform?.release.add(() async {
      output.wid.removeListener(onWindowChanged);
    });
    if ((output.wid.value ?? 0) != 0) await bind();
    if (firstVideoSegment != null) {
      await _prepareAndroidSurface(output, firstVideoSegment);
    }
  }

  Future<void> _prepareAndroidSurface(
    AndroidVideoController output,
    String firstVideoSegment,
  ) async {
    try {
      const metadata = MethodChannel('me.koyome.kchan/video_metadata');
      final sample = await _readFirstSegmentSample(firstVideoSegment);
      if (_disposed || sample.isEmpty) return;
      final dimensions = await metadata
          .invokeListMethod<int>('size', sample)
          .timeout(const Duration(seconds: 5));
      if (_disposed || dimensions == null || dimensions.length != 2) return;
      final width = dimensions[0];
      final height = dimensions[1];
      if (width <= 0 || height <= 0) return;

      final ready = Completer<void>();
      void checkWindow() {
        final rect = output.rect.value;
        if ((output.wid.value ?? 0) != 0 &&
            rect?.width == width &&
            rect?.height == height &&
            !ready.isCompleted) {
          ready.complete();
        }
      }

      output.wid.addListener(checkWindow);
      try {
        const video = MethodChannel('com.alexmercerind/media_kit_video');
        await video.invokeMethod<void>('VideoOutputManager.SetSurfaceSize', {
          'handle': (await _player.handle).toString(),
          'width': width.toString(),
          'height': height.toString(),
        });
        checkWindow();
        await ready.future.timeout(const Duration(seconds: 2));
        // The window callback scheduled the renderer bind on this same lock.
        await output.lock.synchronized(() {});
        kLog('[播放器] Android HLS 解码前已绑定画面 ${width}x$height');
      } finally {
        output.wid.removeListener(checkWindow);
      }
    } catch (error) {
      if (!_disposed) kLog('[播放器] Android HLS 画面预绑定失败: $error');
    }
  }

  Future<Uint8List> _readFirstSegmentSample(String localUrl) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
    const maxSampleBytes = 512 * 1024;
    try {
      final request = await client.getUrl(Uri.parse(localUrl));
      final response = await request.close().timeout(const Duration(seconds: 5));
      if (response.statusCode != HttpStatus.ok) return Uint8List(0);
      final sample = BytesBuilder(copy: false);
      // Finish the transfer so the relay can commit the first segment to cache.
      await response.forEach((chunk) {
        final remaining = maxSampleBytes - sample.length;
        if (remaining == 0) return;
        sample.add(chunk.length <= remaining ? chunk : chunk.sublist(0, remaining));
      }).timeout(const Duration(seconds: 5));
      return sample.takeBytes();
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _init({String? firstVideoSegment, bool startPaused = false}) async {
    // ═══════════════════════════════════════════════════════════════════
    //  【v1.9.4 · 逐项对齐 Kazumi 的安卓播放优化】
    //
    //  本节每一个参数都取自 Kazumi 官方源码
    //  （`lib/pages/player/controller/player_playback_controller.dart`
    //    + `lib/services/player/playback_cache_policy.dart`），
    //  不是拍脑袋调参。用户反馈「手机端还是很卡」，这几项是主因：
    //
    //   1. **渲染器 `vo`**：Kazumi 在 Android 14(SDK 34) 及以上用
    //      `gpu-next`（基于 Vulkan，着色器/缩放性能更好），更低版本用 `gpu`
    //      （OpenGL，避开老机型 Vulkan 支持不佳导致的黑屏）。
    //      旧代码**根本没设 vo** → 走 media-kit 默认值，不是最优。
    //   2. **`hwdec: 'mediacodec'`**：显式指定 MediaCodec 硬件解码器。
    //      旧代码只开 `enableHardwareAcceleration: true`，
    //      没有把解码器钉到 mediacodec 上。
    //   3. **`enableAndroidSurfaceProducer: false`**：Kazumi 明确关掉它
    //      （SurfaceProducer 路径在部分机型上与 hwdec 组合会掉帧）。
    //   4. **缓存大小按网络类型自适应**：Kazumi 的 PlaybackCachePolicy 是
    //      「计费网络 2MB / 其它 1500MB」，并通过
    //      `demuxer-max-bytes` + `demuxer-max-back-bytes` 两个属性设置。
    //      旧代码写死 32MB —— 移动数据下偏大（费流量、低端机吃内存），
    //      Wi-Fi 下又偏小（拖动要重新缓冲）。
    //   5. **音频输出 `ao`**：Kazumi 在 Android 上显式用 `audiotrack`
    //      （不用默认的 opensles），音频延迟更低、更省电。
    //   6. **`af=scaletempo2=max-speed=8`**：倍速播放用 scaletempo2，
    //      2x 以上不变调、不掉帧（默认没有这个滤镜）。
    // ═══════════════════════════════════════════════════════════════════
    kLog('[播放器] ${describeAndroidEnv(bufferBytes: _bufferBytes)}');

    _player = Player(
      configuration: PlayerConfiguration(
        // Kazumi 的 CachePolicy：计费网络 2MB，其余 1500MB
        bufferSize: _bufferBytes,
        osc: false,
      ),
    );
    _vc = VideoController(
      _player,
      configuration: VideoControllerConfiguration(
        // ═══════════════════════════════════════════════════════════════
        // 【v1.9.7 · 修「视频区不显示画面」】
        //
        // v1.9.4 为了对齐 Kazumi 的安卓优化，我给 `vo` 无条件传了
        // `androidVideoRenderer`（桌面上返回 'gpu'）。
        // **这是错的**：media_kit 在桌面（Windows/macOS/Linux）的 `vo` 默认是
        // `libmpv`，只有 Android 才是 `gpu`。
        // 桌面上强行设 `vo=gpu` 会导致**视频纹理不再上屏** ——
        // 实测表现就是「控制条/进度条都正常、时间也在走，但画面区是透明的
        // （能透出桌面）」。这正是用户反馈的「完全没显示视频」。
        //
        // 修法：`vo` 只在 Android 上设置，桌面保持 media_kit 默认（libmpv）；
        // `hwdec` 同理（桌面默认 `auto` 才对）。
        // ═══════════════════════════════════════════════════════════════
        vo: _isAndroid ? androidVideoRenderer : null,
        enableHardwareAcceleration: true,
        // 【v2.3.5 · 无缝超分】Android 与 iOS 统一初始化为 copy 模式硬解
        // （mediacodec-copy / videotoolbox-copy）：既避免 MTK 等机型零拷贝黑屏，
        // 也让开关/切换 Anime4K 超分时无需重建 MediaCodec 解码器、不再卡顿黑屏。
        hwdec: _isAndroid
            ? 'mediacodec-copy'
            : (Platform.isIOS ? 'videotoolbox-copy' : 'auto'),
        // ═══════════════════════════════════════════════════════════════
        // 【v2.1.12 · 修「只有声音、画面出不来」（对齐 Kazumi 源码）】
        //
        // media_kit 默认 `true`：等拿到**视频参数**之后才把 surface 贴上去。
        // 部分 Android 机型/码流上这个时序拿不到参数 —— 于是 surface 永远
        // 不贴，mpv 有音频输出、没有视频输出，界面就一直是黑屏/转圈。
        //
        // Kazumi 在 Android 上显式设为 `false`（见其
        // player_playback_controller.dart 的 VideoControllerConfiguration）。
        // ═══════════════════════════════════════════════════════════════
        androidAttachSurfaceAfterVideoParameters: _isAndroid ? false : null,
      ),
    );
    if (_isAndroid || Platform.isIOS) {
      unawaited(_vc.waitUntilFirstFrameRendered.then<void>((_) {
        if (_disposed) return;
        _firstVideoOutput = true;
      }, onError: (Object error) {
        if (!_disposed) kLog('[播放器] 视频输出未就绪：$error');
      }));
    }

    if (_isAndroid) {
      await _bindAndroidSurfaceWithoutSeeking(firstVideoSegment);
    }
    // Set seek/cache/shader-cache options before the demuxer opens the stream
    // on every platform (iOS previously left this unawaited, racing open()).
    await _applyMpvTuning();
    // 【v2.1.16 诊断】起播后打一行媒体信息：
    //   seekable=no 基本就是「mp4 的 moov 在末尾 / 源站不支持 Range」，
    //   表现为画面几十秒出不来（音频先到）。
    unawaited(_logMediaInfoOnce());

    Duration? errorPosition;
    final subs = [
      _player.stream.playing.listen((v) {
        if (_disposed) return;
        _playing = v;
        // 【v2.1.11】已经在播放 = 流可用（音频起来就说明解复用/解码通了）
        if (v && !_initialized) _initialized = true;
        _syncBuffering();
        notifyListeners();
      }),
      _player.stream.completed.listen((v) {
        if (_disposed) return;
        _completed = v;
        _syncBuffering();
        notifyListeners();
      }),
      _player.stream.position.listen((v) {
        if (_disposed) return;
        _position = v;
        _syncBuffering();
        final anchor = errorPosition;
        if (_hasError && anchor != null && _playing && !isBuffering &&
            _width > 0 && _height > 0 &&
            ((anchor == Duration.zero && v > Duration.zero) ||
             (v - anchor >= const Duration(milliseconds: 300) &&
              v - anchor < const Duration(seconds: 3)))) {
          // mpv can keep decoding after a transient stream error.
          _hasError = false;
          _errorText = null;
          errorPosition = null;
        }
        // 【v2.1.11】位置动起来 = 流已经真的在解了。
        // 有些直播/HLS 流永远给不出 duration，用位置兜住「已就绪」。
        if (!_initialized && v > Duration.zero) _initialized = true;
        notifyListeners();
      }),
      _player.stream.duration.listen((v) {
        if (_disposed) return;
        // 每个实例只播放一个媒体。换缓冲区时的零值不能抹掉已知时长。
        if (v > Duration.zero) _duration = v;
        if (!_initialized && v > Duration.zero) _initialized = true;
        notifyListeners();
      }),
      _player.stream.buffering.listen((v) {
        if (_disposed) return;
        _rawBuffering = v;
        _syncBuffering();
        notifyListeners();
      }),
      _player.stream.rate.listen((v) {
        if (_disposed) return;
        _rate = v;
        notifyListeners();
      }),
      _player.stream.width.listen((v) {
        if (_disposed) return;
        _width = v ?? 0;
        // 【v2.1.11】拿到视频尺寸 = 视频轨已就位
        if (!_initialized && _width > 0) _initialized = true;
        // 【v2.1.16 诊断】第一帧尺寸到达的耗时 —— 区分「起播慢」和「解码慢」
        if (_width > 0 && _firstVideoAt == null) {
          _firstVideoAt = DateTime.now();
          kLog('[播放器] 视频轨就绪 ${_firstVideoAt!.difference(_createdAt).inMilliseconds}ms '
              '(${_width}x$_height)');
        }
        notifyListeners();
      }),
      _player.stream.height.listen((v) {
        if (_disposed) return;
        _height = v ?? 0;
        notifyListeners();
      }),
      _player.stream.error.listen((v) {
        if (_disposed) return;
        if (v.isNotEmpty) {
          _hasError = true;
          errorPosition = _position;
          _errorText = v;
          notifyListeners();
        }
      }),
    ];
    _subs.addAll(subs);

    // ═══════════════════════════════════════════════════════════════════
    // 【v2.1.12 · 修「只有声音、画面卡在解析中」】
    //
    // 旧代码在这里 `await open()`（最多 20 秒）再等 3 秒就绪信号，
    // **之后才返回控制器**。但 mpv 在 open 期间就开始出声了：
    // 于是用户先听到声音，而播放页拿到的 `_controller` 还是 null，
    // 视频控件根本没挂上去。
    //
    // Android 上这条链更致命：mpv 必须**先有 surface**（由 `Video` 控件
    // 提供）才肯输出视频帧 —— 没表面就永远没有 `initialized`，
    // 界面就一直停在转圈/解析中。
    //
    // 现在：创建完 Player / VideoController 就立刻返回，open() 后台跑；
    // 就绪与否由 `initialized`（duration / 尺寸 / playing / position 任一）
    // 告知 UI。open 真失败会通过 error 流设 `_hasError`，仍走跨源切换。
    // ═══════════════════════════════════════════════════════════════════
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    final background = Platform.isIOS && (lifecycle == AppLifecycleState.paused ||
        lifecycle == AppLifecycleState.hidden || lifecycle == AppLifecycleState.detached);
    final openFuture = _player
        .open(Media(_url, httpHeaders: _headers),
            play: !startPaused && !background && !_isAndroid && !Platform.isWindows)
        .timeout(const Duration(seconds: 20));

    if (_isAndroid) {
      // 【仅 Android】open 放后台，控制器立刻返回。
      // 否则 mpv 已经开始出声、而 UI 还拿不到控制器，
      // Android 上就永远没有 surface → 只有声音没画面。
      unawaited(openFuture.catchError((Object e) {
        if (_disposed) return;
        _hasError = true;
        _errorText = '打开媒体失败：$e';
        notifyListeners();
        kLog('[播放器] open 失败：$e');
      }));
    } else {
      // On iOS and desktop the backend can initialize without an Android surface.
      await openFuture;
      final deadline = DateTime.now().add(
        Duration(seconds: (Platform.isWindows || Platform.isIOS) ? 8 : 3),
      );
      while (!_initialized && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        if (_hasError) throw StateError(_errorText ?? 'media-kit 打开失败');
      }
      if ((Platform.isIOS || Platform.isWindows) && (!_initialized || _hasError)) {
        throw StateError(_errorText ?? 'media-kit 未就绪');
      }
    }
  }

  /// 【v2.1.16】起播后（最多等 20 秒）打一行 mpv 媒体信息，排障用。
  Future<void> _logMediaInfoOnce() async {
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (DateTime.now().isBefore(deadline) && !_initialized && !_hasError) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    if (_disposed) return;
    try {
      final pf = _player.platform as dynamic;
      Future<String> p(String k) async {
        try {
          final v = await pf.getProperty(k);
          return v?.toString() ?? '-';
        } catch (_) {
          return '-';
        }
      }
      final seekable = await p('seekable');
      final size = await p('file-size');
      final vcodec = await p('video-codec');
      final acodec = await p('audio-codec');
      final hwdec = await p('hwdec-current');
      final w = await p('width');
      final h = await p('height');
      kLog('[播放器] 媒体信息 seekable=$seekable size=$size '
          'vcodec=$vcodec acodec=$acodec hwdec=$hwdec ${w}x$h');
    } catch (_) {}
  }

  final List<dynamic> _subs = [];

  /// 通过 `NativePlayer.setProperty` 设置 Kazumi 用到的 mpv 原生属性。
  ///
  /// 为什么要单独做这一步：`PlayerConfiguration` / `VideoControllerConfiguration`
  /// 只覆盖了一部分 mpv 选项，Kazumi 另外直接设了这些属性
  /// （见其 `player_playback_controller.dart`）：
  ///   - `demuxer-max-bytes` / `demuxer-max-back-bytes`：前后向缓存字节数
  ///   - `ao=audiotrack`（仅 Android）：音频输出后端
  ///   - `af=scaletempo2=max-speed=8`：倍速不变调
  ///   - `volume-max=100`（仅 Android）
  ///
  /// 失败不影响播放（老版本 media-kit 可能没有 `platform`），所以整体 try/catch。
  Future<void> _applyMpvTuning() async {
    try {
      // 等播放器实例就绪再设属性，否则属性会被初始化过程覆盖
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      dynamic pp;
      while (DateTime.now().isBefore(deadline)) {
        try {
          pp = _player.platform;
          if (pp != null) break;
        } catch (_) {}
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
      if (pp == null) return;

      final size = _bufferBytes.toString();
      Future<void> set(String k, String v) async {
        try {
          await pp.setProperty(k, v);
        } catch (_) {}
      }

      // 【v2.1.12 · 对齐 Kazumi】网络流的解复用缓存落盘。
      // 手机内存紧张时纯内存缓存会顶到上限，表现为「播一会儿就卡住」；
      // 落盘后 64MB 前向缓存才真正用得上。
      if (_isAndroid) {
        try {
          await set('demuxer-cache-dir', Directory.systemTemp.path);
        } catch (_) {}
      }

      // Persist compiled GLSL binaries (Anime4K) so toggling super-resolution
      // reuses cached GPU shaders instead of recompiling and stalling playback.
      try {
        final shaderCache = await SuperResolution.ensureShaderCachePath() ??
            '${Directory.systemTemp.path}/kchan_mpv_shader_cache';
        final cacheDir = Directory(shaderCache);
        if (!await cacheDir.exists()) {
          await cacheDir.create(recursive: true);
        }
        await set('gpu-shader-cache', 'yes');
        await set('gpu-shader-cache-dir', cacheDir.path);
      } catch (_) {}

      // ═══════════════════════════════════════════════════════════════
      // 【v2.1.12 · 对齐 Kazumi 的缓存与断线重连】
      //
      // 用户现象：「视频放着放着就转圈」= 缓冲用完、网络抖动时没有重连。
      // Kazumi 的 PlaybackCachePolicy 做的是：
      //   · 打开 cache、且缓存落盘（内存不够时不会顶到上限）
      //   · demuxer 前后向缓存给足（我们 64MB / 24MB）
      //   · 断线自动重连（stream-lavf-o=reconnect…）
      // 这套只有 libmpv 有；ExoPlayer（fvp）没有等价开关 ——
      // 所以内核顺序改回「mpv 优先，失败才 fvp」。
      // ═══════════════════════════════════════════════════════════════
      await set('cache', 'yes');
      await set('demuxer-max-bytes', size);
      await set('demuxer-max-back-bytes', playerBackBufferBytes.toString());
      // 起播不等待填满（cache-pause-initial=no），同时在后台积极预读至字节上限。
      await set('demuxer-readahead-secs', '20');
      await set('cache-secs', '180');
      await set('cache-pause-initial', 'no');
      // 【v2.1.16】缓冲恢复的等待从 2s 降到 1s：拖动/倍速抖动后更快出声，
      // 避免「缓冲中 → 音频停 → 再恢复」造成的音画错位感。
      await set('cache-pause-wait', '1');
      await set('demuxer-cache-wait', 'no');
      // seek 后复用已缓存的解复用数据（回退/小范围拖动几乎零等待）
      await set('demuxer-seekable-cache', 'yes');
      // 拖动进度条更跟手（HLS 也能 seek）
      await set('force-seekable', 'yes');
      // 【v2.1.16】精确 seek 时允许丢帧追赶：拖到目标点后立刻出画面，
      // 而不是先解码一整段再显示（这是「拖动后卡两秒」的常见原因）。
      await set('hr-seek-framedrop', 'yes');
      // 音频缓冲压短：seek 后音频能更快恢复（默认 0.2 反而在慢设备上抖）
      await set('audio-buffer', '0.3');
      // 断流时补静音，避免「视频在走、音频卡住」的音画不同步
      await set('audio-stream-silence', 'yes');
      await set('network-timeout', '60');
      // 断线重连：HLS/直链都适用，抖动时自己续上而不是卡死
      // 【v2.1.16 · 修「mp4 起播 50 秒黑屏」】
      // 很多资源站的 mp4 是「moov 在文件末尾」（没有 faststart）。ffmpeg 追随
      // 302 时会把这个连接判定成**不可 seek**，于是只能从头顺序读到结尾才
      // 拿到 moov —— 268MB 的片子正好 50 秒。`seekable=1` 是 ffmpeg http
      // 协议自带的开关（-1=自动/0=否/1=是），强制按可 Range 跳转处理，
      // mpv 就能「跳到尾部读 moov → 跳回开头解首帧」。
      await set('stream-lavf-o',
          'reconnect=1,reconnect_on_network_error=1,reconnect_streamed=1,'
          'reconnect_on_http_error=429,500,502,503,504,'
          'reconnect_delay_max=10,seekable=1');
      if (_isAndroid || Platform.isIOS) {
        // 部分 CDN 的证书链 ffmpeg 不认，会直接 Failed to open；
        // Kazumi 在移动端同样是宽松校验（只为拉流，不做敏感传输）。
        await set('tls-verify', 'no');
        // 关闭磁盘缓存：移动端闪存写入反而拖慢起播与 seek，内存缓存已足够。
        await set('cache-on-disk', 'no');
        // 渲染跟不上时丢视频帧，优先保证播放连续（避免音画一起卡）
        await set('framedrop', 'vo');
      }
      // 【v2.1.12 · 修 2 倍速卡顿】
      // scaletempo2 音质好但 CPU 重；2 倍速下音频重采样会和视频解码抢 CPU，
      // 表现就是「一卡一卡」。手机端换轻量的 scaletempo。
      await set('af', (_isAndroid || Platform.isIOS) ? 'scaletempo' : 'scaletempo2=max-speed=8');
      // 【v2.1.16】倍速不变调（部分机型默认关）——开着才能保证 2x 声音不尖
      await set('audio-pitch-correction', 'yes');
      await set('vd-lavc-threads', '0');
      await set('demuxer-thread', 'yes');
      if (_isAndroid) {
        await set('vd-lavc-dr', 'no'); // 直读与零拷贝解码冲突会掉帧
        // 显式指定 Android GPU 上下文，避免部分 MTK 机型走软合成
        await set('gpu-context', 'android');
        await set('gpu-api', 'opengl');
        await set('interpolation', 'no');
        await set('tscale', 'no');
      }
      if (_isAndroid) {
        await set('ao', 'audiotrack');
        await set('volume-max', '100');
      }
      kLog('[播放器] mpv 调优已应用：前向=${_bufferBytes ~/ (1024 * 1024)}MB '
          '后向=${playerBackBufferBytes ~/ (1024 * 1024)}MB'
          '${_isAndroid ? " ao=audiotrack" : ""} '
          'af=${(_isAndroid || Platform.isIOS) ? "scaletempo" : "scaletempo2"}');
    } catch (e) {
      kLog('[播放器] mpv 调优跳过（不影响播放）: $e');
    }
  }

  @override
  Widget videoWidget({required BoxFit fit}) {
    return Video(
      controller: _vc,
      fit: fit,
      controls: NoVideoControls, // 我们有自己的手势层和控制条
      // PlayerPage owns mobile lifecycle transitions and user pause intent.
      pauseUponEnteringBackgroundMode: !(Platform.isAndroid || Platform.isIOS),
    );
  }

  @override
  Future<void> play() {
    _bufferingStabilizer.notePlay();
    return _player.play();
  }
  @override
  Future<void> pause() {
    _bufferingStabilizer.notePause();
    return _player.pause();
  }
  @override
  Future<void> seekTo(Duration d) {
    _bufferingStabilizer.noteSeek(d);
    final output = _androidOutput;
    if (output == null) return _player.seek(d);
    return output.lock.synchronized(() async {
      if (!_disposed) await _player.seek(d);
    });
  }
  @override
  Future<void> setSpeed(double v) => _player.setRate(v);
  @override
  void setVolume(double v) {
    _player.setVolume(v * 100);
  }

  /// 读 mpv 的 `estimated-vf-fps`：视频输出是否还在出帧。
  ///
  /// - 正常播放：返回实际帧率（约 23.98 / 24 / 25 / 30 / 60）
  /// - **输出掉链（黑屏但有声音）**：返回 0
  /// - 暂停 / 无视频轨 / 读不到：返回 null（调用方据此不判黑屏）
  @override
  Future<double?> videoOutputFps() async {
    try {
      final pf = _player.platform;
      // media_kit 的 NativePlayer 暴露 getProperty（1.2.6 起为 public）
      final raw = await (pf as dynamic).getProperty('estimated-vf-fps');
      if (raw == null) return null;
      // 可能是 "23.976" 或 "23.976f"（mpv 的 format 后缀），去掉非数字尾巴
      final s = raw.toString().replaceAll(RegExp(r'[^0-9.\-]'), '');
      if (s.isEmpty) return null;
      return double.tryParse(s);
    } catch (_) {
      return null; // 不支持探测 → 不判黑屏
    }
  }

  Future<int?> videoDroppedFrames() async {
    try {
      final raw = await (_player.platform as dynamic).getProperty('frame-drop-count');
      return int.tryParse(raw?.toString().trim() ?? '');
    } catch (_) {
      return null;
    }
  }

  /// 【v2.1.16】读 mpv 的 `demuxer-cache-state.seekable-ranges`。
  ///
  /// mpv 对复杂属性（node map）可能返回：
  ///   - 已经解码成 Map/List 的结构；或
  ///   - 一段 JSON 文本（`{"seekable-ranges":[{"start":0,"end":12.3}]}`）；或
  ///   - 老版本 mpv 的格式化文本。
  /// 这里统一 `toString()` 后用正则抓 `{start,end}` 对，三种形态都能吃。
  @override
  Future<List<({Duration start, Duration end})>> bufferedRanges() async {
    if (_disposed) return const [];
    try {
      final pf = _player.platform as dynamic;
      final raw = await pf.getProperty('demuxer-cache-state');
      if (raw == null) return const [];
      final s = raw is String ? raw : jsonEncode(raw);
      if (!s.contains('seekable-ranges')) return const [];
      final re = RegExp(
        r'''start"?\s*:\s*([0-9]+(?:\.[0-9]+)?)\s*,\s*"?end"?\s*:\s*([0-9]+(?:\.[0-9]+)?)''',
      );
      final out = <({Duration start, Duration end})>[];
      for (final m in re.allMatches(s)) {
        final a = double.tryParse(m.group(1) ?? '');
        final b = double.tryParse(m.group(2) ?? '');
        if (a == null || b == null || b <= a) continue;
        out.add((
          start: Duration(milliseconds: (a * 1000).round()),
          end: Duration(milliseconds: (b * 1000).round()),
        ));
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// 尝试刷新视频输出（不重建播放器）。
  ///
  /// 步骤刻意做得「温和」，避免打断播放：
  ///   1. 记录当前位置与 `vo` 值；
  ///   2. 重新下发同一个 `vo`（强制 mpv 重新协商输出表面）；
  ///   3. 回退 2 秒再跳回原位 —— 给渲染管线一次完整重绘机会。
  /// 任何一步失败都返回 false，由调用方决定是否升级处理。
  @override
  Future<bool> refreshVideoOutput() async {
    try {
      final pf = _player.platform as dynamic;
      final pos = _position;
      // ① 重新下发 vo（沿用当前配置，等价于让输出重新初始化）
      try {
        // 桌面保持 media_kit 默认（libmpv）；Android 用自适应值。
        // 传 null 会报错，所以桌面上改用 libmpv 这个明确值。
        await pf.setProperty('vo', _isAndroid ? androidVideoRenderer : 'libmpv');
      } catch (_) {}
      // ② 极短回退再跳回：促使解码器吐出新的一帧
      if (pos > const Duration(seconds: 3)) {
        await _player.seek(pos - const Duration(seconds: 2));
        await Future<void>.delayed(const Duration(milliseconds: 120));
        await _player.seek(pos);
      }
      kLog('[播放器] 已尝试刷新视频输出（vo 重下发 + 回退重绘）');
      return true;
    } catch (e) {
      kLog('[播放器] 刷新视频输出失败: $e');
      return false;
    }
  }

  // ── v2.2.0 · 实时超分（Anime4K）/ 画面亮度 ──────────────────────────

  @override
  bool get supportsSuperResolution => SuperResolution.supported;

  @override
  Future<bool> setSuperResolution(SuperResolutionMode mode) async {
    if (_disposed || !supportsSuperResolution) return false;
    try {
      return await SuperResolution.apply(_player.platform, mode);
    } catch (e) {
      kLog('[超分] 下发异常（忽略，不影响播放）: $e');
      return false;
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _bufferingStabilizer.dispose();
    // 先立刻解绑所有流订阅，避免 pause/dispose 期间仍有回调触发 notifyListeners
    final subs = List<dynamic>.of(_subs);
    _subs.clear();
    for (final s in subs) {
      try {
        await s.cancel();
      } catch (_) {}
    }
    // 先暂停并静音，防止 libmpv 异步销毁线程期间继续吐声
    try {
      await _player.pause();
    } catch (_) {}
    try {
      await _player.setVolume(0);
    } catch (_) {}
    try {
      await _player.dispose();
    } catch (_) {}
    kLog('[播放器] 已释放 media-kit 实例（已先解绑并静音）');
    super.dispose();
  }
}

// ───────────────────────── video_player(fvp) 兜底实现 ─────────────────────────

class FvpHandle extends ChangeNotifier implements VideoHandle {
  FvpHandle(this._url, this._headers);

  /// 幂等释放标记（见 dispose 注释）
  bool _disposed = false;
  bool _notifying = false;

  final String _url;
  final Map<String, String> _headers;

  late final VideoPlayerController _c;
  late final BufferingStabilizer _bufferingStabilizer = BufferingStabilizer(
    onChanged: () {
      if (!_disposed && !_notifying) notifyListeners();
    },
  );

  void _onNativeChanged() {
    if (_disposed) return;
    _notifying = true;
    try {
      final v = _c.value;
      _bufferingStabilizer.update(
        rawBuffering: v.isBuffering,
        playing: v.isPlaying,
        completed: v.isCompleted,
        position: v.position,
      );
    } finally {
      _notifying = false;
    }
    notifyListeners();
  }

  @override
  bool get initialized => _c.value.isInitialized;
  @override
  bool get hasVideoOutput => initialized && width > 0 && height > 0;
  @override
  bool get hasError => _c.value.hasError;
  @override
  String? get errorText => _c.value.errorDescription;
  @override
  bool get isPlaying => _c.value.isPlaying;
  @override
  bool get isBuffering => _bufferingStabilizer.isBuffering;
  @override
  bool get isCompleted => _c.value.isCompleted;
  @override
  Duration get position => _c.value.position;
  @override
  Duration get duration => _c.value.duration;
  @override
  double get speed => _c.value.playbackSpeed;
  @override
  int get width => _c.value.size.width.round();
  @override
  int get height => _c.value.size.height.round();
  @override
  double get aspectRatio {
    final ar = _c.value.aspectRatio;
    return ar > 0 ? ar : 16 / 9;
  }

  Future<void> _init() async {
    final uri = Uri.parse(_url);
    // Opt out of video_player's second, independent lifecycle observer.
    final options = Platform.isAndroid || Platform.isIOS
        ? VideoPlayerOptions(allowBackgroundPlayback: true)
        : null;
    _c = (Platform.isIOS || Platform.isWindows) && uri.scheme == 'file'
        ? VideoPlayerController.file(File.fromUri(uri), videoPlayerOptions: options)
        : VideoPlayerController.networkUrl(uri, httpHeaders: _headers, videoPlayerOptions: options);
    _c.addListener(_onNativeChanged);
    await _c.initialize();
    if (_disposed) return;
    // 【v2.1.12 · 真机实测】fvp 有可能在初始化后就开始出声，
    // 而我们的界面此时还停在「解析中」—— 用户先听到声音、后看到画面。
    // 这里强制先停住，等界面切到播放态后由 UI 调 play()。
    if (_c.value.isPlaying) {
      try {
        await _c.pause();
      } catch (_) {}
    }
    if (_c.value.position > Duration.zero) {
      try {
        await _c.seekTo(Duration.zero);
      } catch (_) {}
    }
    kLog('[播放器] video_player 已就绪');
  }

  @override
  Widget videoWidget({required BoxFit fit}) {
    final sz = _c.value.size;
    final w = sz.width > 0 ? sz.width : 16.0;
    final h = sz.height > 0 ? sz.height : 9.0;
    return FittedBox(
      fit: fit,
      clipBehavior: Clip.hardEdge,
      child: SizedBox(width: w, height: h, child: VideoPlayer(_c)),
    );
  }

  @override
  Future<void> play() {
    _bufferingStabilizer.notePlay();
    return _c.play();
  }
  @override
  Future<void> pause() {
    _bufferingStabilizer.notePause();
    return _c.pause();
  }
  @override
  Future<void> seekTo(Duration d) {
    _bufferingStabilizer.noteSeek(d);
    return _c.seekTo(d);
  }
  @override
  Future<void> setSpeed(double v) => _c.setPlaybackSpeed(v);
  @override
  void setVolume(double v) => _c.setVolume(v);

  /// video_player(fvp) 没有等价的「输出是否出帧」探针，
  /// 返回 null 让调用方跳过黑屏判断（宁可漏判，也不误判后乱刷新）。
  @override
  Future<double?> videoOutputFps() async => null;

  /// fvp 不暴露分片缓存区间 → 返回空（进度条只画「已播放」层，不误报）。
  @override
  Future<List<({Duration start, Duration end})>> bufferedRanges() async =>
      Platform.isIOS
          ? _c.value.buffered.map((range) => (start: range.start, end: range.end)).toList()
          : const [];

  /// 该后端能做的最轻刷新：重新 seek 到当前位置，触发一次重新渲染。
  @override
  Future<bool> refreshVideoOutput() async {
    try {
      // video_player 的 position 是 Future<Duration?>；取不到就退化为 0
      final pos = (await _c.position) ?? Duration.zero;
      await _c.seekTo(pos);
      kLog('[播放器] 已尝试刷新视频输出（fvp 重定位重绘）');
      return true;
    } catch (e) {
      kLog('[播放器] 刷新视频输出失败(fvp): $e');
      return false;
    }
  }

  /// The native renderer does not expose the shader pipeline used by Anime4K.
  @override
  bool get supportsSuperResolution => false;

  @override
  Future<bool> setSuperResolution(SuperResolutionMode mode) async => false;

  @override
  Future<void> dispose() async {
    // 【v1.9.9】加幂等保护：换线路时可能被重复调用（_resetForSwitch + dispose），
    // 重复释放 video_player 控制器会抛异常并可能残留一个还在播的实例。
    if (_disposed) return;
    _disposed = true;
    _bufferingStabilizer.dispose();
    try {
      // 先暂停并静音，确保音频立刻停（同 media-kit 那条路径的原因）
      await _c.pause();
    } catch (_) {}
    try {
      await _c.setVolume(0);
    } catch (_) {}
    _c.removeListener(_onNativeChanged);
    try {
      await _c.dispose();
    } catch (_) {}
    kLog('[播放器] 已释放 fvp 实例（已先暂停并静音）');
    super.dispose();
  }
}
