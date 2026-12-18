/// 主页头像框（纯矢量 CustomPainter，零位图锯齿、浅/深色自适应）
///
/// 内置三款极简耐看且融入 K酱 元素的头像框：
///   - `aperture`       胶片刻环（35mm 镜头刻度双细环 + 底部 Koyome 朱红微点）
///   - `vermilion_seal` 朱印墨环（纸墨朱红对称双弧 + 底部内嵌微缩衬线「K」印徽）
///   - `frost_crystal`  霜雪琉璃（冰蓝暮紫霜璃光环 + 细锐几何四角星晶）
///
/// 所有装饰元素均已避让资料页头像右下角的相机角标；
/// 头像本体统一用 ClipOval 直接裁切，描边叠在顶层，杜绝四边切平的假圆问题。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../api/account/account_api.dart';
import '../api/account/account_service.dart';
import '../theme.dart';
import 'account_avatar.dart';

class AvatarFrameSpec {
  final String id;
  final String name;
  final String subtitle;

  const AvatarFrameSpec({
    required this.id,
    required this.name,
    required this.subtitle,
  });
}

const List<AvatarFrameSpec> kAvatarFrames = [
  AvatarFrameSpec(
    id: '',
    name: '默认',
    subtitle: '简洁纯圆边框',
  ),
  AvatarFrameSpec(
    id: 'aperture',
    name: '胶片刻环',
    subtitle: '镜头刻度 · 朱红微点',
  ),
  AvatarFrameSpec(
    id: 'vermilion_seal',
    name: '朱印墨环',
    subtitle: '纸墨朱红 · K 字微印',
  ),
  AvatarFrameSpec(
    id: 'frost_crystal',
    name: '霜雪琉璃',
    subtitle: '冰蓝霜晕 · 四角星晶',
  ),
];

bool isValidAvatarFrame(String id) =>
    kAvatarFrames.any((f) => f.id == id);

AvatarFrameSpec avatarFrameById(String id) => kAvatarFrames.firstWhere(
      (f) => f.id == id,
      orElse: () => kAvatarFrames.first,
    );

/// 将圆形头像包在指定头像框内。
///
/// [size] 为内层头像图片直径；未佩戴头像框时保持原尺寸零位移，
/// 佩戴时外延一圈克制的矢量画框空间。
class AvatarFrameView extends StatelessWidget {
  final double size;
  final String frameId;
  final bool showDefaultBorder;
  final Widget child;

  const AvatarFrameView({
    super.key,
    required this.size,
    required this.frameId,
    required this.child,
    this.showDefaultBorder = true,
  });

