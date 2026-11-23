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
import 'dart:convert';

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
  String? _relayedUrl;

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
    _device = d;
    _set(CastPhase.connecting, error: '');
    try {
      final c = DlnaController(d, transport: _transport);
      // 用一次 GetTransportInfo 确认真的能控制（比只看 XML 可靠）
      await c.transportState();
      _set(CastPhase.casting);
      kLog('[投屏] 已连接 ${d.name}（${d.host}）');
      _startPoll();
      return true;
    } catch (e) {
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
    _lastSourceUrl = url;
    _lastHeaders = headers;
    _lastIsHls = isHls;
    _relayedUrl = null;
    _title = title;
    _set(CastPhase.connecting, error: '');

    var playUrl = url;
    if (localRelay) {
      // 【v2.2.0 · 提速】先问一句：源站能不能让电视**直连**？
      //
      // 走中转时每个字节都是「互联网 → 手机 → 电视」，手机 Wi-Fi 同时
      // 收和发，带宽直接减半；直连则电视自己从 CDN 拉，手机完全不参与。
      // 实测这是 DM84 / moonic 起播慢的主要原因之一。
      // 只有「必须带 Referer/UA 才给」的源才退回中转。
      // 【去广告优先】HLS 一律走中转：直连时电视拿到的是源站播放列表，
      // 我们没法剔除注入广告（用户实测投屏会插广告）。中转会先物理删除广告分片
      // 再交给电视，代价是多一跳，但换来「电视端也没有广告」。
      // mp4 没有播放列表可改，仍然直连优先。
      if (!isHls && await _canDirectPlay(url, isHls)) {
        kLog('[投屏] mp4 直连，电视直接拉流: $url');
      } else {
        await _switchToRelay();
      }
    }

    if (_relayedUrl != null) playUrl = _relayedUrl!;
    var usingRelay = playUrl != url;

    Future<bool> send() async {
      final c = DlnaController(d, transport: _transport);
      final didl = buildDidl(
          url: playUrl,
          title: title,
          mime: isHls ? 'application/vnd.apple.mpegurl' : 'video/mp4');
      await c.setUri(playUrl, didl: didl);
      await c.play();
      return true;
    }

    try {
      await send();
      _playing = true;
      _positionSec = 0;
      _set(CastPhase.casting);
      _startPoll();
      kLog('[投屏] 已开始投放：$title');
      return true;
    } catch (e) {
      // 直连失败（多半是防盗链/UA 限制）→ 自动切中转再试一次
      if (localRelay && !usingRelay) {
        kLog('[投屏] 直连投放失败，自动改走中转重试: $e');
        await _switchToRelay();
        usingRelay = playUrl != url;
        if (usingRelay) {
          try {
            await send();
            _playing = true;
            _positionSec = 0;
            _set(CastPhase.casting);
            _startPoll();
            kLog('[投屏] 改走中转后投放成功：$title');
            return true;
          } catch (e2) {
            _set(CastPhase.error, error: '投放失败：${_friendly(e2)}');
            return false;
          }
        }
      }
      _set(CastPhase.error, error: '投放失败：${_friendly(e)}');
      return false;
    }
  }

  /// 把当前源切到局域网中转（幂等）
  Future<void> _switchToRelay() async {
    final url = _lastSourceUrl;
    if (url == null) return;
    final relayed =
        await _media.prepare(url: url, headers: _lastHeaders, isHls: _lastIsHls);
    if (relayed != null) {
      _relayedUrl = relayed;
      kLog('[投屏] 走局域网中转: $relayed');
    } else {
      kLog('[投屏] 中转不可用（继续尝试直连，可能因防盗链失败）');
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
    await _media.stop();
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
    _poll = Timer.periodic(_pollInterval, (_) async {
      final d = _device;
      if (d == null || _phase != CastPhase.casting) return;
      try {
        final info = await DlnaController(d, transport: _transport).info();
        _pollFails = 0;
        _positionSec = info.positionSec;
        _durationSec = info.durationSec;
        _playing = info.state.toUpperCase().contains('PLAYING');
        if (_error.isNotEmpty) _error = '';
        notifyListeners();
      } catch (e) {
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
  Future<bool> _canDirectPlay(String url, bool isHls) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 4)
      ..autoUncompress = false;
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.userAgentHeader,
          'Mozilla/5.0 (Linux; Android 9) AppleWebKit/537.36');
      if (!isHls) req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-2047');
      final resp = await req.close().timeout(const Duration(seconds: 6));
      final code = resp.statusCode;
      if (code != 200 && code != 206) return false;
      if (isHls) {
        final text = await utf8.decoder.bind(resp).join();
        return text.contains('#EXTM3U');
      }
      await resp.drain<void>().catchError((_) {});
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
    _poll?.cancel();
    super.dispose();
  }
}
