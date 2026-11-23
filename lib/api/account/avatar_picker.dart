/// 头像选择：移动端走相册，Windows 走系统文件选择器。
///
/// 原生侧已经做了：解码 → 居中方形裁切 → 缩到 256×256 → JPEG 88 压缩，
/// 所以回到 Dart 的是一张 20~40KB 的小图，直接 PUT 给账号服务。
library;

import 'dart:io';

import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/services.dart';
import 'package:image/image.dart' as image;

class AvatarPicker {
  static const _channel = MethodChannel('me.koyome.kchan/account');

  /// 返回 null 表示用户取消（或平台不支持）
  static Future<Uint8List?> pick() async {
    if (Platform.isWindows) {
      final path = await _channel.invokeMethod<String>('pickAvatarFile');
      if (path == null || path.isEmpty) return null;
      return compute(_prepareWindowsAvatar, path);
    }
    if (!Platform.isAndroid && !Platform.isIOS) return null;
    try {
      final r = await _channel.invokeMethod<Uint8List>('pickAvatar');
      if (r == null || r.isEmpty) return null;
      return r;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }
}

Future<Uint8List> _prepareWindowsAvatar(String path) async {
  const maxBytes = 16 * 1024 * 1024;
  final file = await File(path).open();
  final Uint8List bytes;
  try {
    bytes = await file.read(maxBytes + 1);
  } finally {
    await file.close();
  }
  if (bytes.length > maxBytes) throw const FormatException('头像图片不能超过 16 MB');
  final decoder = image.findDecoderForData(bytes);
  if (decoder is! image.JpegDecoder &&
      decoder is! image.PngDecoder &&
      decoder is! image.WebPDecoder) {
    throw const FormatException('请选择 JPG、PNG 或 WebP 图片');
  }
  final info = decoder!.startDecode(bytes);
  if (info == null || info.width * info.height > 25 * 1000 * 1000) {
    throw const FormatException('图片无效或超过 2500 万像素');
  }
  final decoded = decoder.decodeFrame(0);
  if (decoded == null) throw const FormatException('无法读取此图片');
  final avatar = image.copyResizeCropSquare(
    image.bakeOrientation(decoded),
    size: 256,
    interpolation: image.Interpolation.linear,
  );
  return image.encodeJpg(avatar, quality: 88);
}
