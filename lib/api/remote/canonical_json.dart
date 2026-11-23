/// 规范化 JSON（键排序、无空白、稳定输出）
///
/// ## 为什么需要
///
/// 远程补丁的完整性校验是 `sha256(payload)`。发布端（PowerShell）和客户端
/// （Dart）必须对**同一份数据**算出**同一个字节串**，否则永远校验失败。
///
/// `jsonEncode` 的输出依赖 Map 的迭代顺序（Dart 的 Map 保序、PowerShell 的
/// `ConvertTo-Json` 也有自己的顺序），两边不可能天然一致。
///
/// 所以约定：**先规范化再哈希** —— 递归按键名升序排序、去掉所有多余空白、
/// 数字统一格式。两端实现同一套规则（`publish_remote.ps1` 里的
/// `ConvertTo-CanonicalJson` 与此处逐条对应）。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

/// 把任意 JSON 值规范化成稳定字符串
String canonicalJson(Object? value) {
  final buf = StringBuffer();
  _write(value, buf);
  return buf.toString();
}

void _write(Object? v, StringBuffer out) {
  if (v == null) {
    out.write('null');
    return;
  }
  if (v is String) {
    out.write(jsonEncode(v));
    return;
  }
  if (v is bool) {
    out.write(v ? 'true' : 'false');
    return;
  }
  if (v is num) {
    // 整数不带小数点：1 而不是 1.0（PowerShell 侧同样处理）
    if (v is double && v == v.roundToDouble() && v.abs() < 1e15) {
      out.write(v.toInt().toString());
    } else {
      out.write(v.toString());
    }
    return;
  }
  if (v is List) {
    out.write('[');
    for (var i = 0; i < v.length; i++) {
      if (i > 0) out.write(',');
      _write(v[i], out);
    }
    out.write(']');
    return;
  }
  if (v is Map) {
    final keys = v.keys.map((e) => e.toString()).toList()..sort();
    out.write('{');
    var first = true;
    for (final k in keys) {
      if (!first) out.write(',');
      first = false;
      out.write(jsonEncode(k));
      out.write(':');
      _write(v[k], out);
    }
    out.write('}');
    return;
  }
  // 兜底：当成字符串
  out.write(jsonEncode(v.toString()));
}

/// sha256 十六进制（小写）
String sha256HexOfCanonical(Object? value) {
  final bytes = utf8.encode(canonicalJson(value));
  return sha256.convert(bytes).toString();
}
