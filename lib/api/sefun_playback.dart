const _siteHosts = {'www.7sefun.top', '7sefun.top'};

bool isSefunEpisode(String value) {
  final uri = Uri.tryParse(value);
  return uri != null &&
      _isSefunSite(uri) &&
      RegExp(r'^/vodplay/\d+-\d+-\d+\.html$').hasMatch(uri.path);
}

/// Only use a different road explicitly listed for this exact episode.
class SefunEpisodePlan {
  SefunEpisodePlan(this.primary, Iterable<String> catalog) : selected = primary {
    for (final candidate in catalog) {
      consider(candidate);
      if (_backup != null) break;
    }
  }

  final String primary;
  String selected;
  String? _backup;
  bool get hasBackup => _backup != null;
  static final _path = RegExp(r'^/vodplay/(\d+)-([1-9]\d*)-(\d+)\.html$');

  static bool _sameEpisode(String primary, String candidate) {
    if (!isSefunEpisode(primary) || !isSefunEpisode(candidate)) return false;
    final uri = Uri.parse(candidate);
    if (uri.hasQuery || uri.hasFragment) return false;
    final from = _path.firstMatch(Uri.parse(primary).path);
    final to = _path.firstMatch(uri.path);
    return from != null && to != null && from[1] == to[1] &&
        from[2] != to[2] && from[3] == to[3];
  }

  // The site's second player serves the video directly. Only use this
  // preference for automatic starts; explicitly selected roads stay first.
  static bool preferForAutoStart(String primary, String candidate) =>
      _sameEpisode(primary, candidate) &&
      _path.firstMatch(Uri.parse(primary).path)?[2] == '1' &&
      _path.firstMatch(Uri.parse(candidate).path)?[2] == '2';

  void consider(String candidate) {
    if (_backup == null && _sameEpisode(primary, candidate)) _backup = candidate;
  }

  void retry() => selected = _backup ?? primary;
}

/// The site's progressive file hosts return the video directly. Wrappers,
/// redirects on other hosts, and HLS still go through the usual checks.
bool isSefunDirectFile(String value) {
  final uri = Uri.tryParse(value);
  if (uri == null || uri.scheme != 'https' || uri.port != 443 ||
      uri.userInfo.isNotEmpty || !uri.path.toLowerCase().endsWith('.mp4')) {
    return false;
  }
  return uri.host == 'cloudcube.telecomjs.com' ||
      (uri.host.contains('.obs.') && uri.host.endsWith('.ctyun.cn'));
}

bool isSefunNavigationPage(Uri page, {Uri? episode}) {
  if (!_isSefunSite(page)) return isSefunPlayerFrame(page);
  return episode == null ||
      !page.path.startsWith('/vodplay/') ||
      page.path == episode.path;
}

bool _isSefunSite(Uri page) =>
    page.scheme == 'https' &&
    page.port == 443 &&
    page.userInfo.isEmpty &&
    _siteHosts.contains(page.host);

/// Player documents reached from the selected episode on the normal site path.
bool isSefunPlayerFrame(Uri frame) {
  if (frame.scheme != 'https' ||
      frame.port != 443 ||
      frame.userInfo.isNotEmpty) {
    return false;
  }
  return frame.host == 'dp.no3acg.com' ||
      (_siteHosts.contains(frame.host) &&
          frame.path.startsWith('/addons/dp/player/')) ||
      (const {
            'www.lmm21.com',
            'lmm21.com',
            'www.lmm85.com',
            'lmm85.com',
          }.contains(frame.host) &&
          RegExp(r'^/play/\d+_\d+_\d+\.html$').hasMatch(frame.path)) ||
      (frame.host == 'yun.92cj.com' && frame.path == '/yunbox/');
}

