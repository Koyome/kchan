/// 投屏状态机（UI 只跟这一个对象打交道）
///
/// ## 状态
///
/// ```
/// idle ──discover()──▶ discovering ──▶ idle(有设备列表)
///                              └──connect()──▶ connecting ──▶ casting
/// casting ──中断/报错──▶ error ──reconnect()──▶ connecting ──▶ casting
/// casting ──disconnect()──▶ idle
/// ```
///
/// ## 稳定性约定（对应「不能影响电视端连续播放」）
///
/// · 手机端只做「控制」与「拉状态」，**绝不周期性 seek**；
/// · 状态轮询失败 3 次才判定掉线（单次 UDP/TCP 抖动不打扰用户）；
/// · 掉线后保留设备与播放地址，`reconnect()` 可一键恢复；
/// · `disconnect()` 会停止手机上跑的局域网中转服务，释放端口。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../diag_log.dart' show kLog;
import 'cast_media_server.dart';
import 'dlna_control.dart';
import 'dlna_device.dart';
import 'dlna_discovery.dart';

enum CastPhase { idle, discovering, connecting, casting, error }

class CastService extends ChangeNotifier {
  static CastService instance = CastService();

  CastService({
    Future<List<DlnaDevice>> Function(Duration timeout)? discovery,
    DlnaTransport? transport,
    CastMediaServer? mediaServer,
    Duration pollInterval = const Duration(seconds: 2),
    bool autoPoll = true,
  })  : _discovery = discovery,
        _transport = transport ?? HttpDlnaTransport(),
        _media = mediaServer ?? CastMediaServer.instance,
        _pollInterval = pollInterval,
        _autoPoll = autoPoll;

  final Future<List<DlnaDevice>> Function(Duration timeout)? _discovery;
  final DlnaTransport _transport;
  final CastMediaServer _media;
  int _operation = 0;

  final Duration _pollInterval;
  final bool _autoPoll;

  CastPhase _phase = CastPhase.idle;
  List<DlnaDevice> _devices = const [];
  DlnaDevice? _device;
  String _error = '';
  String _title = '';
  bool _playing = false;
  int _positionSec = 0;
  int _durationSec = 0;
  int _pollFails = 0;
  String _lastSourceUrl = '';
  Map<String, String> _lastHeaders = const {};
  bool _lastIsHls = false;
  Timer? _poll;

  CastPhase get phase => _phase;
  List<DlnaDevice> get devices => _devices;
  DlnaDevice? get device => _device;
  String get error => _error;
  String get title => _title;
  bool get playing => _playing;
  int get positionSec => _positionSec;
  int get durationSec => _durationSec;
  bool get isCasting => _phase == CastPhase.casting;
  bool get hasDevice => _device != null;
  String get mediaBaseUrl => _media.baseUrl;

  void _set(CastPhase p, {String? error}) {
    _phase = p;
    if (error != null) _error = error;
    notifyListeners();
  }

  /// 搜索设备
  Future<void> discover({Duration timeout = const Duration(seconds: 4)}) async {
    if (_phase == CastPhase.discovering) return;
    _set(CastPhase.discovering, error: '');
    try {
      final search = _discovery;
      final list = search != null
          ? await search(timeout)
          : await DlnaDiscovery(transport: _transport).search(timeout: timeout);
      _devices = list;
      _set(list.isEmpty ? CastPhase.idle : CastPhase.idle,
          error: list.isEmpty ? '没找到可投屏的设备（确认电视和手机在同一 Wi-Fi）' : '');
    } catch (e) {
      _set(CastPhase.idle, error: '搜索失败：$e');
    }
  }

  /// 连接（只是拿到控制器，不开始播放）
  Future<bool> connect(DlnaDevice d) async {
    final operation = ++_operation;
    _device = d;
    _set(CastPhase.connecting, error: '');
    try {
      final c = DlnaController(d, transport: _transport);
      // 用一次 GetTransportInfo 确认真的能控制（比只看 XML 可靠）
      await c.transportState();
      if (operation != _operation) return false;
      _set(CastPhase.casting);
      kLog('[投屏] 已连接 ${d.name}（${d.host}）');
      _startPoll();
      return true;
    } catch (e) {
      if (operation != _operation) return false;
      _set(CastPhase.error, error: '连接电视失败：${_friendly(e)}');
      return false;
    }
  }

