import 'dart:io' show Platform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;

class SolarIcon extends StatelessWidget {
  const SolarIcon(
    this.name, {
    super.key,
    required this.fallback,
    this.color,
    this.size = 22,
  });

  final String name;
  final IconData fallback;
  final Color? color;
  final double size;

  @override
  Widget build(BuildContext context) {
    if (!Platform.isAndroid) return Icon(fallback, size: size, color: color);
    return Image(
      image: ExactAssetImage(
        'assets/android/solar/$name.png',
        bundle: rootBundle,
        scale: 4,
      ),
      width: size,
      height: size,
      color: color ?? IconTheme.of(context).color,
      excludeFromSemantics: true,
      errorBuilder: (_, _, _) => Icon(fallback, size: size, color: color),
    );
  }
}
