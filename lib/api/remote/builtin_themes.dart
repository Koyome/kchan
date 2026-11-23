/// 内置界面主题（常驻，不依赖远程配置、不过期）
///
/// 用户要求「简单换配色」：
///   · 青瓷 —— 白绿（原来的测试主题转正，去掉时间窗）
///   · 霜蓝 —— 白蓝
///   · 云灰 —— 白灰
///
/// 设计约束：
///   · 只给颜色令牌，不碰布局/字体，换主题不改任何功能行为；
///   · `builtin = true` 的主题**不参与「自动」**：只有远程下发的节日主题
///     才会在生效期内自动套用；内置主题必须由用户在设置里主动选择；
///   · 没有 from/to，永远可用（常驻）。
library;

import 'dart:ui' show Color;

import 'remote_theme.dart';

class BuiltinThemes {
  BuiltinThemes._();

  static const celadonId = 'builtin-celadon';
  static const iceBlueId = 'builtin-iceblue';
  static const cloudGrayId = 'builtin-cloudgray';

  /// 青瓷（白绿）
  static const celadon = RemoteThemeSpec(
    id: celadonId,
    name: '青瓷',
    builtin: true,
    accent: Color(0xFF0F766E),
    paper: Color(0xFFF2F6F5),
    paperAlt: Color(0xFFE6EFEC),
    ink: Color(0xFF22302D),
    inkSoft: Color(0xFF5C6B67),
    line: Color(0xFFCFDDD8),
    night: Color(0xFF0E1514),
    nightAlt: Color(0xFF16201E),
    nightLine: Color(0xFF2B3A37),
    nightInk: Color(0xFFE6F0ED),
    nightInkSoft: Color(0xFF9FB0AB),
  );

  /// 霜蓝（白蓝）
  static const iceBlue = RemoteThemeSpec(
    id: iceBlueId,
    name: '霜蓝',
    builtin: true,
    accent: Color(0xFF2F6BE0),
    paper: Color(0xFFF5F8FF),
    paperAlt: Color(0xFFE8EEFB),
    ink: Color(0xFF28313F),
    inkSoft: Color(0xFF5D687A),
    line: Color(0xFFD3DDF0),
    night: Color(0xFF0E131C),
    nightAlt: Color(0xFF161D2A),
    nightLine: Color(0xFF2A3448),
    nightInk: Color(0xFFE7EDF8),
    nightInkSoft: Color(0xFF9AA7BD),
  );

  /// 云灰（白灰）
  static const cloudGray = RemoteThemeSpec(
    id: cloudGrayId,
    name: '云灰',
    builtin: true,
    accent: Color(0xFF566274),
    paper: Color(0xFFF6F6F7),
    paperAlt: Color(0xFFECEDEF),
    ink: Color(0xFF2E3035),
    inkSoft: Color(0xFF666A71),
    line: Color(0xFFDADCE0),
    night: Color(0xFF121316),
    nightAlt: Color(0xFF1B1D21),
    nightLine: Color(0xFF303338),
    nightInk: Color(0xFFE9EAEC),
    nightInkSoft: Color(0xFFA0A4AA),
  );

  static const List<RemoteThemeSpec> all = [celadon, iceBlue, cloudGray];

  static RemoteThemeSpec? byId(String id) {
    for (final t in all) {
      if (t.id == id) return t;
    }
    return null;
  }

  static bool isBuiltinId(String id) => byId(id) != null;
}
