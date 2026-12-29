import 'package:flutter/material.dart';

import '../theme.dart';
import 'app_logo.dart';

/// 公告和版本提示共用一个根路由。只有明确按下主按钮才返回 true。
Future<bool> showKNotice(
  BuildContext context, {
  required String category,
  required String title,
  required Widget body,
  required String accept,
  String? cancel,
  String? footnote,
  VoidCallback? onShown,
}) async {
  if (!context.mounted || ModalRoute.isCurrentOf(context) == false) {
    return false;
  }
  var reported = false;
  AppLifecycleListener? lifecycle;
  void reportAfterFrame(BuildContext ctx) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (reported || !ctx.mounted || ModalRoute.isCurrentOf(ctx) == false) {
        return;
      }
      final state = WidgetsBinding.instance.lifecycleState;
      if (state != null && state != AppLifecycleState.resumed) {
        lifecycle ??= AppLifecycleListener(
          onResume: () {
            reportAfterFrame(ctx);
            WidgetsBinding.instance.ensureVisualUpdate();
          },
        );
        return;
      }
      reported = true;
      onShown?.call();
    });
  }

  final result =
      await showDialog<bool>(
        context: context,
        useRootNavigator: true,
        barrierColor: const Color(0x800D0F18),
        builder: (ctx) {
          if (!reported && onShown != null) reportAfterFrame(ctx);
          return KNoticeDialog(
            category: category,
            title: title,
            body: body,
            accept: accept,
            cancel: cancel,
            footnote: footnote,
          );
        },
      ).whenComplete(() {
        lifecycle?.dispose();
        reported = true;
      });
  return result == true;
}

class KNoticeDialog extends StatelessWidget {
  const KNoticeDialog({
    super.key,
    required this.category,
    required this.title,
    required this.body,
    required this.accept,
    this.cancel,
    this.footnote,
  });

  final String category;
  final String title;
  final Widget body;
  final String accept;
  final String? cancel;
  final String? footnote;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final surface = theme.cardTheme.color ?? cs.surface;
    final edge = cs.onSurface.withValues(alpha: dark ? .14 : .08);
    final compact = MediaQuery.sizeOf(context).height < 430;
    final gutter = compact ? 18.0 : 23.0;
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(26),
      side: BorderSide(color: edge),
    );
    void close(bool value) {
      if (ModalRoute.isCurrentOf(context) == true) {
        Navigator.of(context).pop(value);
      }
    }

    return Dialog(
      elevation: 16,
      shadowColor: Colors.black38,
      surfaceTintColor: Colors.transparent,
      backgroundColor: surface,
      clipBehavior: Clip.antiAlias,
      insetPadding: EdgeInsets.symmetric(
        horizontal: 20,
        vertical: compact ? 12 : 30,
      ),
      constraints: const BoxConstraints(maxWidth: 410),
      shape: shape,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * (compact ? .93 : .8),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: Scrollbar(
                child: SingleChildScrollView(
                  child: Stack(
                    children: [
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        height: 152,
                        child: IgnorePointer(
                          child: CustomPaint(painter: _NightSky(dark)),
                        ),
                      ),
                      Padding(
                        padding: EdgeInsets.fromLTRB(
                          gutter,
                          compact ? 14 : 22,
                          gutter,
                          18,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                const ExcludeSemantics(
                                  child: AppLogo(size: 34, radius: 10),
                                ),
                                const SizedBox(width: 10),
                                Flexible(
                                  child: Text(
                                    'K酱  ·  $category',
                                    style: theme.textTheme.labelLarge?.copyWith(
                                      fontWeight: FontWeight.w600,
                                      letterSpacing: .7,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            SizedBox(height: compact ? 12 : 19),
                            Semantics(
                              header: true,
                              child: Text(
                                title,
                                style: theme.textTheme.titleLarge?.copyWith(
                                  fontSize: 23,
                                  height: 1.4,
                                  letterSpacing: .3,
                                ),
                              ),
                            ),
                            const SizedBox(height: 12),
                            body,
                            if (footnote != null) ...[
                              const SizedBox(height: 16),
                              Text(footnote!, style: theme.textTheme.bodySmall),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            Divider(height: 1, thickness: .7, color: edge),
            Padding(
              padding: EdgeInsets.symmetric(
                horizontal: gutter,
                vertical: compact ? 8 : 15,
              ),
              child: Row(
                children: [
                  if (cancel != null) ...[
                    Expanded(
                      flex: 2,
                      child: FilledButton.tonal(
                        style: _actionStyle(
                          cs.onSurface.withValues(alpha: .065),
                          cs.onSurface,
                        ),
                        onPressed: () => close(false),
                        child: Text(cancel!, textAlign: TextAlign.center),
                      ),
                    ),
                    const SizedBox(width: 12),
                  ],
                  Expanded(
                    flex: 3,
                    child: FilledButton(
                      style: _actionStyle(cs.primary, cs.onPrimary),
                      onPressed: () => close(true),
                      child: Text(accept, textAlign: TextAlign.center),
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

  ButtonStyle _actionStyle(Color fill, Color ink) => FilledButton.styleFrom(
    backgroundColor: fill,
    foregroundColor: ink,
    minimumSize: const Size(0, 48),
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
    textStyle: const TextStyle(
      fontFamily: K.sansFamily,
      fontFamilyFallback: K.sansFallback,
      fontSize: 14,
      fontWeight: FontWeight.w600,
    ),
  );
}

/// 从图标的雪夜配色取色，弧线和星芒只画在标题右上角。
class _NightSky extends CustomPainter {
  const _NightSky(this.dark);
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final ink = dark ? const Color(0xFFBDC8FF) : const Color(0xFF6D74AC);
    canvas.drawRect(
      rect,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(.75, -1),
          radius: 1.15,
          colors: [
            const Color(0xFFA5B9FF).withValues(alpha: dark ? .23 : .33),
            const Color(0xFFB9AAED).withValues(alpha: dark ? .10 : .15),
            const Color(0x00BAABEE),
          ],
        ).createShader(rect),
    );
    canvas.translate(size.width, 0);
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = .9
      ..color = ink.withValues(alpha: .24);
    for (final offset in [0.0, 13.0]) {
      canvas.drawPath(
        Path()
          ..moveTo(-142 + offset, -2)
          ..quadraticBezierTo(-73, 71 - offset, 4, 37 - offset),
        line,
      );
    }
    void star(double x, double y, double r) {
      canvas.drawPath(
        Path()
          ..moveTo(x, y - r)
          ..quadraticBezierTo(x, y, x + r * .84, y)
          ..quadraticBezierTo(x, y, x, y + r)
          ..quadraticBezierTo(x, y, x - r * .84, y)
          ..quadraticBezierTo(x, y, x, y - r),
        Paint()..color = ink.withValues(alpha: .86),
      );
    }

    star(-44, 35, 11);
    star(-78, 22, 5);
    star(-24, 58, 3.5);
  }

  @override
  bool shouldRepaint(_NightSky oldDelegate) => dark != oldDelegate.dark;
}
