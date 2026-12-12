bool isXfdmPlayPage(String url) {
  final page = Uri.tryParse(url);
  return page != null &&
      (page.scheme == 'https' || page.scheme == 'http') &&
      page.host == 'next.xifanacg.com' &&
      page.userInfo.isEmpty &&
      RegExp(r'^/anime/\d+/play/\d+/?$').hasMatch(page.path);
}

/// A 429 from the observed player or its playback endpoint.
class XfdmPlaybackRateLimit implements Exception {
  const XfdmPlaybackRateLimit(this.retryAt, {required this.playbackApi});

  static final _episodeLimits = <String, XfdmPlaybackRateLimit>{};
  static XfdmPlaybackRateLimit? _serverLimit;
  final DateTime retryAt;
  final bool playbackApi;

  Duration get remaining => retryAt.difference(DateTime.now());

  static String _episodeKey(String page) =>
      Uri.parse(page).path.replaceFirst(RegExp(r'/$'), '');

  static XfdmPlaybackRateLimit? activeFor(String page) {
    if (!isXfdmPlayPage(page)) return null;
    final now = DateTime.now();
    _episodeLimits.removeWhere((_, limit) => !limit.retryAt.isAfter(now));
    final episode = _episodeLimits[_episodeKey(page)];
    final shared = _serverLimit;
    if (shared == null || !shared.retryAt.isAfter(now)) return episode;
    return episode != null && episode.retryAt.isAfter(shared.retryAt)
        ? episode
        : shared;
  }

  static XfdmPlaybackRateLimit fromResponse(
    String page,
    int? seconds, {
    bool playbackApi = true,
  }) {
    final delay = seconds != null && seconds > 0 ? seconds : null;
    final limit = XfdmPlaybackRateLimit(
      DateTime.now().add(Duration(seconds: delay ?? 5)),
      playbackApi: playbackApi,
    );
    final key = _episodeKey(page);
    final episode = _episodeLimits[key];
    if (episode == null || limit.retryAt.isAfter(episode.retryAt)) {
      _episodeLimits[key] = limit;
    }
    if (playbackApi && delay != null) {
      final shared = _serverLimit;
      if (shared == null || limit.retryAt.isAfter(shared.retryAt)) {
        _serverLimit = limit;
      }
    }
    return activeFor(page) ?? limit;
  }

  @override
  String toString() {
    final endpoint = playbackApi ? '稀饭播放接口' : '稀饭播放页';
    final seconds = (remaining.inMilliseconds / 1000).ceil();
    return seconds > 0
        ? '${endpoint}返回 HTTP 429，请在 $seconds 秒后重试'
        : '${endpoint}返回 HTTP 429，请重试';
  }
}

