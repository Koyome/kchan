bool isXfdmPlayPage(String url) {
  final page = Uri.tryParse(url);
  return page?.host == 'next.xifanacg.com' &&
      RegExp(r'^/anime/\d+/play/\d+/?$').hasMatch(page!.path);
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
        post({xfdmStatus: response.status});
        return;
      }
      read.call(response.clone()).then((text) => {
        const data = JSON.parse(text);
        if (data.ok !== true || String(data.episode_id) !== episode[1] ||
            typeof data.url !== 'string' || !/^https?:\/\//i.test(data.url)) return;
        const type = data.resolved_action !== 'fallback' &&
            (data.resolved_action === 'hls' || data.master_playlist)
            ? 'application/x-mpegURL' : 'video/mp4';
        post({url: data.url, type: type, page: location.href});
      }).catch(() => {});
    }).catch(() => {});
    return pending;
  };
})();
''';
