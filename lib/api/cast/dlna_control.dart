/// DLNA 控制协议（SOAP / AVTransport）
///
/// 纯 Dart HTTP，无原生依赖。所有请求都带超时，失败抛 [DlnaException]
/// 并带上「哪一步 + 电视返回了什么」，方便 UI 给用户看得懂的提示。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'dlna_device.dart';

class DlnaException implements Exception {
  final String action;
  final String message;
  const DlnaException(this.action, this.message);
  @override
  String toString() => '$action 失败：$message';
}

/// 传输层抽象（测试注入假实现）
abstract class DlnaTransport {
  Future<String> post(String url, Map<String, String> headers, String body);
  Future<String> get(String url);
}

class HttpDlnaTransport implements DlnaTransport {
  final Duration timeout;

  HttpDlnaTransport({this.timeout = const Duration(seconds: 8)});

  HttpClient _client() =>
      HttpClient()..connectionTimeout = const Duration(seconds: 6);

  @override
  Future<String> post(
      String url, Map<String, String> headers, String body) async {
    final client = _client();
    try {
      final req = await client.postUrl(Uri.parse(url));
      headers.forEach((k, v) => req.headers.set(k, v));
      req.headers.contentType = ContentType('text', 'xml', charset: 'utf-8');
      final bytes = utf8.encode(body);
      req.contentLength = bytes.length;
      req.add(bytes);
      final resp = await req.close().timeout(timeout);
      final text = await utf8.decoder.bind(resp).join();
      if (resp.statusCode >= 400) {
        throw DlnaException(
            'SOAP', 'HTTP ${resp.statusCode} ${_faultText(text)}');
      }
      return text;
    } on SocketException catch (e) {
      throw DlnaException('网络', e.message);
    } finally {
      client.close(force: true);
    }
  }

  @override
  Future<String> get(String url) async {
    final client = _client();
    try {
      final req = await client.getUrl(Uri.parse(url));
      final resp = await req.close().timeout(timeout);
      if (resp.statusCode >= 400) {
        throw DlnaException('GET', 'HTTP ${resp.statusCode}');
      }
      return await utf8.decoder.bind(resp).join();
    } on SocketException catch (e) {
      throw DlnaException('网络', e.message);
    } finally {
      client.close(force: true);
    }
  }

  static String _faultText(String xml) {
    final m = RegExp(r'<errorDescription>([\s\S]*?)</errorDescription>')
        .firstMatch(xml);
    return m == null ? '' : '（${m.group(1)}）';
  }
}

/// 遥控器：把「人类操作」翻译成 SOAP
class DlnaController {
  final DlnaDevice device;
  final DlnaTransport transport;

  DlnaController(this.device, {DlnaTransport? transport})
      : transport = transport ?? HttpDlnaTransport();

  static const _avt = 'urn:schemas-upnp-org:service:AVTransport:1';
  static const _rc = 'urn:schemas-upnp-org:service:RenderingControl:1';

  Future<String> _soap(String service, String action, String body) {
    final envelope = '<?xml version="1.0" encoding="utf-8"?>'
        '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
        's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">'
        '<s:Body><u:$action xmlns:u="$service">$body</u:$action></s:Body>'
        '</s:Envelope>';
    return transport.post(
      device.controlUrl,
      {
        'SOAPACTION': '"$service#$action"',
        'Content-Type': 'text/xml; charset="utf-8"',
      },
      envelope,
    );
  }

  /// 让电视播放这个地址（[didl] 为空时投「裸地址」，兼容性最好）
  Future<void> setUri(String url, {String didl = ''}) async {
    final body = '<InstanceID>0</InstanceID>'
        '<CurrentURI>${escapeXml(url)}</CurrentURI>'
        '<CurrentURIMetaData>${escapeXml(didl)}</CurrentURIMetaData>';
    try {
      await _soap(_avt, 'SetAVTransportURI', body);
    } on DlnaException catch (e) {
      // 有些老电视对 DIDL 挑剔：退回裸地址再试一次
      if (didl.isNotEmpty) {
        await _soap(
            _avt,
            'SetAVTransportURI',
            '<InstanceID>0</InstanceID>'
                '<CurrentURI>${escapeXml(url)}</CurrentURI>'
                '<CurrentURIMetaData></CurrentURIMetaData>');
        return;
      }
      throw e;
    }
  }

