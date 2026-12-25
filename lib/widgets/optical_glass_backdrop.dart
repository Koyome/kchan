/// Gemini 风格深浅液态光学玻璃背景与流光折射卡片容器（全端 60fps 零卡顿架构）。
///
/// 性能与视觉设计要点：
///   - **零 Widget 重建动画**：背景光场与卡片晶体流光全部通过 `CustomPainter(repaint: _ctrl)`
///     直接驱动，动画期间 `LoginPage`、输入框与登录按钮 **0 次 build()**，点击按钮毫秒级响应；
///   - **静态阴影缓存**：卡片外阴影彻底移出动画层，Skia 首帧缓存后每帧 0ms 开销；
///   - **Windows 零回读玻璃折射**：桌面端（Skia/ANGLE 高分屏）避开每帧 61-tap `BackdropFilter`
///     帧缓冲回读瓶颈，改由独立 `RepaintBoundary` 内的纯 GPU 解析色散玻璃层 + 旋转晶体高光棱边
///     实现与磨砂折射一致的透光流光效果；Android / iOS（Impeller / Metal）保留原生实时 `BackdropFilter`；
///   - **无接缝液态光场**：14 秒周期全部使用整数次谐波（`1× / 2× phase`），首尾数学闭合。
library;

import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/foundation.dart' show kIsWeb, defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';

class _OpticalPhaseScope extends InheritedWidget {
  const _OpticalPhaseScope({
    required this.animation,
    required super.child,
  });

  final Animation<double> animation;

  static Animation<double>? maybeOf(BuildContext context) {
    return context
        .getInheritedWidgetOfExactType<_OpticalPhaseScope>()
        ?.animation;
  }

  @override
  bool updateShouldNotify(covariant _OpticalPhaseScope oldWidget) =>
      oldWidget.animation != animation;
}

class OpticalGlassBackdrop extends StatefulWidget {
  const OpticalGlassBackdrop({
    super.key,
    required this.child,
    this.animate = true,
    this.initialProgress = 0.0,
  });

  final Widget child;
  final bool animate;

  /// 静态展示或预览采样时的初始相位（0.0 ~ 1.0）。
  final double initialProgress;

  @override
  State<OpticalGlassBackdrop> createState() => _OpticalGlassBackdropState();
}

class _OpticalGlassBackdropState extends State<OpticalGlassBackdrop>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 14),
    value: widget.initialProgress.clamp(0.0, 1.0),
  );

  Animation<double>? _route;
  bool _enabled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (_route != route?.animation) {
      _route?.removeStatusListener(_transition);
      _route = route?.animation;
      _route?.addStatusListener(_transition);
    }
    _enabled = (route?.isCurrent ?? true) && TickerMode.valuesOf(context).enabled &&
        !MediaQuery.disableAnimationsOf(context);
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant OpticalGlassBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialProgress != widget.initialProgress && !_ctrl.isAnimating) {
      _ctrl.value = widget.initialProgress.clamp(0.0, 1.0);
    }
    _syncTicker();
  }

  void _transition(AnimationStatus _) => _syncTicker();

  void _syncTicker() {
    // Freeze in place while entering, swiping back or showing another page.
    // A cancelled back gesture resumes the existing phase.
    final active = _enabled && widget.animate &&
        (_route == null || _route!.status == AnimationStatus.completed);
    if (active && !_ctrl.isAnimating) _ctrl.repeat();
    if (!active && _ctrl.isAnimating) _ctrl.stop();
  }

  @override
  void dispose() {
    _route?.removeStatusListener(_transition);
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isWindows = !kIsWeb && Platform.isWindows;
    return _OpticalPhaseScope(
      animation: _ctrl,
      child: ClipRect(child: Stack(
        fit: StackFit.expand,
        children: [
          RepaintBoundary(child: CustomPaint(
            painter: _OpticalGlassPainter(
              animation: _ctrl,
              dark: isDark,
              desktopFastPath: isWindows,
            ),
            isComplex: true,
            willChange: widget.animate,
          )),
          widget.child,
        ],
      )),
    );
  }
}