  /// 把地址投到电视并开始播放
  ///
  /// [localRelay] 为 true 时先起局域网中转（需要 Referer/UA 的源必须走这条），
  /// 否则直接用原地址。
  Future<bool> startCast({
    required String url,
    Map<String, String> headers = const {},
    required bool isHls,
    required String title,
    bool localRelay = true,
  }) async {
    final d = _device;
    if (d == null) {
      _set(_phase, error: '还没连接电视');
      return false;
    }
    final operation = ++_operation;
    bool current() => operation == _operation && identical(d, _device);
    _lastSourceUrl = url;
    _lastHeaders = headers;
    _lastIsHls = isHls;
    _title = title;
    _playing = false;
    _poll?.cancel();
    _set(CastPhase.connecting, error: '');

    Future<String?> relay() async {
      final address = await _media.prepare(url: url, headers: headers, isHls: isHls);
      if (!current()) return null;
      if (address == null) kLog('[投屏] 中转不可用：${_media.lastError}');
      return address;
    }

    Future<bool> send(String address) async {
      final c = DlnaController(d, transport: _transport);
      final didl = buildDidl(
          url: address, title: title,
          mime: isHls ? 'application/vnd.apple.mpegurl' : 'video/mp4');
      await c.setUri(address, didl: didl);
      if (!current()) return false;
      await c.play();
      if (!current()) return false;
      _playing = true;
      _positionSec = 0;
      _durationSec = 0;
      _set(CastPhase.casting);
      _startPoll();
      return true;
    }

    try {
      // Only a direct MP4 rejected by the receiver gets a relay retry.
      final direct = localRelay && !isHls && await _canDirectPlay(url);
      if (!current()) return false;
      if (localRelay && !direct) {
        final address = await relay();
        if (!current()) return false;
        if (address != null) return await send(address);
        if (isHls && _media.filterBlocked) {
          _set(CastPhase.error, error: _media.lastError);
          return false;
        }
      } else if (_media.running) {
        await _media.stop();
        if (!current()) return false;
      }
      try {
        return await send(url);
      } catch (_) {
        if (!current() || !direct) rethrow;
        final address = await relay();
        if (!current()) return false;
        if (address == null) rethrow;
        return await send(address);
      }
    } catch (e) {
      if (current()) _set(CastPhase.error, error: '投放失败：${_friendly(e)}');
      return false;
    }
  }

  Future<void> play() async {
    final d = _device;
    if (d == null) return;
    try {
      await DlnaController(d, transport: _transport).play();
      _playing = true;
      _set(CastPhase.casting, error: '');
    } catch (e) {
      _set(_phase, error: '播放失败：${_friendly(e)}');
    }
  }

  Future<void> pause() async {
    final d = _device;
    if (d == null) return;
    try {
      await DlnaController(d, transport: _transport).pause();
      _playing = false;
      _set(CastPhase.casting, error: '');
    } catch (e) {
      _set(_phase, error: '暂停失败：${_friendly(e)}');
    }
  }

  Future<void> stopPlayback() async {
    final d = _device;
    if (d == null) return;
    try {
      await DlnaController(d, transport: _transport).stop();
      _playing = false;
      _set(CastPhase.casting);
    } catch (e) {
      _set(_phase, error: '停止失败：${_friendly(e)}');
    }
  }

  Future<void> seek(int seconds) async {
    final d = _device;
    if (d == null) return;
    try {
      await DlnaController(d, transport: _transport).seek(seconds);
      _positionSec = seconds;
      notifyListeners();
    } catch (e) {
      _set(_phase, error: '拖动失败：${_friendly(e)}');
    }
  }

