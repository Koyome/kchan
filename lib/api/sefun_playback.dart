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
  const ios = window.webkit?.messageHandlers?.KChanMedia;
  const post = (media) => {
    if (ios) ios.postMessage(media);
    else window.KChanMedia?.postMessage(JSON.stringify(media));
  };
  const reportUrl = (source, type, verified = false, videoElement = false) => {
    if (!source) return;
    let url;
    try { url = new URL(source, location.href); } catch (_) { return; }
    if (!/^https?:$/.test(url.protocol) || url.username || url.password) return;
    const hls = /\.m3u8$/i.test(url.pathname) || /mpegurl/i.test(type);
    post({sefun: true, url: url.href, page: location.origin + '/',
      type: hls ? 'application/x-mpegURL' : 'video/mp4', verified, videoElement});
  };
  const report = (video) => {
    if (!(video instanceof HTMLVideoElement)) return;
    const source = sourceOf(video);
    const type = Array.from(video.querySelectorAll('source')).find(
      (node) => node.src === source)?.type || video.getAttribute('type') || '';
    reportUrl(source, type, video.readyState >= HTMLMediaElement.HAVE_METADATA, true);
  };

  // Blob-based HLS players never put their playlist URL in video.currentSrc.
  const isMedia = (type) => /mpegurl|^video\/mp4/i.test(type || '');
  const fetch = window.fetch;
  window.fetch = function (...args) {
    const request = fetch.apply(this, args);
    request.then((response) => {
      const type = response.headers.get('content-type');
      if (response.ok && isMedia(type)) {
        const original = typeof args[0] === 'string' ? args[0] : args[0]?.url;
        reportUrl(original || response.url, type, true);
      }
    }).catch(() => {});
    return request;
  };
  const requests = new WeakMap();
  const open = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function (...args) {
    requests.set(this, args[1]);
    return open.apply(this, args);
  };
  const send = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.send = function (...args) {
    this.addEventListener('load', () => {
      const type = this.getResponseHeader('Content-Type');
      if (this.status >= 200 && this.status < 300 && isMedia(type)) {
        reportUrl(requests.get(this) || this.responseURL, type, true);
      }
    }, {once: true});
    return send.apply(this, args);
  };
  for (const name of ['loadstart', 'loadedmetadata', 'playing']) {
    document.addEventListener(name, (event) => report(event.target), true);
  }
  document.querySelectorAll('video').forEach(report);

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
      post({sefun: true, unavailable: true, page: location.origin + '/'});
    }
  }, 400);
})();
''';
