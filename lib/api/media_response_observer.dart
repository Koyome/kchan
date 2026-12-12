// Read the MIME type as soon as a progressive MP4 response is accepted. Keep
// the ordinary completion callback for playlists and non-progressive formats.
const mediaResponseObserver = r'''
(() => {
  if (window.__kchanMediaResponses) return;
  window.__kchanMediaResponses = true;
  const ios = window.webkit?.messageHandlers?.KChanMedia;
  function report(url, contentType, redirected, headersOnly = false) {
    if (!url || !contentType) return false;
    const type = contentType.split(';', 1)[0].trim().toLowerCase();
    const mp4 = ['video/mp4', 'video/x-m4v', 'video/quicktime'].includes(type);
    if (headersOnly && !mp4) return false;
    if (!type.startsWith('video/') && !type.endsWith('/mpegurl') &&
        !type.endsWith('/x-mpegurl') && type !== 'application/vnd.apple.mpegurl') return false;
    const result = {url, type, redirected, verified: true, page: location.href};
    if (ios) ios.postMessage(result);
    else if (mp4 || type.includes('mpegurl')) {
      window.KChanMedia?.postMessage(JSON.stringify(result));
    }
    return true;
  }

  const fetch = window.fetch;
  if (typeof fetch === 'function') {
    window.fetch = function (...args) {
      const response = fetch.apply(this, args);
      response.then((result) => {
        try {
          const original = typeof args[0] === 'string' ? args[0] : args[0]?.url;
          const url = result.url || (original ? new URL(original, location.href).href : '');
          if (result.ok) report(url, result.headers.get('Content-Type'), result.redirected);
        } catch (_) {}
      }, () => {});
      return response;
    };
  }

  const requests = new WeakMap();
  const open = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function (...args) {
    requests.set(this, String(args[1]));
    return open.apply(this, args);
  };
  const send = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.send = function (...args) {
    let reported = false;
    const observe = (early) => {
      if (reported || (early ? this.status !== 200 && this.status !== 206
                             : this.status < 200 || this.status >= 300)) return;
      try {
        const original = requests.get(this);
        const requestUrl = original ? new URL(original, location.href).href : '';
        const url = this.responseURL || requestUrl;
        reported = report(url, this.getResponseHeader('Content-Type'),
                          !!requestUrl && url !== requestUrl, early);
      } catch (_) {}
    };
    const onHeaders = () => {
      if (this.readyState === XMLHttpRequest.HEADERS_RECEIVED) observe(true);
    };
    const onLoad = () => observe(false);
    this.addEventListener('readystatechange', onHeaders);
    this.addEventListener('load', onLoad, {once: true});
    this.addEventListener('loadend', () => {
      this.removeEventListener('readystatechange', onHeaders);
      this.removeEventListener('load', onLoad);
    }, {once: true});
    return send.apply(this, args);
  };
})();
''';

// Read the address already assigned to the site player before it has to decode.
const mediaElementObserver = r'''
(() => {
  if (window.__kchanSefun || window.__kchanElementObserver) return;
  window.__kchanElementObserver = true;
  const ios = window.webkit?.messageHandlers?.KChanMedia;
  const sent = new WeakMap();
  const report = (video) => {
    if (!(video instanceof HTMLVideoElement) || video.error) return;
    const raw = video.currentSrc || video.getAttribute('src') ||
        video.querySelector('source[src]')?.src;
    if (!raw) return;
    let url;
    try { url = new URL(raw, location.href); } catch (_) { return; }
    if (!/^https?:$/.test(url.protocol) || url.username || url.password) return;
    const contentType = (video.getAttribute('type') ||
        video.querySelector('source[src]')?.type || '').split(';', 1)[0].trim().toLowerCase();
    const path = url.pathname.toLowerCase();
    if (/(?:^|\/)init\.mp4$|\.(?:m4s|ts|html?|js|json)$/.test(path)) return;
    const formats = { mp4: 'video/mp4', m4v: 'video/mp4', mov: 'video/quicktime',
                      webm: 'video/webm', mkv: 'video/x-matroska', flv: 'video/x-flv' };
    const type = /mpegurl/i.test(contentType) || path.endsWith('.m3u8') ? 'application/x-mpegURL'
      : contentType.startsWith('video/') ? contentType : formats[path.split('.').pop()];
    const verified = video.readyState >= HTMLMediaElement.HAVE_METADATA;
    if (!verified && !type) return;
    const key = url.href + ':' + verified;
    if (sent.get(video) === key) return;
    sent.set(video, key);
    const result = {url: url.href, type: type || 'video/mp4', verified,
                    videoElement: true, page: location.href};
    if (ios) ios.postMessage(result);
    else if (['video/mp4', 'video/x-m4v', 'video/quicktime'].includes(result.type) ||
             result.type === 'application/x-mpegURL') {
      window.KChanMedia?.postMessage(JSON.stringify(result));
    }
  };
  for (const event of ['loadstart', 'loadedmetadata', 'loadeddata', 'playing']) {
    document.addEventListener(event, (event) => report(event.target), true);
  }
  const scan = () => document.querySelectorAll('video').forEach(report);
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', scan, {once: true});
  } else {
    scan();
  }
})();
''';