/// Observes the normal playback response in the same browser document.
const xfdmWebPlaybackScript = r'''
(() => {
  const episode = location.pathname.match(/^\/anime\/(\d+)\/play\/(\d+)\/?$/);
  if (location.origin !== 'https://next.xifanacg.com' || !episode || window.__kchanXfdm) return;
  window.__kchanXfdm = true;
  if (typeof AbortSignal !== 'undefined') {
    if (typeof AbortSignal.timeout !== 'function') {
      AbortSignal.timeout = (milliseconds) => {
        const controller = new AbortController();
        setTimeout(() => controller.abort(new DOMException('Request timed out', 'TimeoutError')), milliseconds);
        return controller.signal;
      };
    }
    if (typeof AbortSignal.any !== 'function') {
      AbortSignal.any = (signals) => {
        const inputs = Array.from(signals);
        const controller = new AbortController();
        const aborted = inputs.find((signal) => signal.aborted);
        if (aborted) controller.abort(aborted.reason);
        else {
          const stop = (event) => {
            inputs.forEach((signal) => signal.removeEventListener('abort', stop));
            controller.abort(event.currentTarget.reason);
          };
          inputs.forEach((signal) => signal.addEventListener('abort', stop, {once: true}));
        }
        return controller.signal;
      };
    }
  }

  const page = location.href;
  const path = location.pathname;
  const samePage = () => location.pathname === path;
  const ios = window.webkit?.messageHandlers?.KChanMedia;
  const post = (value) => {
    if (!samePage()) return;
    const message = {...value, page};
    if (ios) ios.postMessage(message);
    else window.KChanMedia?.postMessage(JSON.stringify(message));
  };
  const matches = (address) => {
    if (!address || !samePage()) return false;
    const endpoint = new URL(address, page);
    return endpoint.origin === 'https://api.xifanacg.com' &&
      endpoint.pathname === '/functions/v1/issue-web-playback';
  };
  const expiryOf = (raw) => {
    if (!raw) return null;
    const n = Number(raw);
    const time = Number.isFinite(n) ? (n < 1e12 ? n * 1000 : n) : Date.parse(raw);
    return Number.isSafeInteger(time) ? time : null;
  };
  let missingTimer;
  let issued = false;
  const report = (status, retry, data) => {
    if (status >= 400 && missingTimer) clearTimeout(missingTimer);
    if (status === 429) {
      let seconds = Number(retry);
      if (!(seconds > 0)) seconds = (Date.parse(retry || '') - Date.now()) / 1000;
      if (!(seconds > 0)) seconds = Number(data?.retry_after);
      post({xfdmStatus: status, retryAfter:
        seconds > 0 && Number.isSafeInteger(Math.ceil(seconds)) ? Math.ceil(seconds) : null});
      return;
    }
    if (status >= 400) {
      post({xfdmStatus: status});
      return;
    }
    if (data?.ok !== true || String(data.episode_id) !== episode[2] ||
        (data.anime_id != null && String(data.anime_id) !== episode[1])) return;
    // Only inspect alternatives listed in this episode's own successful response.
    const candidates = Array.isArray(data.candidates) ? data.candidates : [];
    for (const item of [data, ...candidates]) {
      if (!item || typeof item.url !== 'string' ||
          (item.episode_id != null && String(item.episode_id) !== episode[2]) ||
          (item.anime_id != null && String(item.anime_id) !== episode[1])) continue;
      let url;
      try { url = new URL(item.url); } catch (_) { continue; }
      if (!/^https?:$/.test(url.protocol) || url.username || url.password ||
          /(?:^|\/)init\.mp4$|\.(?:m4s|ts|html?|php|js|json)$/i.test(url.pathname) ||
          /\/adVideoLp\//i.test(url.pathname) ||
          /(?:^|\.)(?:adkwai\.com|adsqrt\.com|doubleclick\.net|googlesyndication\.com)$/i.test(url.hostname))
        continue;
      const fallback = item !== data || data.resolved_action === 'fallback';
      if (fallback && !/\.(mp4|m4v|mov|m3u8)$/i.test(url.pathname)) continue;
      const expiresAtMs = expiryOf(item.expires_at ?? data.expires_at);
      if (expiresAtMs && expiresAtMs <= Date.now() + 1500) continue;
      const hls = /\.m3u8$/i.test(url.pathname) ||
          (!fallback && (data.resolved_action === 'hls' || data.master_playlist));
      issued = true;
      if (missingTimer) clearTimeout(missingTimer);
      post({url: item.url, type: hls ? 'application/x-mpegURL' : 'video/mp4',
            xfdmPlayback: true, expiresAtMs});
      return;
    }
    // A successful issue can still contain only expired or absent links.
    // Give the site's own player time to supply its media before retrying.
    if (!issued && !missingTimer) {
      missingTimer = setTimeout(() => {
        if (!issued && samePage()) post({xfdmUnavailable: true});
      }, 1500);
    }
  };
  const fetch = window.fetch;
  if (typeof fetch === 'function') {
    window.fetch = function (...args) {
      const pending = fetch.apply(this, args);
      pending.then(async response => {
        if (!matches(response.url)) return;
        let data;
        try { data = await response.clone().json(); } catch (_) {}
        report(response.status, response.headers.get('Retry-After'), data);
      }).catch(() => {});
      return pending;
    };
  }
  const send = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.send = function (...args) {
    this.addEventListener('load', () => {
      if (!matches(this.responseURL)) return;
      let data;
      try { data = this.responseType === 'json' ? this.response : JSON.parse(this.responseText); }
      catch (_) {}
      report(this.status, this.getResponseHeader('Retry-After'), data);
    }, {once: true});
    return send.apply(this, args);
  };
})();
''';
