import 'dart:async';

import 'diag_log.dart' show kLog;

/// 解析并发闸门：**WebView 同一时刻只允许一个**在用。
///
/// ## 为什么需要
///
/// Android 上每条线路的解析都会临时创建一个 WebView（跑页面 JS / 解 JS 闸门）。
/// 一旦并发（详情页聚合 + 播放起播 + 下集预载 + 追番检测），结果是：
///   · 多个 WebView 抢 CPU/内存，页面加载从 3 秒变成 10~20 秒；
///   · 每个解析还各自带着超时预算，排队等待的时间把预算吃光 →
///     **明明站点没问题，却一排线路全部「解析超时」**（用户侧表现就是「很多线路失效」）。
///
/// 这里做成全局串行 + 超时从「拿到锁之后」才开始计时，保证：
///   · 同时只有一个 WebView，谁也不会被别人的等待拖死；
///   · 前台（用户点的那条线路）优先，后台（预载下一集）让路。
class ResolveGate {
  ResolveGate._();
  static final ResolveGate instance = ResolveGate._();

  int _active = 0;
  final List<_Waiter> _queue = [];

  /// 当前是否有解析在用 WebView
  bool get busy => _active > 0;

  /// 排队等待数
  int get waiting => _queue.length;

  /// 申请执行权。[foreground] = false 表示后台任务：
  /// 只要有人（前台或其它后台）在用，就直接放弃（返回 null），不排队。
  ///
  /// 返回值非 null 时必须配对调用 [release]。
  Future<void>? acquire({bool foreground = true, Duration? wait}) {
    if (!foreground && _active > 0) {
      kLog('[解析闸门] 后台解析让路（正在解析 $_active 条）');
      return null;
    }
    final c = Completer<void>();
    final waiter = _Waiter(c, foreground);
    _queue.add(waiter);
    _pump();
    if (wait == null) return c.future;
    return c.future.timeout(wait, onTimeout: () {
      waiter.cancelled = true;
      _queue.remove(waiter);
      if (c.isCompleted) {
        // The slot was already granted in the same turn as timeout; return it
        // immediately so _active cannot permanently leak.
        release();
      }
      kLog('[解析闸门] 排队超时（>${wait.inSeconds}s），跳过');
      throw TimeoutException('resolve gate queue timeout', wait);
    });
  }

  void release() {
    if (_active > 0) _active--;
    _pump();
  }

  void _pump() {
    if (_active > 0) return;
    _queue.removeWhere((w) => w.cancelled || w.c.isCompleted);
    if (_queue.isEmpty) return;
    // 前台优先
    _queue.sort((a, b) =>
        (a.foreground == b.foreground) ? 0 : (a.foreground ? -1 : 1));
    final w = _queue.removeAt(0);
    if (!w.c.isCompleted) w.c.complete();
    _active++;
  }

  /// 清空（测试用）
  void resetForTest() {
    _active = 0;
    _queue.clear();
  }
}

class _Waiter {
  final Completer<void> c;
  final bool foreground;
  bool cancelled = false;
  _Waiter(this.c, this.foreground);
}