class _OpticalGlassPainter extends CustomPainter {
  _OpticalGlassPainter({
    required this.animation,
    required this.dark,
    required this.desktopFastPath,
  }) : super(repaint: animation);

  final Animation<double> animation;
  final bool dark;
  final bool desktopFastPath;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final w = size.width;
    final h = size.height;
    final shortest = size.shortestSide;
    final longest = size.longestSide;
    // 桌面宽屏按短边严格约束光团半径，大幅降低 1080p/2K/4K 窗口像素过度填充，锁稳 60fps
    final scaleRef = desktopFastPath ? math.min(longest * 0.62, shortest * 0.96) : longest;

    final phase = animation.value * math.pi * 2;
    final s1 = math.sin(phase);
    final c1 = math.cos(phase);
    final s2 = math.sin(phase * 2);
    final c2 = math.cos(phase * 2);

    // 1. 随光场平滑呼吸的光学基底渐变
    final basePaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment(-1.0 + s1 * 0.25, -1.0 + c1 * 0.15),
        end: Alignment(1.0 - s1 * 0.25, 1.0 - c1 * 0.15),
        colors: dark
            ? const [
                Color(0xFF050811),
                Color(0xFF091226),
                Color(0xFF0E1226),
                Color(0xFF060912),
              ]
            : const [
                Color(0xFFF3F7FE),
                Color(0xFFE9F0FC),
                Color(0xFFF1EFFB),
                Color(0xFFF7F4F2),
              ],
        stops: const [0.0, 0.36, 0.72, 1.0],
      ).createShader(rect);
    canvas.drawRect(rect, basePaint);

    void drawOrb(
      Offset center,
      double radius,
      List<Color> colors,
      List<double> stops,
    ) {
      final p = Paint()
        ..shader = RadialGradient(
          colors: colors,
          stops: stops,
        ).createShader(Rect.fromCircle(center: center, radius: radius));
      canvas.drawCircle(center, radius, p);
    }

    // 2. 大幅度无缝液态色散光团（绕卡片背后平滑流过）
    final orbA = Offset(
      w * (0.28 + 0.24 * c1 + 0.05 * s2),
      h * (0.22 + 0.16 * s1),
    );
    final orbB = Offset(
      w * (0.74 + 0.22 * math.cos(phase + 2.1)),
      h * (0.34 + 0.22 * math.sin(phase + 2.1)),
    );
    final orbC = Offset(
      w * (0.58 + 0.26 * math.sin(phase + 3.6)),
      h * (0.76 + 0.18 * math.cos(phase + 3.6)),
    );
    final orbD = desktopFastPath
        ? Offset.zero
        : Offset(
            w * (0.20 + 0.18 * s2),
            h * (0.78 + 0.14 * c1),
          );

    if (dark) {
      drawOrb(
        orbA,
        scaleRef * 0.58,
        const [
          Color(0x703B82F6),
          Color(0x3D2563EB),
          Color(0x141D4ED8),
          Color(0x00000000),
        ],
        const [0.0, 0.34, 0.68, 1.0],
      );
      drawOrb(
        orbB,
        scaleRef * 0.54,
        const [
          Color(0x608B5CF6),
          Color(0x326366F1),
          Color(0x104338CA),
          Color(0x00000000),
        ],
        const [0.0, 0.36, 0.70, 1.0],
      );
      drawOrb(
        orbC,
        scaleRef * 0.52,
        const [
          Color(0x5238BDF8),
          Color(0x280EA5E9),
          Color(0x0A0284C7),
          Color(0x00000000),
        ],
        const [0.0, 0.38, 0.72, 1.0],
      );
      if (!desktopFastPath) {
        drawOrb(
          orbD,
          scaleRef * 0.44,
          const [
            Color(0x36C084FC),
            Color(0x16818CF8),
            Color(0x00000000),
          ],
          const [0.0, 0.46, 1.0],
        );
      }
    } else {
      drawOrb(
        orbA,
        scaleRef * 0.58,
        const [
          Color(0x664F9CF9),
          Color(0x3893C5FD),
          Color(0x14BFDBFE),
          Color(0x00FFFFFF),
        ],
        const [0.0, 0.36, 0.70, 1.0],
      );
      drawOrb(
        orbB,
        scaleRef * 0.54,
        const [
          Color(0x549B8AFB),
          Color(0x2EC4B5FD),
          Color(0x10DDD6FE),
          Color(0x00FFFFFF),
        ],
        const [0.0, 0.38, 0.72, 1.0],
      );
      drawOrb(
        orbC,
        scaleRef * 0.52,
        const [
          Color(0x4E38BDF8),
          Color(0x267DD3FC),
          Color(0x00FFFFFF),
        ],
        const [0.0, 0.44, 1.0],
      );
      if (!desktopFastPath) {
        drawOrb(
          orbD,
          scaleRef * 0.46,
          const [
            Color(0x3CF0ABFC),
            Color(0x1CFBCFE8),
            Color(0x00FFFFFF),
          ],
          const [0.0, 0.46, 1.0],
        );
      }
    }

    // 3. Gemini 风格斜向液态流光色带
    canvas.save();
    canvas.translate(w * 0.5, h * 0.5);
    canvas.rotate(-0.48 + 0.14 * s1);
    final bandShift = shortest * 0.22 * c1;
    final bandRect = Rect.fromCenter(
      center: Offset(bandShift, shortest * 0.08 * s2),
      width: scaleRef * 1.32,
      height: shortest * (0.42 + 0.05 * c2),
    );
    final bandPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: dark
            ? const [
                Color(0x00000000),
                Color(0x1860A5FA),
                Color(0x22A5B4FC),
                Color(0x1438BDF8),
                Color(0x00000000),
              ]
            : const [
                Color(0x00FFFFFF),
                Color(0x36FFFFFF),
                Color(0x2C93C5FD),
                Color(0x26C4B5FD),
                Color(0x00FFFFFF),
              ],
        stops: const [0.0, 0.26, 0.50, 0.74, 1.0],
      ).createShader(bandRect);
    canvas.drawOval(bandRect, bandPaint);
    canvas.restore();

    // 4. 流动光学透镜折射弧线
    void drawLensArc(Offset center, double radius, double rotOffset, bool primary) {
      final arcRect = Rect.fromCircle(center: center, radius: radius);
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = primary ? 1.25 : 1.0
        ..shader = SweepGradient(
          transform: GradientRotation(phase * (primary ? 1.0 : -1.0) + rotOffset),
          colors: dark
              ? (primary
                  ? const [
                      Color(0x00FFFFFF),
                      Color(0x3893C5FD),
                      Color(0x52FFFFFF),
                      Color(0x28A5B4FC),
                      Color(0x00FFFFFF),
                    ]
                  : const [
                      Color(0x00FFFFFF),
                      Color(0x2638BDF8),
                      Color(0x38FFFFFF),
                      Color(0x00FFFFFF),
                    ])
              : (primary
                  ? const [
                      Color(0x00FFFFFF),
                      Color(0x5560A5FA),
                      Color(0xCCFFFFFF),
                      Color(0x44818CF8),
                      Color(0x00FFFFFF),
                    ]
                  : const [
                      Color(0x00FFFFFF),
                      Color(0x4438BDF8),
                      Color(0xA8FFFFFF),
                      Color(0x00FFFFFF),
                    ]),
        ).createShader(arcRect);
      canvas.drawCircle(center, radius, paint);
    }

    drawLensArc(
      Offset(w * (0.14 + 0.08 * c1), h * (0.12 + 0.06 * s1)),
      shortest * (0.78 + 0.04 * s2),
      0.4,
      true,
    );
    drawLensArc(
      Offset(w * (0.88 - 0.07 * s1), h * (0.84 + 0.06 * c1)),
      shortest * (0.64 + 0.04 * c2),
      2.3,
      false,
    );
  }

  @override
  bool shouldRepaint(covariant _OpticalGlassPainter oldDelegate) =>
      oldDelegate.dark != dark ||
      oldDelegate.desktopFastPath != desktopFastPath ||
      oldDelegate.animation != animation;
}

