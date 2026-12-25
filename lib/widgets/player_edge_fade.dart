import 'dart:math' as math;
import 'package:flutter/material.dart';

/// Feather both picture edges below the comments, without copying video
/// textures or blurring the controls. A letterboxed frame has no side fade.
class PlayerEdgeFade extends StatelessWidget {
  const PlayerEdgeFade({
    super.key,
    required this.visible,
    required this.sideWidth,
  });

  final bool visible;
  final double sideWidth;

  static double measure(Size viewport, double pictureRatio, double frameRatio) {
    if (!pictureRatio.isFinite ||
        pictureRatio <= 0 ||
        !frameRatio.isFinite ||
        frameRatio <= 0 ||
        viewport.isEmpty) {
      return 0;
    }
    final frameHeight = math.min(viewport.height, viewport.width / frameRatio);
    final width = frameHeight * math.min(pictureRatio, frameRatio);
    return math.max(0, (viewport.width - width) / 2);
  }

  @override
  Widget build(BuildContext context) {
    if (sideWidth < 1) return const SizedBox.shrink();
    return IgnorePointer(
      child: AnimatedOpacity(
        opacity: visible ? 1 : 0,
        duration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
        child: CustomPaint(painter: _EdgePainter(sideWidth)),
      ),
    );
  }
}

class _EdgePainter extends CustomPainter {
  const _EdgePainter(this.side);
  final double side;

  @override
  void paint(Canvas canvas, Size size) {
    final overlap = math.min(88.0, (size.width - 2 * side) * .115);
    if (overlap <= 0) return;
    final span = side + overlap;
    final edge = side / span;
    for (final left in [true, false]) {
      final rect = Rect.fromLTWH(
        left ? 0 : size.width - span,
        0,
        span,
        size.height,
      );
      final gradient = LinearGradient(
        begin: left ? Alignment.centerLeft : Alignment.centerRight,
        end: left ? Alignment.centerRight : Alignment.centerLeft,
        colors: const [
          Color(0xff040509),
          Color(0xff10131a),
          Color(0xff191d25),
          Color(0x94191d25),
          Color(0x24191d25),
          Color(0x00191d25),
        ],
        stops: [
          0,
          edge * .58,
          edge,
          edge + (1 - edge) * .32,
          edge + (1 - edge) * .72,
          1,
        ],
      );
      canvas.drawRect(rect, Paint()..shader = gradient.createShader(rect));
    }
  }

  @override
  bool shouldRepaint(_EdgePainter oldDelegate) => oldDelegate.side != side;
}
