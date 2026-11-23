/// DLNA/UPnP 设备模型与解析
///
/// 只依赖 `dart:io` + 正则/轻量 XML 解析（项目里已有 `html` 包，但这里手写更轻、
/// 且便于单测：解析函数是纯函数，喂字符串就能测）。
library;

/// 一台可投屏的电视/盒子
class DlnaDevice {
  /// 设备描述里的 UDN（uuid:...）或 SSDP 的 USN
  final String id;

  /// 显示名（friendlyName）
  final String name;

  /// 设备描述 XML 的地址
  final String location;

  /// AVTransport 控制地址（发指令用）；为空表示这台设备不支持投屏
  final String controlUrl;

  /// RenderingControl 地址（音量，可选）
  final String renderingControlUrl;

  /// 设备型号（展示用）
  final String model;

  final String host;

  const DlnaDevice({
    required this.id,
    required this.name,
    required this.location,
    required this.controlUrl,
    this.renderingControlUrl = '',
    this.model = '',
    this.host = '',
  });

  bool get usable => controlUrl.isNotEmpty;

  DlnaDevice copyWith({String? controlUrl, String? renderingControlUrl}) =>
      DlnaDevice(
        id: id,
        name: name,
        location: location,
        controlUrl: controlUrl ?? this.controlUrl,
        renderingControlUrl: renderingControlUrl ?? this.renderingControlUrl,
        model: model,
        host: host,
      );

  @override
  String toString() => 'DlnaDevice($name @ $host)';
}

/// SSDP 响应（M-SEARCH 的 reply）
class SsdpReply {
  final String location;
  final String usn;
  final String st;
  final String server;

  const SsdpReply({
    required this.location,
    this.usn = '',
    this.st = '',
    this.server = '',
  });
}

/// 解析 SSDP 响应报文。不是 200 OK / 没有 LOCATION 的返回 null。
SsdpReply? parseSsdpReply(String text) {
  if (!text.contains('200')) return null;
  final headers = _parseHeaders(text);
  final location = headers['location'] ?? '';
  if (location.isEmpty) return null;
  return SsdpReply(
    location: location,
    usn: headers['usn'] ?? '',
    st: headers['st'] ?? '',
    server: headers['server'] ?? '',
  );
}

Map<String, String> _parseHeaders(String text) {
  final out = <String, String>{};
  for (final raw in text.split(RegExp(r'\r?\n'))) {
    final line = raw.trim();
    final i = line.indexOf(':');
    if (i <= 0) continue;
    final k = line.substring(0, i).trim().toLowerCase();
    final v = line.substring(i + 1).trim();
    if (k.isEmpty || v.isEmpty) continue;
    out[k] = v;
  }
  return out;
}

/// 从设备描述 XML 里抽出投屏需要的信息。
///
/// 宽容解析：不同厂商的 XML 命名空间/大小写差异很大，这里只认 `serviceType`
/// 里的 `AVTransport` / `RenderingControl` 与对应 `controlURL`，其余忽略。
DlnaDevice? parseDeviceDescription(String xml, {required String location}) {
  if (xml.isEmpty) return null;
  final friendly = _tagText(xml, 'friendlyName');
  final model = _tagText(xml, 'modelName');
  final udn = _tagText(xml, 'UDN');

  String control = '';
  String render = '';
  // 逐个 <service> 块解析
  for (final m in RegExp(r'<service>(.*?)</service>', dotAll: true).allMatches(xml)) {
    final block = m.group(1) ?? '';
    final type = _tagText(block, 'serviceType').toLowerCase();
    final url = _tagText(block, 'controlURL');
    if (url.isEmpty) continue;
    if (type.contains('avtransport') && control.isEmpty) control = url;
    if (type.contains('renderingcontrol') && render.isEmpty) render = url;
  }
  if (control.isEmpty) return null;

  final base = Uri.tryParse(location);
  String abs(String u) {
    if (u.startsWith('http')) return u;
    if (base == null) return u;
    return base.resolve(u).toString();
  }

  final host = base?.host ?? '';
  return DlnaDevice(
    id: udn.isNotEmpty ? udn : location,
    name: friendly.isNotEmpty ? friendly : (host.isNotEmpty ? host : '电视'),
    location: location,
    controlUrl: abs(control),
    renderingControlUrl: render.isEmpty ? '' : abs(render),
    model: model,
    host: host,
  );
}

String _tagText(String xml, String tag) {
  final m = RegExp('<$tag[^>]*>([\\s\\S]*?)</$tag>', caseSensitive: false)
      .firstMatch(xml);
  if (m == null) return '';
  return _unescape(m.group(1) ?? '').trim();
}

String _unescape(String s) => s
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&apos;', "'")
    .replaceAll('&amp;', '&');

/// 转义成 XML 文本（标题里可能有 & < >）
String escapeXml(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    .replaceAll("'", '&apos;');