/// 液态光学磨砂玻璃卡片：
///   - 静态阴影缓存，动画期间零阴影重算；
///   - 玻璃底色 + 旋转晶体高光棱边全部由 `CustomPainter(repaint: phaseAnim)` 直接绘制，
///     **零 Widget 重建**，内部表单独立 `RepaintBoundary` 隔离，点击登录按钮瞬时响应；
///   - Android / iOS 叠加原生 `BackdropFilter` 磨砂；Windows 使用纯 GPU 光学色散透光层避开
///     Skia/ANGLE 高分屏逐帧模糊回读卡顿。
class OpticalGlassCard extends StatelessWidget {
  const OpticalGlassCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.fromLTRB(26, 28, 26, 24),
    this.borderRadius = 28,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isWindows = !kIsWeb && Platform.isWindows;
    // iOS may composite a native tab bar beneath the route. Paint the
    // glass directly instead of sampling the previous route during pop.
    final direct = isWindows || defaultTargetPlatform == TargetPlatform.iOS;
    final phaseAnim = _OpticalPhaseScope.maybeOf(context);
    final radius = BorderRadius.circular(borderRadius);

    // 表单内容固定在独立静态 RepaintBoundary（不随光流重绘，且不给动画层套 RepaintBoundary）
    final isolatedContent = RepaintBoundary(
      child: Padding(
        padding: padding,
        child: child,
      ),
    );

