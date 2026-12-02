bool isSefunEpisode(String value) {
  final uri = Uri.tryParse(value);
  return uri != null &&
      uri.scheme == 'https' &&
      uri.userInfo.isEmpty &&
      (uri.host == 'www.7sefun.top' || uri.host == '7sefun.top') &&
      RegExp(r'^/vodplay/\d+-\d+-\d+\.html$').hasMatch(uri.path);
}

// Read the media selected by the site's embedded player.
const sefunMediaScript = r'''
(() => {
  const sitePlayer = ['https://www.7sefun.top', 'https://7sefun.top'].includes(location.origin) &&
      location.pathname.startsWith('/addons/dp/player/');
  if ((!sitePlayer && location.origin !== 'https://dp.no3acg.com') || window.__kchanSefun) return;
  window.__kchanSefun = true;
  const sourceOf = (video) => video.currentSrc || video.getAttribute('src') ||
      video.querySelector('source[src]')?.src;
  const report = (video) => {
    if (!(video instanceof HTMLVideoElement)) return;
    const source = sourceOf(video);
    if (!source) return;
    let url;
    try { url = new URL(source, location.href); } catch (_) { return; }
    if (!/^https?:$/.test(url.protocol) || url.username || url.password) return;
    const type = Array.from(video.querySelectorAll('source')).find(
      (source) => source.src === url.href)?.type || video.getAttribute('type') || '';
    const hls = /\.m3u8$/i.test(url.pathname) || /mpegurl/i.test(type);
    const media = {sefun: true, url: url.href, page: location.origin + '/',
      type: hls ? 'application/x-mpegURL' : 'video/mp4'};
    const ios = window.webkit?.messageHandlers?.KChanMedia;
    if (ios) ios.postMessage(media);
    else window.KChanMedia?.postMessage(JSON.stringify(media));
  };
  for (const name of ['loadstart', 'loadedmetadata', 'playing']) {
    document.addEventListener(name, (event) => report(event.target), true);
  }
  document.querySelectorAll('video').forEach(report);
  const ios = window.webkit?.messageHandlers?.KChanMedia;
  if (!ios) return;

  // The player can create its video after the initial DOMContentLoaded scan.
  const started = new WeakMap();
  const timer = setInterval(() => {
    const videos = Array.from(document.querySelectorAll('video'));
    for (const video of videos) {
      const source = sourceOf(video);
      if (!source || started.get(video) === source) continue;
      started.set(video, source);
      video.defaultMuted = video.muted = video.playsInline = true;
      video.play().catch(() => {});
      report(video);
    }
    if (videos.some(video => video.currentSrc && !video.error)) return;
    const message = document.body?.innerText || '';
    if (message.includes('资源解析失败请稍后刷新重试') ||
        message.includes('糟糕~解析失败')) {
      clearInterval(timer);
      ios.postMessage({sefun: true, unavailable: true});
    }
  }, 400);
})();
''';
