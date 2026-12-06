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
  const episode = location.pathname.match(/^\/anime\/\d+\/play\/(\d+)\/?$/);
  if (location.hostname !== 'next.xifanacg.com' || !episode || window.__kchanXfdm) return;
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

  const read = Response.prototype.text;
  const fetch = window.fetch;
  window.fetch = function (...args) {
    const pending = fetch.apply(this, args);
    pending.then((response) => {
      if (!response.url) return;
      const endpoint = new URL(response.url);
      if (endpoint.origin !== 'https://api.xifanacg.com' ||
          endpoint.pathname !== '/functions/v1/issue-web-playback') return;
      const ios = window.webkit?.messageHandlers?.KChanMedia;
      const post = (value) => {
        if (ios) ios.postMessage(value);
        else if (window.KChanMedia) KChanMedia.postMessage(JSON.stringify(value));
      };
      if (!response.ok) {
        if (response.status !== 429) {
          post({xfdmStatus: response.status, page: location.href});
          return;
        }
        const retry = response.headers.get('Retry-After');
        let delay = Number(retry);
        if (!(delay > 0)) delay = (Date.parse(retry || '') - Date.now()) / 1000;
        const throttled = (seconds) => post({
          xfdmStatus: 429,
          page: location.href,
          retryAfter: seconds > 0 && Number.isSafeInteger(Math.ceil(seconds))
              ? Math.ceil(seconds) : null
        });
        if (delay > 0) throttled(delay);
        else read.call(response.clone()).then((text) => {
          try { delay = Number(JSON.parse(text).retry_after); } catch (_) {}
          throttled(delay);
        }, () => throttled(null));
        return;
      }
      read.call(response.clone()).then((text) => {
        const data = JSON.parse(text);
        if (data.ok !== true || String(data.episode_id) !== episode[1] ||
            typeof data.url !== 'string' || !/^https?:\/\//i.test(data.url)) return;
        const url = new URL(data.url);
        const fallback = data.resolved_action === 'fallback';
        if (fallback && !/\.(mp4|m4v|m3u8)$/i.test(url.pathname)) return;
        const type = (!fallback && (data.resolved_action === 'hls' || data.master_playlist)) ||
            /\.m3u8$/i.test(url.pathname) ? 'application/x-mpegURL' : 'video/mp4';
        const expiry = Date.parse(data.expires_at);
        post({
          url: data.url, type: type, page: location.href, xfdmPlayback: true,
          expiresAtMs: Number.isFinite(expiry) ? expiry : null
        });
      }).catch(() => {});
    }).catch(() => {});
    return pending;
  };
})();
''';