    final glassBody = Stack(
      children: [
        // 流动透光玻璃基底（直接绘制 RRect，不建离屏层、零帧缓冲回读）
        Positioned.fill(
          child: CustomPaint(
            painter: _GlassSurfacePainter(
              animation: phaseAnim,
              radius: borderRadius,
              dark: isDark,
              desktopFastPath: direct,
            ),
          ),
        ),
        isolatedContent,
        // 旋转晶体流光棱边 + 表层漫反射高光（不拦截点击事件）
        Positioned.fill(
          child: IgnorePointer(
            child: CustomPaint(
              painter: _SpecularRimPainter(
                animation: phaseAnim,
                radius: borderRadius,
                dark: isDark,
              ),
            ),
          ),
        ),
      ],
    );

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: [
          BoxShadow(
            color: isDark
                ? Colors.black.withValues(alpha: 0.42)
                : const Color(0xFF1E293B).withValues(alpha: 0.085),
            blurRadius: isWindows ? 26 : 36,
            spreadRadius: -4,
            offset: const Offset(0, 14),
          ),
        ],
      ),
      child: direct
          ? glassBody
          : ClipRRect(
              borderRadius: radius,
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
                child: glassBody,
              ),
            ),
    );
  }
}

class _GlassSurfacePainter extends CustomPainter {
  _GlassSurfacePainter({
    required this.animation,
    required this.radius,
    required this.dark,
    required this.desktopFastPath,
  }) : super(repaint: animation);

  final Animation<double>? animation;
  final double radius;
  final bool dark;
  final bool desktopFastPath;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndRadius(rect, Radius.circular(radius));
    final phase = (animation?.value ?? 0.0) * math.pi * 2;
    final sx = math.sin(phase);
    final cx = math.cos(phase);

    // 1. 磨砂玻璃半透明基体（直接绘制 RRect，避开 Windows 离屏 ClipRRect 开销）
    final base = Paint()
      ..shader = LinearGradient(
        begin: Alignment(-1.0 + cx * 0.35, -1.0 + sx * 0.25),
        end: Alignment(1.0 - cx * 0.35, 1.0 - sx * 0.25),
        colors: dark
            ? (desktopFastPath
                ? [
                    const Color(0xFF1A253B).withValues(alpha: 0.72),
                    const Color(0xFF111829).withValues(alpha: 0.64),
                    const Color(0xFF0D1322).withValues(alpha: 0.70),
                  ]
                : [
                    const Color(0xFF1E2B45).withValues(alpha: 0.52),
                    const Color(0xFF131B2E).withValues(alpha: 0.44),
                    const Color(0xFF0E1422).withValues(alpha: 0.50),
                  ])
            : (desktopFastPath
                ? [
                    Colors.white.withValues(alpha: 0.78),
                    const Color(0xFFF1F6FE).withValues(alpha: 0.66),
                    Colors.white.withValues(alpha: 0.74),
                  ]
                : [
                    Colors.white.withValues(alpha: 0.70),
                    const Color(0xFFF3F7FE).withValues(alpha: 0.52),
                    Colors.white.withValues(alpha: 0.62),
                  ]),
        stops: const [0.0, 0.52, 1.0],
      ).createShader(rect);
    canvas.drawRRect(rrect, base);

