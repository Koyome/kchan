import 'dart:async';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

/// Bangumi's sticker numbering is not the image file numbering.
/// See bangumi/frontend packages/utils/stickers.ts.
String? bangumiStickerPath(String code) {
  const faces = [
    '(=A=)',
    '(=w=)',
    '(-w=)',
    '(S_S)',
    '(=v=)',
    '(@_@)',
    '(=W=)',
    '(TAT)',
    '(T_T)',
    "(='=)",
    '(=3=)',
    "(= =')",
    '(=///=)',
    '(=.,=)',
    '(:P)',
    '(LOL)',
  ];
  final face = faces.indexOf(code);
  if (face >= 0) return '/img/smiles/${face + 1}.gif';
  final match = _sticker.firstMatch(code);
  if (match == null) return null;
  final n = int.parse(match[2]!);
  if (n == 0) return null;
  final family = match[1]!.toLowerCase();
  String pad(int value) => value.toString().padLeft(2, '0');
  const animated = {500, 501, 505, 515, 516, 517, 518, 519, 521, 522, 523};
  if (family != 'bgm') {
    if (n > 118 || (family == 'musume' && (n == 97 || n == 98))) return null;
    return '/img/smiles/$family/${family}_${pad(n)}.gif';
  }
  if (n <= 23) {
    return '/img/smiles/bgm/${pad(n)}.${n == 11 || n == 23 ? 'gif' : 'png'}';
  }
  if (n <= 125) return '/img/smiles/tv/${pad(n - 23)}.gif';
  if (n >= 200 && n <= 238) return '/img/smiles/tv_vs/bgm_$n.png';
  if (n >= 500 && n <= 529) {
    return '/img/smiles/tv_500/bgm_$n.${animated.contains(n) ? 'gif' : 'png'}';
  }
  return null;
}

final _sticker = RegExp(
  r'^\((bgm|musume|blake)_?([0-9]{1,4})\)$',
  caseSensitive: false,
);
final _domain = RegExp(r'^(?:[a-z0-9][a-z0-9-]*\.)+[a-z]{2,63}$');

/// Comments can link to third-party hosts. Only load public HTTPS images.
/// Recheck on redirect, never send the account client's headers or cookies.
Uri? commentImageUri(String value) {
  var url = value.trim().replaceAll('&amp;', '&');
  if (url.startsWith('//')) url = 'https:$url';
  if (url.length > 4096 || url.contains(r'\')) return null;
  final uri = Uri.tryParse(url);
  if (uri == null ||
      !(uri.isScheme('https') || uri.isScheme('http')) ||
      uri.userInfo.isNotEmpty ||
      uri.hasPort ||
      !_domain.hasMatch(uri.host) ||
      uri.host.endsWith('.local') ||
      uri.host.endsWith('.localhost')) {
    return null;
  }
  return uri.replace(scheme: 'https').removeFragment();
}

bool _publicAddress(InternetAddress address) {
  final b = address.rawAddress;
  if (b.length == 16) return (b[0] & 0xe0) == 0x20;
  return !(b[0] == 0 ||
      b[0] == 10 ||
      b[0] == 127 ||
      b[0] >= 224 ||
      (b[0] == 100 && b[1] >= 64 && b[1] <= 127) ||
      (b[0] == 169 && b[1] == 254) ||
      (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
      (b[0] == 192 && b[1] == 168));
}

class CommentImage extends ImageProvider<CommentImage> {
  const CommentImage(this.uri);
  final Uri uri;

  @override
  Future<CommentImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    CommentImage key,
    ImageDecoderCallback decode,
  ) => MultiFrameImageStreamCompleter(codec: key._decode(decode), scale: 1);

  Future<ui.Codec> _decode(ImageDecoderCallback decode) async {
    final bangumi =
        const {
          'lain.bgm.tv',
          'bgm.tv',
          'bangumi.tv',
          'chii.in',
        }.contains(uri.host) &&
        RegExp(r'^/(?:r/\d+/)?(?:pic/|img/smiles/)').hasMatch(uri.path);
    final sources = bangumi
        ? [
            uri.replace(host: 'bgm.kchan.top'),
            uri.replace(host: 'api.kchan.top'),
            uri.replace(host: 'lain.bgm.tv'),
          ]
        : [uri];
    for (final source in sources) {
      try {
        final data = await _read(source, official: bangumi);
        return await decode(
          await ui.ImmutableBuffer.fromUint8List(data),
          getTargetSize: (width, height) {
            if (width <= 1600 && height <= 1600) {
              return ui.TargetImageSize(width: width, height: height);
            }
            return width >= height
                ? const ui.TargetImageSize(width: 1600)
                : const ui.TargetImageSize(height: 1600);
          },
        );
      } catch (_) {
        if (source == sources.last) rethrow;
      }
    }
    throw const FormatException('无可用图片');
  }

  static Future<Uint8List> _read(Uri uri, {required bool official}) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
    if (!official) {
      // Pin the connection to a validated address so DNS cannot change
      // between checking the host and opening the socket.
      client.findProxy = (_) => 'DIRECT';
      client.connectionFactory = (target, _, _) async {
        final addresses = await InternetAddress.lookup(target.host);
        final address = addresses.where(_publicAddress).firstOrNull;
        if (address == null) throw const SocketException('图片地址不可用');
        // lookup preserves the DNS name for SNI and certificate validation.
        return SecureSocket.startConnect(address, target.port);
      };
    }
    try {
      return await _download(
        client,
        uri,
        redirects: official ? 0 : 3,
      ).timeout(Duration(seconds: official ? 8 : 15));
    } finally {
      client.close(force: true);
    }
  }

  static Future<Uint8List> _download(
    HttpClient client,
    Uri uri, {
    required int redirects,
  }) async {
    const limit = 12 * 1024 * 1024;
    final request = await client.getUrl(uri);
    request.followRedirects = false;
    request.headers.set(HttpHeaders.acceptHeader, 'image/*');
    final response = await request.close();
    final location = response.headers.value(HttpHeaders.locationHeader);
    if (response.isRedirect && redirects > 0 && location != null) {
      final next = commentImageUri(uri.resolve(location).toString());
      if (next != null) {
        return _download(client, next, redirects: redirects - 1);
      }
    }
    final type = response.headers.contentType?.mimeType;
    if (response.statusCode != 200 ||
        response.contentLength > limit ||
        (type != null &&
            !type.startsWith('image/') &&
            type != 'application/octet-stream')) {
      throw const FormatException('图片无法加载');
    }
    final bytes = BytesBuilder(copy: false);
    await for (final part in response) {
      if (bytes.length + part.length > limit) {
        throw const FormatException('图片过大');
      }
      bytes.add(part);
    }
    return bytes.takeBytes();
  }

  @override
  bool operator ==(Object other) => other is CommentImage && uri == other.uri;
  @override
  int get hashCode => uri.hashCode;
}
