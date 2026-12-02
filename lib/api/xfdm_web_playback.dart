bool isXfdmPlayPage(String url) {
  final page = Uri.tryParse(url);
  return page != null &&
      (page.scheme == 'https' || page.scheme == 'http') &&
      page.host == 'next.xifanacg.com' &&
      page.userInfo.isEmpty &&
      RegExp(r'^/anime/\d+/play/\d+/?$').hasMatch(page.path);
}

class XfdmPlaybackRateLimit implements Exception {
  const XfdmPlaybackRateLimit(this.remaining);

  static DateTime? _retryAt;
  final Duration remaining;

  static XfdmPlaybackRateLimit? get active {
    final remaining = _retryAt?.difference(DateTime.now());
    return remaining != null && remaining > Duration.zero
        ? XfdmPlaybackRateLimit(remaining)
        : null;
  }

  static XfdmPlaybackRateLimit fromResponse(int? seconds) {
    final now = DateTime.now();
    final until = now.add(
      Duration(seconds: seconds != null && seconds > 0 ? seconds : 60),
    );
    if (_retryAt == null || until.isAfter(_retryAt!)) _retryAt = until;
    return XfdmPlaybackRateLimit(_retryAt!.difference(now));
  }

  @override
  String toString() =>
      '稀饭播放源站正在限流，请在 ${(remaining.inMilliseconds / 1000).ceil()} 秒后重试';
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
        if (response.status !== 429) return;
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
        const type = data.resolved_action !== 'fallback' &&
            (data.resolved_action === 'hls' || data.master_playlist)
            ? 'application/x-mpegURL' : 'video/mp4';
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