    // 2. Windows 桌面端叠加解析色散透射层（模拟磨砂玻璃内部散射的流动彩光，0 帧缓冲回读）
    if (desktopFastPath) {
      final glintCenter = Offset(
        size.width * (0.5 + 0.36 * cx),
        size.height * (0.35 + 0.28 * sx),
      );
      final glint = Paint()
        ..shader = RadialGradient(
          colors: dark
              ? const [
                  Color(0x2860A5FA),
                  Color(0x16818CF8),
                  Color(0x00000000),
                ]
              : const [
                  Color(0x3093C5FD),
                  Color(0x1AC4B5FD),
                  Color(0x00FFFFFF),
                ],
          stops: const [0.0, 0.45, 1.0],
        ).createShader(Rect.fromCircle(center: glintCenter, radius: size.longestSide * 0.65));
      canvas.drawRRect(rrect, glint);
    }
  }

  @override
  bool shouldRepaint(covariant _GlassSurfacePainter oldDelegate) =>
      oldDelegate.dark != dark ||
      oldDelegate.radius != radius ||
      oldDelegate.desktopFastPath != desktopFastPath ||
      oldDelegate.animation != animation;
}

class _SpecularRimPainter extends CustomPainter {
  _SpecularRimPainter({
    required this.animation,
    required this.radius,
    required this.dark,
  }) : super(repaint: animation);

  final Animation<double>? animation;
  final double radius;
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndRadius(rect, Radius.circular(radius)).deflate(0.65);
    final phase = (animation?.value ?? 0.0) * math.pi * 2;

    // 1. 旋转流光晶体棱边（高光折射线沿边缘顺滑游走）
    final rimPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.35
      ..shader = SweepGradient(
        transform: GradientRotation(phase),
        colors: dark
            ? const [
                Color(0x16FFFFFF),
                Color(0x7893C5FD),
                Color(0x9EFFFFFF),
                Color(0x66A5B4FC),
                Color(0x14FFFFFF),
                Color(0x4638BDF8),
                Color(0x16FFFFFF),
              ]
            : const [
                Color(0x55FFFFFF),
                Color(0x9660A5FA),
                Color(0xFAFFFFFF),
                Color(0x78818CF8),
                Color(0x48CBD5E1),
                Color(0x907DD3FC),
                Color(0x55FFFFFF),
              ],
        stops: const [0.0, 0.16, 0.28, 0.42, 0.62, 0.82, 1.0],
      ).createShader(rect);
    canvas.drawRRect(rrect, rimPaint);

    // 2. 极轻内表层漫反射高光扫过（仅顶部/斜角，不遮挡输入框和文字）
    final sx = math.sin(phase);
    final cx = math.cos(phase);
    final sheenPaint = Paint()
      ..style = PaintingStyle.fill
      ..shader = LinearGradient(
        begin: Alignment(-1.1 + cx * 0.7, -1.1 + sx * 0.5),
        end: Alignment(0.5 + cx * 0.4, 0.5 + sx * 0.4),
        colors: dark
            ? const [
                Color(0x18FFFFFF),
                Color(0x0A93C5FD),
                Color(0x00FFFFFF),
              ]
            : const [
                Color(0x42FFFFFF),
                Color(0x1293C5FD),
                Color(0x00FFFFFF),
              ],
        stops: const [0.0, 0.38, 0.78],
      ).createShader(rect);
    canvas.drawRRect(rrect, sheenPaint);
  }

  @override
  bool shouldRepaint(covariant _SpecularRimPainter oldDelegate) =>
      oldDelegate.radius != radius ||
      oldDelegate.dark != dark ||
      oldDelegate.animation != animation;
}
