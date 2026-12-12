bool isGiriPlayerPage(String value) {
  final page = Uri.tryParse(value);
  return page != null &&
      page.scheme == 'https' &&
      page.userInfo.isEmpty &&
      page.port == 443 &&
      page.host == 'pl.girigirilove.com' &&
      page.path == '/addons/aplyer/atom.php';
}

/// The API wraps the URL in Atom's last parameter. Decode only the outer
/// layer. Some older entries have an unescaped URL including '+' and '&'.
String? giriEpisodeMediaUrl(String value) {
  var address = value.trim();
  if (isGiriPlayerPage(address)) {
    final query = address.substring(address.indexOf('?') + 1).split('#').first;
    final marker = RegExp(r'(?:^|&)url=').firstMatch(query);
    if (marker == null) return null;
    final inner = query.substring(marker.end);
    if (RegExp(r'^https?://', caseSensitive: false).hasMatch(inner)) {
      address = inner;
    } else {
      address = inner.split('&').first;
      for (var i = 0; i < 2 && !address.contains('://'); i++) {
        try {
          address = Uri.decodeComponent(address);
        } on FormatException {
          return null;
        }
      }
    }
  }
  if (address.startsWith('//')) address = 'https:$address';
  final media = Uri.tryParse(address);
  if (media == null ||
      !const {'http', 'https'}.contains(media.scheme) ||
      media.userInfo.isNotEmpty ||
      media.host.isEmpty ||
      RegExp(r'[\x00-\x1f]').hasMatch(address) ||
      media.path.toLowerCase().endsWith('/init.mp4') ||
      !RegExp(
        r'\.(mp4|m4v|mov|m3u8)$',
        caseSensitive: false,
      ).hasMatch(media.path)) {
    return null;
  }
  return address;
}

String? giriEpisodeMp4Url(String value) {
  final media = giriEpisodeMediaUrl(value);
  if (media == null || Uri.parse(media).path.toLowerCase().endsWith('.m3u8')) {
    return null;
  }
  return media;
}
