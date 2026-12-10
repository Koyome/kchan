bool isGiriPlayerPage(String value) {
  final page = Uri.tryParse(value);
  return page != null &&
      page.scheme == 'https' &&
      page.userInfo.isEmpty &&
      page.port == 443 &&
      page.host == 'pl.girigirilove.com' &&
      page.path == '/addons/aplyer/atom.php';
}

/// The chapter API and older saved entries can supply the complete MP4 URL.
String? giriEpisodeMp4Url(String value) {
  final uri = Uri.tryParse(value);
  if (uri == null) return null;
  final address = isGiriPlayerPage(value) ? uri.queryParameters['url'] : value;
  final media = address == null ? null : Uri.tryParse(address);
  if (media == null ||
      !const {'http', 'https'}.contains(media.scheme) ||
      media.userInfo.isNotEmpty ||
      media.host.isEmpty ||
      !RegExp(r'\.(mp4|m4v|mov)$', caseSensitive: false).hasMatch(media.path)) {
    return null;
  }
  return address;
}
