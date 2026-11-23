import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show rootBundle;

/// 应用 Logo（设置页「关于」用，和桌面图标同一张图）。
///
/// 为什么不用 `Image.asset`：
///   本项目的 APK 走**手工资产阶段**（`build_assets.py`），`AssetManifest.bin`
///   是脚本自己编码的；实测 `Image.asset` 在真机上会直接走 `errorBuilder`
///   （拿不到资产），而 `rootBundle.loadString/load` 这类**按 key 直接读**的方式
///   完全正常（规则库 JSON 就是这么读的）。
/// 所以这里用 `rootBundle.load` + `Image.memory`，绕开 manifest，稳且零依赖。
class AppLogo extends StatefulWidget {
  final double size;
  final double radius;

  const AppLogo({super.key, this.size = 42, this.radius = 11});

  static const String assetPath = 'assets/icon/app_icon.png';

  /// 进程内只读一次
  static Future<Uint8List?>? _cache;

  static Future<Uint8List?> _load() {
    _cache ??= () async {
      try {
        final data = await rootBundle.load(assetPath);
        return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      } catch (_) {
        return null;
      }
    }();
    return _cache!;
  }

  @override
  State<AppLogo> createState() => _AppLogoState();
}

class _AppLogoState extends State<AppLogo> {
  @override
  Widget build(BuildContext context) {
    final fallback = Container(
      width: widget.size,
      height: widget.size,
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.primary,
        borderRadius: BorderRadius.circular(widget.radius),
      ),
      alignment: Alignment.center,
      child: Text(
        'K',
        style: TextStyle(
          color: Colors.white,
          fontSize: widget.size * 0.57,
          fontWeight: FontWeight.w700,
          height: 1.1,
        ),
      ),
    );

    return FutureBuilder<Uint8List?>(
      future: AppLogo._load(),
      builder: (context, snap) {
        final bytes = snap.data;
        if (bytes == null || bytes.isEmpty) return fallback;
        return ClipRRect(
          borderRadius: BorderRadius.circular(widget.radius),
          child: Image.memory(
            bytes,
            width: widget.size,
            height: widget.size,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder: (_, __, ___) => fallback,
          ),
        );
      },
    );
  }
}
