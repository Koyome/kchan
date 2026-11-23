/// 前台请求优先标记
///
/// 问题：下载并发起来后会吃掉带宽和连接数，此时首页封面/番组接口容易超时，
/// 用户感受就是「一开下载，封面全白、数据源不可达」。
///
/// 做法：前台页面发起网络请求前 `begin()`，结束后 `end()`；
/// 下载器在每个分片批次开始前检查 [busy]，忙就等一会儿再下 ——
/// 相当于给前台请求让路，下载只是稍微慢一点，但不会卡住界面。
library;

class NetPriority {
  NetPriority._();

  static int _fg = 0;
  static int _lastActivityMs = 0;

  /// 前台正在用网络
  static bool get busy => _fg > 0;

  /// 距上次前台网络活动多久（毫秒）
  static int get idleMs =>
      DateTime.now().millisecondsSinceEpoch - _lastActivityMs;

  static void begin() {
    _fg++;
    _lastActivityMs = DateTime.now().millisecondsSinceEpoch;
  }

  static void end() {
    if (_fg > 0) _fg--;
    _lastActivityMs = DateTime.now().millisecondsSinceEpoch;
  }

  /// 包一段网络请求，自动配对 begin/end（异常也保证释放）
  static Future<T> wrap<T>(Future<T> Function() fn) async {
    begin();
    try {
      return await fn();
    } finally {
      end();
    }
  }
}
