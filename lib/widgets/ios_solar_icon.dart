import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';

class IosSolarIcon extends StatelessWidget {
  const IosSolarIcon(
    this.name, {
    super.key,
    required this.fallback,
    required this.size,
    this.label,
  });

  final String name;
  final IconData fallback;
  final double size;
  final String? label;

  @override
  Widget build(BuildContext context) {
    if (kIsWeb || !Platform.isIOS) {
      return Icon(
        fallback,
        size: size,
        color: Colors.white,
        semanticLabel: label,
      );
    }
    return Image.asset(
      'assets/ios/solar/$name.png',
      width: size,
      height: size,
      color: Colors.white,
      semanticLabel: label,
      errorBuilder: (_, _, _) =>
          Icon(fallback, size: size, color: Colors.white),
    );
  }
}
