import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../theme.dart';

final _sweep = _SweepClock();

class _SweepClock extends ChangeNotifier {
  static const _period = Duration(milliseconds: 1650);
  late final Ticker _ticker = Ticker((elapsed) {
    progress =
        (elapsed.inMicroseconds % _period.inMicroseconds) /
        _period.inMicroseconds;
    notifyListeners();
  });

  double progress = 0;

  @override
  void addListener(VoidCallback listener) {
    super.addListener(listener);
    if (!_ticker.isActive) _ticker.start();
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (!hasListeners) {
      _ticker.stop();
      progress = 0;
    }
  }

  ui.Shader shader(Rect bounds, Color highlight) {
    final halfBand = bounds.width * .23;
    // Both ends of the loop put the entire band just outside the placeholder.
    final center =
        bounds.left - halfBand + (bounds.width + 2 * halfBand) * progress;
    final y = bounds.center.dy;
    return ui.Gradient.linear(
      Offset(center - halfBand, y),
      Offset(center + halfBand, y),
      [
        highlight.withValues(alpha: 0),
        highlight,
        highlight.withValues(alpha: 0),
      ],
      const [0, .5, 1],
    );
  }
}

bool _animateSweep(BuildContext context) =>
    !MediaQuery.disableAnimationsOf(context) &&
    TickerMode.valuesOf(context).enabled;

Color _skeletonBase(ColorScheme colors) =>
    Color.alphaBlend(colors.onSurface.withValues(alpha: .09), colors.surface);

/// A single sweep for all the placeholder shapes in [child].
class KShimmer extends StatelessWidget {
  const KShimmer({super.key, required this.child, this.highlight});

  final Widget child;
  final Color? highlight;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final band = highlight ?? colors.onSurface.withValues(alpha: .09);
    if (!_animateSweep(context)) return child;
    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: _sweep,
        child: child,
        builder: (context, child) => ShaderMask(
          blendMode: BlendMode.srcATop,
          shaderCallback: (bounds) => _sweep.shader(bounds, band),
          child: child,
        ),
      ),
    );
  }
}

/// Paints the whole cover placeholder directly, without a shader mask layer.
class KCoverSkeleton extends StatelessWidget {
  const KCoverSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return SizedBox.expand(
      child: CustomPaint(
        painter: _CoverSweepPainter(
          _skeletonBase(colors),
          colors.onSurface.withValues(alpha: .09),
          _animateSweep(context),
        ),
      ),
    );
  }
}

class _CoverSweepPainter extends CustomPainter {
  _CoverSweepPainter(this.base, this.highlight, this.animate)
    : super(repaint: animate ? _sweep : null);

  final Color base;
  final Color highlight;
  final bool animate;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    canvas.drawRect(rect, Paint()..color = base);
    if (animate) {
      canvas.drawRect(rect, Paint()..shader = _sweep.shader(rect, highlight));
    }
  }

  @override
  bool shouldRepaint(_CoverSweepPainter oldDelegate) =>
      oldDelegate.base != base ||
      oldDelegate.highlight != highlight ||
      oldDelegate.animate != animate;
}

class KSkeletonBlock extends StatelessWidget {
  const KSkeletonBlock({super.key, this.width, this.height, this.radius = 6});

  final double? width;
  final double? height;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final base = _skeletonBase(colors);
    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: base,
        borderRadius: BorderRadius.circular(radius),
      ),
    );
  }
}

class KPosterSkeleton extends StatelessWidget {
  const KPosterSkeleton({
    super.key,
    required this.width,
    this.hasMetadata = false,
  });

  final double width;
  final bool hasMetadata;

  @override
  Widget build(BuildContext context) => KShimmer(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Expanded(
          child: KSkeletonBlock(width: double.infinity, radius: 9),
        ),
        const SizedBox(height: 7),
        KSkeletonBlock(width: width * .85, height: 10),
        const SizedBox(height: 5),
        KSkeletonBlock(width: width * .56, height: 9),
        if (hasMetadata) ...[
          const SizedBox(height: 6),
          KSkeletonBlock(width: width * .42, height: 7),
        ],
        const SizedBox(height: 4),
      ],
    ),
  );
}

class KListSkeleton extends StatelessWidget {
  const KListSkeleton({super.key, this.rows = 3});

  final int rows;

  @override
  Widget build(BuildContext context) => Semantics(
    label: '正在加载内容',
    child: KShimmer(
      child: Column(
        children: [
          for (var i = 0; i < rows; i++)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Row(
                children: [
                  KSkeletonBlock(width: 34, height: 34, radius: 9),
                  SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        FractionallySizedBox(
                          widthFactor: .75,
                          child: KSkeletonBlock(height: 12),
                        ),
                        SizedBox(height: 7),
                        FractionallySizedBox(
                          widthFactor: .48,
                          child: KSkeletonBlock(height: 9),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    ),
  );
}

/// Compact feedback for actions, and a larger K mark for playback.
class KLoadingMark extends StatelessWidget {
  const KLoadingMark({
    super.key,
    this.size = 20,
    this.color,
    this.strokeWidth = 2,
    this.label = '加载中',
  });

  final double size;
  final Color? color;
  final double strokeWidth;
  final String label;

  @override
  Widget build(BuildContext context) {
    if (!useAndroidPresentation) {
      return CircularProgressIndicator(strokeWidth: strokeWidth, color: color);
    }
    final colors = Theme.of(context).colorScheme;
    final ink = color ?? colors.onSurface;
    return Semantics(
      label: label,
      child: Center(
        widthFactor: 1,
        heightFactor: 1,
        child: KShimmer(
          highlight: (ink.computeLuminance() < .4 ? Colors.white : Colors.black)
              .withValues(alpha: .48),
          child: CustomPaint(
            size: Size.square(size),
            painter: _KMarkPainter(ink),
          ),
        ),
      ),
    );
  }
}

class _KMarkPainter extends CustomPainter {
  const _KMarkPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final side = size.shortestSide;
    final origin = Offset((size.width - side) / 2, (size.height - side) / 2);
    Offset at(double x, double y) => origin + Offset(side * x, side * y);
    final pen = Paint()
      ..color = color.withValues(alpha: .9)
      ..strokeWidth = side * .14
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(at(.26, .16), at(.26, .84), pen);
    canvas.drawLine(at(.32, .53), at(.72, .18), pen);
    canvas.drawLine(at(.48, .42), at(.77, .83), pen);
  }

  @override
  bool shouldRepaint(_KMarkPainter oldDelegate) => oldDelegate.color != color;
}