  Future<void> setVolume(int percent) async {
    final d = _device;
    if (d == null) return;
    try {
      await DlnaController(d, transport: _transport).setVolume(percent);
    } catch (_) {}
  }

  /// 断开：停止中转、停轮询、清设备（但保留最近一次播放参数，便于重连）
  Future<void> disconnect({bool stopOnDevice = true}) async {
    final operation = ++_operation;
    _poll?.cancel();
    _poll = null;
    final d = _device;
    if (d != null && stopOnDevice) {
      try {
        await DlnaController(d, transport: _transport)
            .stop()
            .timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
    if (operation != _operation) return;
    await _media.stop();
    if (operation != _operation) return;
    _device = null;
    _playing = false;
    _positionSec = 0;
    _durationSec = 0;
    _set(CastPhase.idle, error: '');
    kLog('[投屏] 已断开');
  }

  /// 掉线后重连并恢复播放
  Future<bool> reconnect() async {
    final d = _device;
    if (d == null) return false;
    final ok = await connect(d);
    if (!ok) return false;
    if (_lastSourceUrl.isEmpty) return true;
    return startCast(
      url: _lastSourceUrl,
      headers: _lastHeaders,
      isHls: _lastIsHls,
      title: _title,
      localRelay: true,
    );
  }

  // ───────────────────────── 轮询 ─────────────────────────

  void _startPoll() {
    if (!_autoPoll) return;
    _poll?.cancel();
    _pollFails = 0;
    final operation = _operation;
    _poll = Timer.periodic(_pollInterval, (_) async {
      final d = _device;
      if (d == null || _phase != CastPhase.casting) return;
      try {
        final info = await DlnaController(d, transport: _transport).info();
        if (operation != _operation) return;
        _pollFails = 0;
        _positionSec = info.positionSec;
        _durationSec = info.durationSec;
        _playing = info.state.toUpperCase().contains('PLAYING');
        if (_error.isNotEmpty) _error = '';
        notifyListeners();
      } catch (e) {
        if (operation != _operation) return;
        _pollFails++;
        // 单次失败不打扰（UDP/TCP 抖动很常见），连续 3 次才判掉线
        if (_pollFails >= 3) {
          _poll?.cancel();
          _poll = null;
          _playing = false;
          _set(CastPhase.error, error: '与电视的连接中断，可点击「重连」恢复');
        }
      }
    });
  }

  /// 探测源站是否允许「裸请求」（不带 Referer/自定义 UA）取流。
  ///
  /// 允许 → 电视直连，速度最快；不允许 → 走中转补请求头。
  Future<bool> _canDirectPlay(String url) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 4)
      ..autoUncompress = false;
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.userAgentHeader,
          'Mozilla/5.0 (Linux; Android 9) AppleWebKit/537.36');
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-2047');
      final resp = await req.close().timeout(const Duration(seconds: 6));
      final code = resp.statusCode;
      if (code != 200 && code != 206) return false;
      final type = resp.headers.contentType?.mimeType.toLowerCase() ?? '';
      if (resp.contentLength == 0 || type.startsWith('text/') ||
          type.contains('json') || type.contains('mpegurl')) return false;
      // This client is dedicated to the probe. Close it in finally as soon
      // as media headers arrive, even when the server ignored Range.
      return true;
    } catch (e) {
      kLog('[投屏] 直连探测失败（将走中转）: $e');
      return false;
    } finally {
      client.close(force: true);
    }
  }

  static String _friendly(Object e) {
    final s = e.toString().replaceFirst('DlnaException: ', '');
    if (s.contains('SocketException') || s.contains('网络')) {
      return '网络不通（电视可能已关机/换了 Wi-Fi）';
    }
    if (s.contains('HTTP 5')) return '电视拒绝了请求（可能是格式不支持）';
    if (s.contains('TimeoutException')) return '电视响应超时';
    return s.length > 90 ? '${s.substring(0, 90)}…' : s;
  }

  @override
  void dispose() {
    _operation++;
    _poll?.cancel();
    super.dispose();
  }
}
