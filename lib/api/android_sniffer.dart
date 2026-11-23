/// Android 原生媒体嗅探器（对齐电脑端 CDP 的能力）
///
/// ## 为什么需要它
///
/// 手机端原来的解析靠 `webview_flutter` 的 **JS 钩子**：只能覆写 fetch/XHR、
/// 扫 `<video>`。但资源站的播放器都在**跨域 iframe** 里，JS 受同源策略限制
/// 进不去 —— 于是只能「让页面真的开始播放」去触发媒体请求，副作用是：
///   · 声音先出来（页面在隐藏 WebView 里出声）
///   · 和我们的播放器声音重叠
///
/// 电脑端用 Edge + CDP，`Network` 域能监听**所有**请求，不需要页面播放。
///
/// 这个类调用 `MainActivity` 里的原生 WebView：
/// `shouldInterceptRequest` 能看到每一个请求（含跨域 iframe），
/// 命中 `.m3u8/.mp4` 立刻回传并**当场销毁 WebView**，
/// 所以声音几乎不会出现，也不需要等超时。
library;

import 'dart:async';

import 'package:flutter/services.dart' show MethodChannel, MissingPluginException;

class AndroidSniffer {
  static const MethodChannel _ch = MethodChannel('me.koyome.kchan/sniffer');
  static int _nextId = 0;
  static ({int id, Completer<String?> result})? _active;

  /// 主动关闭原生嗅探 WebView（退出播放页时调用，防止它继续出声）
  static Future<void> close() async {
    final active = _active;
    if (active == null) return;
    _active = null;
    if (!active.result.isCompleted) active.result.complete(null);
    try {
      await _ch.invokeMethod('close', active.id);
    } catch (_) {}
  }

  /// 嗅探一次。返回媒体地址；超时/不支持/失败返回 null（调用方回退旧方案）。
  static Future<String?> sniff(
    String url, {
    Duration timeout = const Duration(seconds: 11),
    String hint = '',
  }) async {
    if (url.isEmpty) return null;
    unawaited(close());
    final id = ++_nextId;
    final completer = Completer<String?>();
    _active = (id: id, result: completer);

    _ch.setMethodCallHandler((call) async {
      if (call.method == 'media' && !completer.isCompleted) {
        final event = call.arguments;
        if (event is! Map || event['id'] != id || _active?.id != id) return;
        final arg = event['url'];
        completer.complete(arg is String && arg.isNotEmpty ? arg : null);
      }
    });

    try {
      await _ch.invokeMethod('open', {
        'id': id,
        'url': url,
        'hint': hint,
        // 观察窗口：给页面一点时间把「本集播放器」挂起来，
        // 太短会只抓到预加载/preview，太长会让用户干等
        'windowMs': 1800,
      });
      return await completer.future.timeout(timeout, onTimeout: () => null);
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    } finally {
      if (_active?.id == id) await close();
    }
  }
}
