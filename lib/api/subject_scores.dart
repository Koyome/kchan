/// 全站评分/排名的「实时」来源
///
/// ## 为什么需要单独一层
///
/// 首页/搜索/放送/热门拿到的条目来自**列表接口**，评分是接口返回那一刻的快照，
/// 之后就被内存/磁盘缓存住了（BangumiApi 的列表缓存 10 分钟、磁盘 24 小时）。
/// 用户看到的就是「详情页评分更新了，列表页还是旧的」。
///
/// 这里做三件事：
///   1. 页面把「我展示了哪些条目」告诉 [observe]；
///   2. 对超过 [ttl] 的条目，用 `/v0/subjects/{id}` 拉最新评分/排名（并发 3，限流）；
///   3. 拉到后 `notifyListeners`，页面用 [scoreOf]/[rankOf] 取值 → 自动刷新。
///
/// 失败静默（保留旧值），绝不影响列表渲染。
library;

import 'package:flutter/foundation.dart';

import 'bangumi_api.dart';
import 'diag_log.dart' show kLog;

class SubjectScore {
  final double score;
  final int rank;
  final int total;
  final int atMs;

  const SubjectScore({
    required this.score,
    required this.rank,
    required this.total,
    required this.atMs,
  });
}

class SubjectScores extends ChangeNotifier {
  SubjectScores._();

  static final SubjectScores instance = SubjectScores._();

  /// 评分保鲜期。
  ///
  /// 与 CDN 穿透参数的时间桶（60 秒）配合：2 分钟内不会重复刷同一部，
  /// 每条数据最多 2 分钟旧、且拿到的必然是 60 秒内的源站响应。
  static const Duration ttl = Duration(minutes: 2);

  /// 后台刷新同时只跑 1 个（原来是 3）——评分只是锦上添花，
  /// 绝不能和搜索/详情抢优先镜像，更不能因为并发太多打出 429。
  static const int _maxConcurrent = 1;
  static const Duration _gap = Duration(milliseconds: 350);

  final Map<int, SubjectScore> _map = {};
  final Map<int, Future<void>> _inflight = {};

  /// 单条目失败退避：失败后 10 分钟内不再刷它
  final Map<int, int> _failedUntil = {};

  /// 连续失败次数 / 熔断截止时间
  int _consecutiveFailures = 0;
  int _pauseUntilMs = 0;

  bool get _pausedNow {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now < _pauseUntilMs) return true;
    // 数据源已经在全局冷却 → 别再添乱
    return BangumiApiHolder.api.debugInGlobalCooldown;
  }

  /// 测试注入：返回 null 表示「这一条拿不到」
  @visibleForTesting
  static Future<({double score, int rank, int total})?> Function(int id)?
      debugFetcher;
  int _running = 0;


  SubjectScore? of(int id) => _map[id];

  double scoreOf(int id, double fallback) {
    final v = _map[id];
    return (v == null || v.score <= 0) ? fallback : v.score;
  }

  int rankOf(int id, int fallback) {
    final v = _map[id];
    return (v == null || v.rank <= 0) ? fallback : v.rank;
  }

  /// 评分人数（`N 人评分` 里那个 N）
  int totalOf(int id, int fallback) {
    final v = _map[id];
    return (v == null || v.total <= 0) ? fallback : v.total;
  }

  bool _stale(int id) {
    final v = _map[id];
    if (v == null) return true;
    return DateTime.now().millisecondsSinceEpoch - v.atMs > ttl.inMilliseconds;
  }

  /// 页面加载完成后调用：把这批条目纳入「实时刷新」
  ///
  /// [force] = true 时忽略 ttl（下拉刷新/进详情页时用）
  void observe(Iterable<int> ids, {bool force = false}) {
    if (_pausedNow) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final id in ids) {
      if (id <= 0) continue;
      final backoff = _failedUntil[id];
      if (backoff != null && now < backoff) continue;
      if (!force && !_stale(id)) continue;
      if (_inflight.containsKey(id)) continue;
      _inflight[id] = _fetch(id).whenComplete(() => _inflight.remove(id));
    }
  }

  Future<void> _fetch(int id) async {
    // 简单的并发闸门：超过上限就排队
    while (_running >= _maxConcurrent) {
      await Future<void>.delayed(const Duration(milliseconds: 120));
    }
    if (_pausedNow) return;
    _running++;
    // 请求之间留间隔，避免瞬间打出一串并发
    await Future<void>.delayed(_gap);
    try {
      final f = debugFetcher;
      double score;
      int rank;
      int total;
      if (f != null) {
        final r = await f(id);
        if (r == null) return;
        score = r.score;
        rank = r.rank;
        total = r.total;
      } else {
        // 后台评分刷新 = 低优先级：失败不计入镜像冷却，也不会触发全局冷却
        final d = await BangumiApiHolder.api
            .subject(id, force: true, lowPriority: true);
        score = d.score;
        rank = d.rank;
        total = d.total;
      }
      _consecutiveFailures = 0;
      _failedUntil.remove(id);
      if (score <= 0 && rank <= 0) return;
      _map[id] = SubjectScore(
        score: score,
        rank: rank,
        total: total,
        atMs: DateTime.now().millisecondsSinceEpoch,
      );
      notifyListeners();
    } catch (e) {
      // 列表页刷新失败不值得打扰用户：退避 10 分钟，连续失败则整体熔断 5 分钟
      final now = DateTime.now().millisecondsSinceEpoch;
      _failedUntil[id] = now + 10 * 60 * 1000;
      _consecutiveFailures++;
      if (_consecutiveFailures >= 4) {
        _pauseUntilMs = now + 5 * 60 * 1000;
        _consecutiveFailures = 0;
        kLog('[评分] 连续刷新失败，暂停 5 分钟（不影响搜索/详情）');
      } else {
        kLog('[评分] 刷新 #$id 失败（保留旧值，10 分钟后重试）: $e');
      }
    } finally {
      _running--;
    }
  }

  /// 详情页拿到最新数据后写回，列表页立刻同步
  ///
  /// **单调守卫**：同一个条目的「评分人数」只会增加。
  /// 实测自建反代会在不同边缘节点间返回**新旧不一的快照**（同一秒请求
  /// 两次，一次 2738 人、一次 18399 人），如果不加守卫，用户会看到
  /// 评分/排名来回跳（「又变回之前的了」）。
  void put(int id, {required double score, required int rank, int total = 0}) {
    if (score <= 0 && rank <= 0) return;
    final old = _map[id];
    if (old != null && total > 0 && old.total > 0 && total < old.total) {
      kLog('[评分] 忽略旧快照 #$id（$total 人 < 已知 ${old.total} 人）');
      return;
    }
    _map[id] = SubjectScore(
      score: score,
      rank: rank,
      total: total,
      atMs: DateTime.now().millisecondsSinceEpoch,
    );
    notifyListeners();
  }
}