  @override
  Widget build(BuildContext context) {
    final activeId = isValidAvatarFrame(frameId) ? frameId : '';
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final cs = Theme.of(context).colorScheme;

    // 关键修复：直接用 ClipOval 裁切满尺寸头像，绝不把 Border 放在同一 Container 内，
    // 否则 Container 会自动按 border 宽度给 child 加内边距，导致圆的上下左右四极被切平。
    final pureCircle = ClipOval(
      clipBehavior: Clip.antiAlias,
      child: ColoredBox(
        color: isDark ? K.nightAlt : K.paperAlt,
        child: SizedBox.square(
          dimension: size,
          child: child,
        ),
      ),
    );

    if (activeId.isEmpty) {
      return SizedBox.square(
        dimension: size,
        child: Stack(
          fit: StackFit.expand,
          children: [
            pureCircle,
            if (showDefaultBorder)
              IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: cs.outlineVariant.withValues(alpha: isDark ? 0.65 : 0.9),
                      width: 1,
                    ),
                  ),
                ),
              ),
          ],
        ),
      );
    }

    final pad = (size * 0.14).clamp(6.0, 12.0);
    final outer = size + pad * 2;
    final bgSurface = Theme.of(context).cardTheme.color ??
        (isDark ? K.nightAlt : cs.surface);

    return SizedBox.square(
      dimension: outer,
      child: Stack(
        alignment: Alignment.center,
        clipBehavior: Clip.none,
        children: [
          pureCircle,
          IgnorePointer(
            child: CustomPaint(
              size: Size.square(outer),
              painter: _AvatarFramePainter(
                frameId: activeId,
                isDark: isDark,
                cutoutBg: bgSurface,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AvatarFramePainter extends CustomPainter {
  final String frameId;
  final bool isDark;
  final Color cutoutBg;

  const _AvatarFramePainter({
    required this.frameId,
    required this.isDark,
    required this.cutoutBg,
  });

  @override
  void paint(Canvas canvas, Size size) {
    switch (frameId) {
      case 'aperture':
        _paintAperture(canvas, size);
      case 'vermilion_seal':
        _paintVermilionSeal(canvas, size);
      case 'frost_crystal':
        _paintFrostCrystal(canvas, size);
    }
  }

  /// 款一：胶片刻环（35mm 镜头双细环 + 四角对焦微刻痕 + 底部正中朱红微点）
  void _paintAperture(Canvas canvas, Size size) {
    final s = size.width / 100.0;
    final c = Offset(size.width / 2, size.height / 2);
    final rect = Rect.fromCircle(center: c, radius: 40.5 * s);

    final ringPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0 * s
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: isDark
            ? const [Color(0xFFE5E7EB), Color(0xFF7B808A), Color(0xFFD1D5DB)]
            : const [Color(0xFF2B2D30), Color(0xFF7A7F87), Color(0xFF1E2022)],
      ).createShader(rect);
    canvas.drawCircle(c, 40.5 * s, ringPaint);

    final outerColor = isDark
        ? const Color(0xFFE5E7EB).withValues(alpha: 0.34)
        : const Color(0xFF1E2022).withValues(alpha: 0.28);
    final dashedPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.0 * s
      ..strokeCap = StrokeCap.butt
      ..color = outerColor;
    _drawDashedCircle(canvas, c, 45.5 * s, dashedPaint, const [18, 5, 4, 5], s);

    final tickPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.45 * s
      ..strokeCap = StrokeCap.round
      ..color = (isDark ? const Color(0xFFE5E7EB) : const Color(0xFF1E2022))
          .withValues(alpha: isDark ? 0.82 : 0.72);
    for (final deg in const [45.0, 135.0, 225.0, 315.0]) {
      final rad = deg * math.pi / 180.0;
      final p1 = Offset(c.dx + 43.2 * s * math.cos(rad), c.dy + 43.2 * s * math.sin(rad));
      final p2 = Offset(c.dx + 47.6 * s * math.cos(rad), c.dy + 47.6 * s * math.sin(rad));
      canvas.drawLine(p1, p2, tickPaint);
    }

    final dotCenter = Offset(50 * s, 95.5 * s);
    canvas.drawCircle(dotCenter, 3.3 * s, Paint()..color = cutoutBg);
    canvas.drawCircle(
      dotCenter,
      2.3 * s,
      Paint()..color = isDark ? const Color(0xFFD9453B) : const Color(0xFFB8322A),
    );
  }

  /// 款二：朱印墨环（纸墨朱红对称双弧 + 底部 6 点钟内嵌微缩「K」印徽，柔和不突兀）
  void _paintVermilionSeal(Canvas canvas, Size size) {
    final s = size.width / 100.0;
    final c = Offset(size.width / 2, size.height / 2);
    final mainRadius = 40.6 * s;
    final mainRect = Rect.fromCircle(center: c, radius: mainRadius);

    // 主朱砂细环：在底部 6 点钟留一小段对称缺口嵌入微印，线条自然收口
    final mainPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.05 * s
      ..strokeCap = StrokeCap.round
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: isDark
            ? const [Color(0xFFD95A50), Color(0xFFB33830), Color(0xFFE06E64)]
            : const [Color(0xFFB53B33), Color(0xFF8F2620), Color(0xFFC24E46)],
      ).createShader(mainRect);
    // 从 6 点钟右侧 ~14° 绕到左侧 ~14°，自然环抱整个圆形
    const gapHalf = 0.24; // rad (~13.8°)
    canvas.drawArc(
      mainRect,
      math.pi / 2 + gapHalf,
      2 * math.pi - gapHalf * 2,
      false,
      mainPaint,
    );

    // 外层左右对称留白呼吸细弧（上下极留白，视觉轻盈和谐）
    final outerColor = (isDark ? const Color(0xFFE06E64) : const Color(0xFF9E2B25))
        .withValues(alpha: isDark ? 0.36 : 0.28);
    final outerPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.95 * s
      ..strokeCap = StrokeCap.round
      ..color = outerColor;
    final outerRect = Rect.fromCircle(center: c, radius: 45.2 * s);
    canvas.drawArc(outerRect, -math.pi * 0.32, math.pi * 0.64, false, outerPaint);
    canvas.drawArc(outerRect, math.pi * 0.68, math.pi * 0.64, false, outerPaint);

    // 环顶 12 点钟极细朱砂微点，与底部「K」微印上下呼应
    canvas.drawCircle(
      Offset(50 * s, 4.8 * s),
      1.35 * s,
      Paint()
        ..color = (isDark ? const Color(0xFFE06E64) : const Color(0xFF9E2B25))
            .withValues(alpha: 0.72),
    );

    // 底部 6 点钟内嵌圆润朱印微徽「K」（居中贴合圆环曲线，不遮挡头像且不突兀凸出）
    final pillRect = Rect.fromCenter(
      center: Offset(50 * s, 93.0 * s),
      width: 14.4 * s,
      height: 9.8 * s,
    );
    final haloRect = pillRect.inflate(1.2 * s);
    canvas.drawRRect(
      RRect.fromRectAndRadius(haloRect, Radius.circular(5.8 * s)),
      Paint()..color = cutoutBg,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(pillRect, Radius.circular(4.9 * s)),
      Paint()..color = isDark ? const Color(0xFFB8352E) : const Color(0xFF9E2B25),
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(pillRect.deflate(1.05 * s), Radius.circular(3.8 * s)),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.55 * s
        ..color = Colors.white.withValues(alpha: 0.42),
    );

    final tp = TextPainter(
      text: TextSpan(
        text: 'K',
        style: TextStyle(
          color: Colors.white,
          fontFamily: K.serifFamily,
          fontFamilyFallback: K.serifFallback,
          fontSize: 7.2 * s,
          fontWeight: FontWeight.w700,
          height: 1.0,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(
      canvas,
      Offset(
        pillRect.center.dx - tp.width / 2,
        pillRect.center.dy - tp.height / 2 + 0.25 * s,
      ),
    );
  }

  /// 款三：霜雪琉璃（冰蓝渐暮紫霜璃光环 + 柔晕 + 三颗细锐几何四角星晶）
  void _paintFrostCrystal(Canvas canvas, Size size) {
    final s = size.width / 100.0;
    final c = Offset(size.width / 2, size.height / 2);
    final rect = Rect.fromCircle(center: c, radius: 43.5 * s);

    final colors = isDark
        ? const [Color(0xFFCBE1FF), Color(0xFF8BB5EC), Color(0xFF9A8AD4)]
        : const [Color(0xFF8EB4E6), Color(0xFFA8C8F0), Color(0xFF7B6CB0)];
    final grad = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: colors,
    );

    canvas.drawCircle(
      c,
      43.5 * s,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = (isDark ? 5.5 : 5.0) * s
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: colors
              .map((col) => col.withValues(alpha: isDark ? 0.28 : 0.22))
              .toList(),
        ).createShader(rect),
    );

    canvas.drawCircle(
      c,
      40.8 * s,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.25 * s
        ..shader = grad.createShader(rect),
    );

    canvas.drawCircle(
      c,
      38.3 * s,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.85 * s
        ..color = Colors.white.withValues(alpha: isDark ? 0.38 : 0.72),
    );

    _drawFourPointStar(
      canvas,
      Offset(18.5 * s, 19.5 * s),
      6.2 * s,
      fill: isDark ? const Color(0xFFEAF3FF) : Colors.white,
      stroke: isDark ? const Color(0xFF8BB5EC) : const Color(0xFF7A9FD4),
      strokeWidth: 0.75 * s,
    );
    _drawFourPointStar(
      canvas,
      Offset(83.5 * s, 31.0 * s),
      3.7 * s,
      fill: isDark ? const Color(0xFFBFD9FF) : const Color(0xFF9BBCEF),
    );
    _drawFourPointStar(
      canvas,
      Offset(17.5 * s, 76.0 * s),
      4.4 * s,
      fill: isDark ? const Color(0xFFE8E4FF) : Colors.white,
      stroke: isDark ? const Color(0xFF9A8AD4) : const Color(0xFF8575B8),
      strokeWidth: 0.7 * s,
    );
  }

  void _drawFourPointStar(
    Canvas canvas,
    Offset center,
    double r, {
    required Color fill,
    Color? stroke,
    double strokeWidth = 0,
  }) {
    final inner = r * 0.23;
    final path = Path()
      ..moveTo(center.dx, center.dy - r)
      ..lineTo(center.dx + inner, center.dy - inner)
      ..lineTo(center.dx + r, center.dy)
      ..lineTo(center.dx + inner, center.dy + inner)
      ..lineTo(center.dx, center.dy + r)
      ..lineTo(center.dx - inner, center.dy + inner)
      ..lineTo(center.dx - r, center.dy)
      ..lineTo(center.dx - inner, center.dy - inner)
      ..close();
    canvas.drawPath(path, Paint()..color = fill);
    if (stroke != null && strokeWidth > 0) {
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = strokeWidth
          ..strokeJoin = StrokeJoin.round
          ..color = stroke,
      );
    }
  }

  void _drawDashedCircle(
    Canvas canvas,
    Offset center,
    double radius,
    Paint paint,
    List<double> pattern,
    double scale,
  ) {
    final circumference = 2 * math.pi * radius;
    final scaled = pattern.map((v) => v * scale).toList();
    double pos = 0;
    int idx = 0;
    final rect = Rect.fromCircle(center: center, radius: radius);
    while (pos < circumference) {
      final seg = scaled[idx % scaled.length];
      final drawLen = math.min(seg, circumference - pos);
      if (idx.isEven && drawLen > 0) {
        final startAngle = (pos / circumference) * 2 * math.pi - math.pi / 2;
        final sweepAngle = (drawLen / circumference) * 2 * math.pi;
        canvas.drawArc(rect, startAngle, sweepAngle, false, paint);
      }
      pos += seg;
      idx++;
    }
  }

  @override
  bool shouldRepaint(covariant _AvatarFramePainter oldDelegate) =>
      oldDelegate.frameId != frameId ||
      oldDelegate.isDark != isDark ||
      oldDelegate.cutoutBg != cutoutBg;
}

/// 打开「主页头像框」选择器（移动端底部抽屉 / Windows 居中弹框）
Future<void> showAvatarFramePicker(BuildContext context) async {
  if (useWindowsPresentation) {
    await showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: const _AvatarFramePickerBody(isDialog: true),
        ),
      ),
    );
    return;
  }
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) => const SafeArea(
      top: false,
      child: _AvatarFramePickerBody(isDialog: false),
    ),
  );
}