  Future<void> play() => _soap(
      _avt, 'Play', '<InstanceID>0</InstanceID><Speed>1</Speed>');

  Future<void> pause() => _soap(_avt, 'Pause', '<InstanceID>0</InstanceID>');

  Future<void> stop() => _soap(_avt, 'Stop', '<InstanceID>0</InstanceID>');

  Future<void> seek(int seconds) => _soap(
        _avt,
        'Seek',
        '<InstanceID>0</InstanceID><Unit>REL_TIME</Unit>'
            '<Target>${_hms(seconds)}</Target>',
      );

  /// 返回 (状态, 位置秒, 总时长秒)
  Future<({String state, int positionSec, int durationSec})> info() async {
    final xml = await _soap(
        _avt, 'GetPositionInfo', '<InstanceID>0</InstanceID>');
    final state = _tag(xml, 'TransportState');
    return (
      state: state,
      positionSec: _durationToSec(_tag(xml, 'RelTime')),
      durationSec: _durationToSec(_tag(xml, 'TrackDuration')),
    );
  }

  Future<String> transportState() async {
    final xml =
        await _soap(_avt, 'GetTransportInfo', '<InstanceID>0</InstanceID>');
    return _tag(xml, 'CurrentTransportState');
  }

  Future<void> setVolume(int percent) async {
    if (device.renderingControlUrl.isEmpty) return;
    final envelope = '<?xml version="1.0" encoding="utf-8"?>'
        '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
        's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">'
        '<s:Body><u:SetVolume xmlns:u="$_rc">'
        '<InstanceID>0</InstanceID><Channel>Master</Channel>'
        '<DesiredVolume>${percent.clamp(0, 100)}</DesiredVolume>'
        '</u:SetVolume></s:Body></s:Envelope>';
    await transport.post(
      device.renderingControlUrl,
      {'SOAPACTION': '"$_rc#SetVolume"'},
      envelope,
    );
  }

  static String _tag(String xml, String tag) {
    final m = RegExp('<$tag[^>]*>([\\s\\S]*?)</$tag>').firstMatch(xml);
    return m?.group(1)?.trim() ?? '';
  }

  /// `00:12:34` / `1:02:03` → 秒
  static int _durationToSec(String hms) {
    final parts = hms.split(':');
    if (parts.length != 3) return 0;
    final h = int.tryParse(parts[0]) ?? 0;
    final m = int.tryParse(parts[1]) ?? 0;
    final s = int.tryParse(parts[2].split('.').first) ?? 0;
    return h * 3600 + m * 60 + s;
  }

  static String _hms(int sec) {
    final h = (sec ~/ 3600).toString().padLeft(2, '0');
    final m = ((sec % 3600) ~/ 60).toString().padLeft(2, '0');
    final s = (sec % 60).toString().padLeft(2, '0');
    return '$h:$m:$s';
  }
}

/// 组装 DIDL-Lite（电视上显示标题/类型）
String buildDidl({required String url, required String title, String mime = 'video/mp4'}) {
  return '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" '
      'xmlns:dc="http://purl.org/dc/elements/1.1/" '
      'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
      '<item id="0" parentID="-1" restricted="1">'
      '<dc:title>${escapeXml(title)}</dc:title>'
      '<upnp:class>object.item.videoItem</upnp:class>'
      '<res protocolInfo="http-get:*:$mime:*">${escapeXml(url)}</res>'
      '</item></DIDL-Lite>';
}
