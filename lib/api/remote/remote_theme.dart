/// 远程主题（数据驱动换肤）
///
/// ## 设计约束
///
/// App 的配色原本是 `theme.dart` 里的**编译期常量**，改不了。这里改成
/// 「默认常量 + 运行时可覆盖」：
///   · 没有远程主题 → 完全走原来的纸墨朱红（行为与旧版一致）
///   · 有远程主题且在生效时间内 → 用主题给的颜色令牌
///
/// 令牌是**可选**的：只给 `accent` 就只换强调色，其余保持默认；
/// 全部缺失时 `fromJson` 直接返回 null（不产生空主题）。
///
/// 生效时间窗（`from` / `to`，按本地日期）由 [isActiveAt] 判定：
/// 到点自动上线、过点自动结束 —— 不需要发版，也不需要用户操作。
library;

import 'dart:ui' show Color;

class RemoteThemeSpec {
  final String id;
  final String name;

  /// 内置主题（常驻、不过期、不参与「自动」）
  ///
  /// 「自动」只让**远程下发的节日主题**在生效期内套用；
  /// 内置的几套配色需要用户主动选择，否则每个人的默认外观会被改写。
  final bool builtin;

  /// 生效区间（含首尾，按本地日期比较；null = 不限制）
  final DateTime? from;
  final DateTime? to;

  // 浅色
  final Color? accent;
  final Color? paper;
  final Color? paperAlt;
  final Color? ink;
  final Color? inkSoft;
  final Color? line;

  // 深色
  final Color? night;
  final Color? nightAlt;
  final Color? nightLine;
  final Color? nightInk;
  final Color? nightInkSoft;

  /// 开屏公告配图（http/https），空串表示没有
  final String splashImage;

  /// 首页小标签文案（例如「圣诞快乐」），空串表示不显示
  final String greeting;

  const RemoteThemeSpec({
    required this.id,
    required this.name,
    this.builtin = false,
    this.from,
    this.to,
    this.accent,
    this.paper,
    this.paperAlt,
    this.ink,
    this.inkSoft,
    this.line,
    this.night,
    this.nightAlt,
    this.nightLine,
    this.nightInk,
    this.nightInkSoft,
    this.splashImage = '',
    this.greeting = '',
  });

  bool get hasAnyColor =>
      accent != null ||
      paper != null ||
      paperAlt != null ||
      ink != null ||
      inkSoft != null ||
      line != null ||
      night != null ||
      nightAlt != null ||
      nightLine != null ||
      nightInk != null ||
      nightInkSoft != null;

  /// 是否在生效时间内（按本地日期，含首尾）
  bool isActiveAt(DateTime now) {
    final today = DateTime(now.year, now.month, now.day);
    final f = from;
    if (f != null) {
      final start = DateTime(f.year, f.month, f.day);
      if (today.isBefore(start)) return false;
    }
    final t = to;
    if (t != null) {
      final end = DateTime(t.year, t.month, t.day);
      if (today.isAfter(end)) return false;
    }
    return true;
  }

  /// 解析失败/无颜色 → null（调用方保持默认主题）
  static RemoteThemeSpec? fromJson(Map<String, dynamic> j) {
    final id = (j['id'] ?? '').toString().trim();
    if (id.isEmpty) return null;

    final colors = j['colors'];
    final c = colors is Map ? colors : const {};

    Color? pick(String key) => _parseColor(c[key] ?? j[key]);

    final spec = RemoteThemeSpec(
      id: id,
      name: (j['name'] ?? id).toString(),
      from: _parseDate(j['from']),
      to: _parseDate(j['to']),
      accent: pick('accent'),
      paper: pick('paper'),
      paperAlt: pick('paperAlt'),
      ink: pick('ink'),
      inkSoft: pick('inkSoft'),
      line: pick('line'),
      night: pick('night'),
      nightAlt: pick('nightAlt'),
      nightLine: pick('nightLine'),
      nightInk: pick('nightInk'),
      nightInkSoft: pick('nightInkSoft'),
      splashImage: _parseUrl(j['splashImage']),
      greeting: (j['greeting'] ?? '').toString().trim(),
    );
    if (!spec.hasAnyColor) return null;
    return spec;
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        if (from != null) 'from': _fmtDate(from!),
        if (to != null) 'to': _fmtDate(to!),
        'colors': {
          if (accent != null) 'accent': _fmtColor(accent!),
          if (paper != null) 'paper': _fmtColor(paper!),
          if (paperAlt != null) 'paperAlt': _fmtColor(paperAlt!),
          if (ink != null) 'ink': _fmtColor(ink!),
          if (inkSoft != null) 'inkSoft': _fmtColor(inkSoft!),
          if (line != null) 'line': _fmtColor(line!),
          if (night != null) 'night': _fmtColor(night!),
          if (nightAlt != null) 'nightAlt': _fmtColor(nightAlt!),
          if (nightLine != null) 'nightLine': _fmtColor(nightLine!),
          if (nightInk != null) 'nightInk': _fmtColor(nightInk!),
          if (nightInkSoft != null) 'nightInkSoft': _fmtColor(nightInkSoft!),
        },
        'splashImage': splashImage,
        'greeting': greeting,
      };

  @override
  String toString() => 'RemoteThemeSpec($id/$name)';

  // ── 解析工具（对脏数据宽容：解析不了就当没给）──

  static Color? _parseColor(Object? raw) {
    if (raw == null) return null;
    final s = raw.toString().trim();
    if (s.isEmpty) return null;
    var hex = s.startsWith('#') ? s.substring(1) : s;
    if (hex.length == 3) {
      hex = hex.split('').map((ch) => '$ch$ch').join();
    }
    if (hex.length == 6) {
      final v = int.tryParse(hex, radix: 16);
      return v == null ? null : Color(0xFF000000 | v);
    }
    if (hex.length == 8) {
      final v = int.tryParse(hex, radix: 16);
      return v == null ? null : Color(v);
    }
    return null;
  }

  static String _fmtColor(Color c) {
    final v = c.toARGB32() & 0xFFFFFFFF;
    final alpha = (v >> 24) & 0xFF;
    final rgb = v & 0xFFFFFF;
    final six = rgb.toRadixString(16).padLeft(6, '0');
    return alpha == 0xFF ? '#$six' : '#${alpha.toRadixString(16).padLeft(2, '0')}$six';
  }

  /// 支持 `2026-12-20` / `2026/12/20` / `2026-12-20T00:00:00+08:00`
  static DateTime? _parseDate(Object? raw) {
    if (raw == null) return null;
    final s = raw.toString().trim();
    if (s.isEmpty) return null;
    final m = RegExp(r'^(\d{4})[-/](\d{1,2})[-/](\d{1,2})').firstMatch(s);
    if (m == null) return null;
    final y = int.tryParse(m.group(1)!);
    final mo = int.tryParse(m.group(2)!);
    final d = int.tryParse(m.group(3)!);
    if (y == null || mo == null || d == null) return null;
    if (mo < 1 || mo > 12 || d < 1 || d > 31) return null;
    return DateTime(y, mo, d);
  }

  static String _fmtDate(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-'
      '${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';

  static String _parseUrl(Object? raw) {
    final s = (raw ?? '').toString().trim();
    if (s.startsWith('http://') || s.startsWith('https://')) return s;
    return '';
  }
}