// Read the media selected by the site's embedded player.
const sefunMediaScript = r'''
(() => {
  const site = ['https://www.7sefun.top', 'https://7sefun.top'].includes(location.origin);
  const episodePath = /^\/vodplay\/(\d+)-([1-9]\d*)-(\d+)\.html$/;
  const current = site && window === window.top && episodePath.exec(location.pathname);
  if (current) {
    // History entries only contain one URL. Read visible episode links from the
    // already-loaded catalog, without following links or issuing any requests.
    const catalog = () => {
      for (const link of document.querySelectorAll('a[href*="/vodplay/"]')) {
        const label = /^第\s*0*(\d+)\s*[集话]$/.exec((link.textContent || '').trim());
        if (!label || Number(label[1]) !== Number(current[3])) continue;
        let url;
        try { url = new URL(link.href, location.href); } catch (_) { continue; }
        const next = episodePath.exec(url.pathname);
        if (url.origin !== location.origin || url.search || url.hash || url.username ||
            url.password || !next || next[1] !== current[1] ||
            next[2] === current[2] || next[3] !== current[3]) continue;
        const entry = {sefun: true, page: location.href, sefunBackup: url.href};
        const ios = window.webkit?.messageHandlers?.KChanMedia;
        if (ios) ios.postMessage(entry);
        else window.KChanMedia?.postMessage(JSON.stringify(entry));
        break;
      }
    };
    if (document.readyState === 'loading') {
      document.addEventListener('DOMContentLoaded', catalog, {once:true});
    } else catalog();
    return;
  }
  const sitePlayer = site && location.pathname.startsWith('/addons/dp/player/');
  const lmmEpisode = ['https://www.lmm21.com', 'https://lmm21.com',
                      'https://www.lmm85.com', 'https://lmm85.com'].includes(location.origin) &&
      /^\/play\/\d+_\d+_\d+\.html$/.test(location.pathname);
  const lmmPlayer = location.origin === 'https://yun.92cj.com' &&
      location.pathname === '/yunbox/';
  if ((!sitePlayer && !lmmEpisode && !lmmPlayer &&
       location.origin !== 'https://dp.no3acg.com') || window.__kchanSefun) return;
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
    if (!/^https?:$/.test(url.protocol) || url.username || url.password ||
        /(?:^|\/)init\.mp4$|\.(?:m4s|ts|js|json|html?)$/i.test(url.pathname)) return;
    const hls = /\.m3u8$/i.test(url.pathname) || /mpegurl/i.test(type);
    post({sefun: true, url: url.href, page: location.href,
      type: hls ? 'application/x-mpegURL' : 'video/mp4', verified, videoElement});
  };
  const reported = new WeakMap();
  // A failed subrequest can leave a placeholder in the document while the
  // real player is still making its normal request for this episode.
  let inflight = 0;
  const report = (video) => {
    if (!(video instanceof HTMLVideoElement) || video.error) return;
    const source = sourceOf(video);
    if (!source || source.startsWith('blob:')) return;
    const verified = video.readyState >= HTMLMediaElement.HAVE_METADATA;
    const key = source + ':' + verified;
    if (reported.get(video) === key) return;
    reported.set(video, key);
    const type = Array.from(video.querySelectorAll('source')).find(
      (node) => node.src === source)?.type || video.getAttribute('type') || '';
    reportUrl(source, type, verified, true);
  };

  // Blob-based HLS players never put their playlist URL in video.currentSrc.
  const isPlaylist = (type) => /mpegurl/i.test(type || '');
  const fetch = window.fetch;
  window.fetch = function (...args) {
    const request = fetch.apply(this, args);
    inflight++;
    request.then((response) => {
      const type = response.headers.get('content-type');
      if (response.ok && isPlaylist(type)) {
        const original = typeof args[0] === 'string' ? args[0] : args[0]?.url;
        reportUrl(original || response.url, type, true);
      }
    }).catch(() => {}).finally(() => { inflight--; });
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
    inflight++;
    this.addEventListener('loadend', () => { inflight--; }, {once: true});
    this.addEventListener('load', () => {
      const type = this.getResponseHeader('Content-Type');
      if (this.status >= 200 && this.status < 300 && isPlaylist(type)) {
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
  let failureSince = null;
  let failureReported = false;
  setInterval(() => {
    const videos = Array.from(document.querySelectorAll('video'));
    for (const video of videos) {
      const source = sourceOf(video);
      if (!source) continue;
      // currentSrc can be set after the first scan, without another loadstart.
      if (started.get(video) === source) {
        report(video);
        continue;
      }
      started.set(video, source);
      video.defaultMuted = video.muted = video.playsInline = true;
      video.play()?.catch(() => {});
      report(video);
    }
    if (failureReported || videos.some(video => sourceOf(video) && !video.error)) {
      failureSince = null;
      return;
    }
    const message = document.body?.innerText || '';
    const failed = /资源解析失败\s*请稍后刷新重试|糟糕\s*[~～]?\s*解析失败/.test(message) ||
        videos.some(video => video.error && sourceOf(video));
    if (!failed) {
      failureSince = null;
      return;
    }
    failureSince ??= performance.now();
    const elapsed = performance.now() - failureSince;
    if (elapsed >= (inflight > 0 || document.readyState === 'loading' ? 3200 : 1400)) {
      failureReported = true;
      post({sefun: true, unavailable: true, page: location.href});
    }
  }, 250);
})();
''';
