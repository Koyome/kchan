import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

/// Snapshot a poster using the image provider the app already uses to display it.
Future<Uint8List?> readPlaybackArtwork(ImageProvider provider) async {
  final stream = provider.resolve(ImageConfiguration.empty);
  final loaded = Completer<ImageInfo?>();
  final listener = ImageStreamListener(
    (image, _) {
      if (loaded.isCompleted) {
        image.dispose();
      } else {
        loaded.complete(image);
      }
    },
    onError: (_, _) {
      if (!loaded.isCompleted) loaded.complete(null);
    },
  );
  stream.addListener(listener);
  ImageInfo? image;
  try {
    image = await loaded.future.timeout(
      const Duration(seconds: 4),
      onTimeout: () {
        loaded.complete(null);
        return null;
      },
    );
    final bytes = await image?.image.toByteData(format: ui.ImageByteFormat.png);
    if (bytes == null) return null;
    return bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes);
  } finally {
    stream.removeListener(listener);
    image?.dispose();
  }
}
