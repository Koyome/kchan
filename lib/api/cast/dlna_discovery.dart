/// SSDP 设备发现（DLNA / UPnP MediaRenderer）
///
/// 纯 UDP 组播，无原生依赖：
///   1. 向 239.255.255.250:1900 发 M-SEARCH；
///   2. 收集 200 OK 回复里的 LOCATION；
///   3. 拉设备描述 XML，取 friendlyName + AVTransport controlURL；
///   4. 过滤掉不支持投屏的（没有 AVTransport 的）。
///
/// 实测兼容性考虑：
///   · 同时搜 `MediaRenderer:1` 与 `ssdp:all`（有些电视只回后者）；
///   · M-SEARCH 发两次（UDP 会丢包）；
///   · 单台电视可能对多个 ST 各回一次 → 按 LOCATION 去重。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'dlna_control.dart';
import 'dlna_device.dart';

class DlnaDiscovery {
  final DlnaTransport transport;

  DlnaDiscovery({DlnaTransport? transport})
      : transport = transport ?? HttpDlnaTransport();

  static const _targets = [
    'urn:schemas-upnp-org:device:MediaRenderer:1',
    'ssdp:all',
  ];

  /// 搜索设备；[timeout] 内没回包的就不等了
  Future<List<DlnaDevice>> search({
    Duration timeout = const Duration(seconds: 4),
    void Function()? onTick,
  }) async {
    RawDatagramSocket? socket;
    final locations = <String>{};
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket.broadcastEnabled = true;
      final group = InternetAddress('239.255.255.250');

      void sendSearch(String st) {
        final msg = 'M-SEARCH * HTTP/1.1\r\n'
            'HOST: 239.255.255.250:1900\r\n'
            'MAN: "ssdp:discover"\r\n'
            'MX: 3\r\n'
            'ST: $st\r\n'
            'USER-AGENT: Kchan/2.2 UPnP/1.1\r\n\r\n';
        try {
          socket?.send(utf8.encode(msg), group, 1900);
        } catch (e) {
          debugPrint('[投屏] SSDP 发送失败: $e');
        }
      }

      for (final st in _targets) {
        sendSearch(st);
      }
      // 1 秒后再发一轮（UDP 不可靠）
      final again = Timer(const Duration(seconds: 1), () {
        for (final st in _targets) {
          sendSearch(st);
        }
      });

      // 用 listen + 定时器收集，[timeout] 到点即结束（简单可靠，不用折腾 Stream.timeout）
      final sub = socket.listen((ev) {
        if (ev != RawSocketEvent.read) return;
        Datagram? d;
        while ((d = socket!.receive()) != null) {
          final text = utf8.decode(d!.data, allowMalformed: true);
          final reply = parseSsdpReply(text);
          if (reply != null) locations.add(reply.location);
        }
        onTick?.call();
      });
      await Future<void>.delayed(timeout);
      await sub.cancel();
      again.cancel();
    } catch (e) {
      debugPrint('[投屏] SSDP 搜索异常: $e');
    } finally {
      socket?.close();
    }

    // 并发拉设备描述（最多 8 台，避免卡住）
    final list = locations.take(8).toList();
    final devices = <DlnaDevice>[];
    await Future.wait(list.map((loc) async {
      try {
        final xml = await transport.get(loc);
        final d = parseDeviceDescription(xml, location: loc);
        if (d != null && d.usable) devices.add(d);
      } catch (_) {}
    }));
    devices.sort((a, b) => a.name.compareTo(b.name));
    return devices;
  }
}