class _AvatarFramePickerBody extends StatefulWidget {
  final bool isDialog;
  const _AvatarFramePickerBody({required this.isDialog});

  @override
  State<_AvatarFramePickerBody> createState() => _AvatarFramePickerBodyState();
}

class _AvatarFramePickerBodyState extends State<_AvatarFramePickerBody> {
  String? _savingId;

  Future<void> _select(String id) async {
    if (_savingId != null) return;
    final current = Account.instance.effectiveAvatarFrame;
    if (current == id) {
      if (mounted) Navigator.of(context).pop();
      return;
    }
    setState(() => _savingId = id);
    String? warn;
    try {
      await Account.instance.setAvatarFrame(id);
    } on AccountException catch (e) {
      warn = '已在本机应用，云端同步稍后重试（${e.message}）';
    } catch (_) {
      warn = '已在本机应用，云端同步稍后重试';
    } finally {
      if (mounted) setState(() => _savingId = null);
    }
    if (!mounted) return;
    final spec = avatarFrameById(id);
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(
      SnackBar(
        content: Text(
          warn ??
              (id.isEmpty
                  ? '已恢复默认头像样式'
                  : '已切换主页头像框：${spec.name}'),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final acc = Account.instance;
    final logged = acc.loggedIn;

    return AnimatedBuilder(
      animation: acc,
      builder: (context, _) {
        final selected = acc.effectiveAvatarFrame;
        return Padding(
          padding: EdgeInsets.fromLTRB(
            18,
            widget.isDialog ? 18 : 2,
            18,
            widget.isDialog ? 18 : 20,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '主页头像框',
                          style: Theme.of(context).textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.w700,
                              ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          logged
                              ? '适用于「我的」主页与资料页，切换后跨设备同步'
                              : '适用于「我的」主页，登录后自动同步到其他设备',
                          style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  if (widget.isDialog)
                    IconButton(
                      tooltip: '关闭',
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close_rounded, size: 20),
                    ),
                ],
              ),
              const SizedBox(height: 14),
              GridView.count(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                crossAxisCount: 2,
                crossAxisSpacing: 10,
                mainAxisSpacing: 10,
                childAspectRatio: 1.02,
                children: [
                  for (final spec in kAvatarFrames)
                    _FrameOptionCard(
                      spec: spec,
                      selected: selected == spec.id,
                      saving: _savingId == spec.id,
                      onTap: () => _select(spec.id),
                    ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

class _FrameOptionCard extends StatelessWidget {
  final AvatarFrameSpec spec;
  final bool selected;
  final bool saving;
  final VoidCallback onTap;

  const _FrameOptionCard({
    required this.spec,
    required this.selected,
    required this.saving,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final borderColor = selected
        ? cs.onSurface
        : cs.outlineVariant.withValues(alpha: 0.7);
    final bgColor = selected
        ? cs.onSurface.withValues(alpha: isDark ? 0.08 : 0.04)
        : (isDark ? K.nightAlt : cs.surface);

    return Material(
      color: bgColor,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: borderColor,
              width: selected ? 1.5 : 1.0,
            ),
          ),
          padding: const EdgeInsets.fromLTRB(10, 12, 10, 10),
          child: Stack(
            children: [
              Positioned.fill(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    SizedBox(
                      height: 70,
                      child: Center(
                        child: AccountAvatar(
                          size: 52,
                          nameFallback: Account.instance.user?.name ?? 'K',
                          frameOverride: spec.id,
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      spec.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      spec.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.5,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (selected || saving)
                Positioned(
                  top: 0,
                  right: 0,
                  child: saving
                      ? SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.8,
                            color: cs.onSurface,
                          ),
                        )
                      : Icon(
                          Icons.check_circle_rounded,
                          size: 18,
                          color: cs.onSurface,
                        ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
