/// 远程配置中心（主题 + 补丁）
///
/// ## 一份文件下发两样东西
///
/// `https://dl.kchan.top/remote.json`
/// ```json
/// {
///   "patch": {
///     "version": 1, "id": "2026-11-t1", "minAppVersion": "2.2.0",
///     "payload": { "featureFlags": {...}, "texts": {...}, "banner": {...},
///                  "theme": {...} },
///     "sha256": "<payload 的规范化 sha256>"
///   }
/// }
/// ```
///
/// ## 稳定性策略（这是本模块的核心）
///
/// 1. **下载/解析/校验任何一步失败** → 保持当前状态，只记错误，绝不半应用；
/// 2. **应用过程抛异常** → 回滚到上一份「已验证可用」的快照（last-good）；
/// 3. **冷启动** → 先读本地 last-good 并应用（不依赖网络）；网络检查在后台；
/// 4. **主题有生效时间窗** → 到点自动上、过点自动下，不重启、不联网也能翻；
/// 5. **版本单调** → 只应用比本地大的版本，避免旧补丁把新补丁顶掉。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../store/local_store.dart';
import '../../theme.dart' show K, kAppVersionNumber;
import 'remote_patch.dart';
import '../diag_log.dart' show kLog;
import 'builtin_themes.dart';
import 'remote_theme.dart';

/// 远程配置地址（可在设置里被环境变量覆盖，便于测试）
const String kRemoteConfigUrl = 'https://dl.kchan.top/remote.json';

enum RemoteConfigStatus {
  /// 还没检查过
  idle,

  /// 正在检查
  checking,

  /// 已应用新补丁
  applied,

  /// 已是最新（或本次无需应用）
  upToDate,

  /// 检查/校验失败（保留旧配置）
  error,

  /// 应用阶段出错，已回滚到上一份可用配置
  rolledBack,
}

/// 检查结果（给 UI 用；不抛异常）
class RemoteConfigCheck {
  final RemoteConfigStatus status;
  final String message;
  final int? appliedVersion;

  const RemoteConfigCheck(this.status, this.message, {this.appliedVersion});
}

/// 持久化抽象（测试注入内存实现）
abstract class RemoteConfigStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
}

/// SharedPreferences 实现（App 里用这个）
class PrefsRemoteConfigStore implements RemoteConfigStore {
  @override
  Future<String?> read(String key) async {
    final sp = await SharedPreferences.getInstance();
    return sp.getString('remote_cfg:$key');
  }

  @override
  Future<void> write(String key, String value) async {
    final sp = await SharedPreferences.getInstance();
    await sp.setString('remote_cfg:$key', value);
  }
}

class RemoteConfig extends ChangeNotifier {
  /// 全局单例（App 用）；测试里直接 new 一个独立的
  static RemoteConfig instance = RemoteConfig();

  static const _kLastGood = 'last_good';
  static const _kAppliedVersion = 'applied_version';
  static const _kLastCheckMs = 'last_check_ms';

  RemoteConfig({
    RemoteConfigStore? store,
    Future<String> Function(String url)? fetch,
    DateTime Function()? clock,
    bool autoSchedule = true,
    String url = kRemoteConfigUrl,
  })  : _store = store ?? PrefsRemoteConfigStore(),
        _fetch = fetch ?? _httpGet,
        _clock = clock ?? DateTime.now,
        _url = url,
        _autoSchedule = autoSchedule;

  final RemoteConfigStore _store;
  final Future<String> Function(String url) _fetch;
  final DateTime Function() _clock;
  final String _url;
  final bool _autoSchedule;

  /// 【测试钩子】置 true 时下一次 apply 会抛异常，用于验证回滚路径
  @visibleForTesting
  bool debugFailNextApply = false;

  RemoteConfigStatus _status = RemoteConfigStatus.idle;
  String _message = '';
  int _appliedVersion = 0;
  int _lastCheckMs = 0;
  String? _lastError;
  RemotePatch? _patch;
  RemoteThemeSpec? _themeSpec;

  /// 本次配置里可用的全部主题（payload.theme + payload.themes）
  List<RemoteThemeSpec> _themes = const [];
  RemoteThemeSpec? _activeTheme;
  Map<String, bool> _flags = const {};
  Map<String, String> _texts = const {};
  Map<String, dynamic>? _banner;
  String? _lastGoodRaw;
  Timer? _boundaryTimer;

  RemoteConfigStatus get status => _status;
  String get message => _message;
  int get appliedVersion => _appliedVersion;
  int get lastCheckMs => _lastCheckMs;
  String? get lastError => _lastError;
  RemotePatch? get patch => _patch;

  /// 当前**实际生效**的主题（可能为 null：没配置 / 不在时间窗内）
  RemoteThemeSpec? get activeTheme => _activeTheme;

  /// 已下发但可能未到时间的主题（设置页用来提示「X 月 X 日起生效」）
  RemoteThemeSpec? get configuredTheme => _themeSpec;

  /// 可选择的主题列表（含未到生效时间的，供设置页展示）
  List<RemoteThemeSpec> get themes => _themes;

  /// 当前用户选择：'auto' / 'default' / <themeId>
  String get themeChoice => Store.settings.themeChoice;

  Map<String, bool> get flags => _flags;
  Map<String, String> get texts => _texts;
  Map<String, dynamic>? get banner => _banner;

  bool flag(String key, {bool fallback = true}) => _flags[key] ?? fallback;

  String text(String key, String fallback) {
    final v = _texts[key];
    return (v == null || v.isEmpty) ? fallback : v;
  }

  // ───────────────────────── 生命周期 ─────────────────────────

  /// 冷启动：读本地 last-good 并应用（离线也能生效）
  Future<void> loadCached() async {
    try {
      final raw = await _store.read(_kLastGood);
      final ver = int.tryParse(await _store.read(_kAppliedVersion) ?? '') ?? 0;
      final checkMs =
          int.tryParse(await _store.read(_kLastCheckMs) ?? '') ?? 0;
      _appliedVersion = ver;
      _lastCheckMs = checkMs;
      if (raw != null && raw.isNotEmpty) {
        final snapshot = _parseSnapshot(raw);
        if (snapshot != null) {
          _lastGoodRaw = raw;
          _applyParsed(snapshot.patch, raw, persistVersion: false);
          _message = '已加载本地配置（v${snapshot.patch.version}）';
        }
      }
    } catch (e) {
      // 冷启动失败必须静默：绝不能让远程配置把 App 启动搞挂
      _lastError = '读取本地配置失败：$e';
      _status = RemoteConfigStatus.error;
      debugPrint('[远程配置] 读取本地配置失败: $e');
    }
    _reevaluateTheme();
    _scheduleBoundary();
    notifyListeners();
  }

  /// 检查远程配置
  ///
  /// [force] 仅影响提示文案（手动检查时把「已是最新」也告诉用户）
  Future<RemoteConfigCheck> check({bool force = false}) async {
    _status = RemoteConfigStatus.checking;
    _message = '正在检查…';
    notifyListeners();

    String raw;
    try {
      raw = await _fetch(_url).timeout(const Duration(seconds: 15));
    } catch (e) {
      _lastError = '网络请求失败：$e';
      _status = RemoteConfigStatus.error;
      _message = '检查失败（已保留当前配置）';
      notifyListeners();
      return RemoteConfigCheck(_status, _message);
    }

    _lastCheckMs = _clock().millisecondsSinceEpoch;

    final snapshot = _parseSnapshot(raw);
    if (snapshot == null) {
      _status = RemoteConfigStatus.error;
      _message = '远程配置格式不正确（已保留当前配置）';
      notifyListeners();
      return RemoteConfigCheck(_status, _message);
    }

    final patch = snapshot.patch;
    _lastError = null;

    // 老客户端保护：结构不认识就别应用
    final minVer = patch.minAppVersion;
    if (minVer != null && _compareVersion(kAppVersionNumber, minVer) < 0) {
      _status = RemoteConfigStatus.upToDate;
      _message = '该配置要求 App ≥ $minVer（当前 $kAppVersionNumber），已跳过';
      notifyListeners();
      return RemoteConfigCheck(_status, _message);
    }

    // 版本单调：不比本地新就不动
    if (patch.version <= _appliedVersion) {
      _status = RemoteConfigStatus.upToDate;
      _message = force
          ? '已是最新（补丁 v${patch.version}）'
          : '已是最新补丁 v${patch.version}';
      // 时间窗可能刚好跨点，顺手重算一次
      _reevaluateTheme();
      notifyListeners();
      return RemoteConfigCheck(_status, _message,
          appliedVersion: _appliedVersion);
    }

    // ── 应用（失败回滚）──
    final previousRaw = _lastGoodRaw;
    try {
      _applyParsed(patch, raw, persistVersion: true);
      _status = RemoteConfigStatus.applied;
      _message = '已应用补丁 v${patch.version}'
          '${patch.id.isEmpty ? "" : "（${patch.id}）"}';
      notifyListeners();
      return RemoteConfigCheck(_status, _message,
          appliedVersion: _appliedVersion);
    } catch (e) {
      _lastError = '应用失败：$e';
      _status = RemoteConfigStatus.rolledBack;
      _message = '应用失败，已回滚到上一版本';
      // 回滚：重新解析上一份 last-good 并应用；再失败就彻底回默认
      var restored = false;
      if (previousRaw != null && previousRaw.isNotEmpty) {
        final prev = _parseSnapshot(previousRaw);
        if (prev != null) {
          try {
            _applyParsed(prev.patch, previousRaw, persistVersion: false);
            restored = true;
          } catch (_) {}
        }
      }
      if (!restored) {
        _clearAll();
      }
      notifyListeners();
      return RemoteConfigCheck(_status, _message);
    }
  }

  /// 退出/页面销毁时调用（App 不需要，测试用）
  void disposeTimers() {
    _boundaryTimer?.cancel();
    _boundaryTimer = null;
  }

  // ───────────────────────── 内部 ─────────────────────────

  /// 解析整份 remote.json（补丁 + 主题一起校验）
  _Snapshot? _parseSnapshot(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final m = decoded.cast<String, dynamic>();
      final patchRaw = m['patch'];
      final parsed = RemotePatch.parse(patchRaw);
      if (!parsed.ok) {
        _lastError = parsed.error;
        return null;
      }
      return _Snapshot(parsed.patch!);
    } catch (e) {
      _lastError = 'JSON 解析失败：$e';
      return null;
    }
  }

  void _applyParsed(RemotePatch patch, String raw,
      {required bool persistVersion}) {
    if (debugFailNextApply) {
      debugFailNextApply = false;
      throw StateError('debug: simulated apply failure');
    }
    // 先解析 theme —— 解析失败只是「没有主题」，不算应用失败
    // 可选项 = 内置三套 + 远程主题。
    // 远程里以 `test-` 开头的是当时的验证用主题，不进入用户可选列表；
    // 与内置 id 重名的远程主题也跳过（内置优先，保证常驻）。
    final specs = <RemoteThemeSpec>[...BuiltinThemes.all];
    for (final j in patch.themesJson) {
      final s = RemoteThemeSpec.fromJson(j);
      if (s == null) continue;
      if (s.id.startsWith('test-')) {
        kLog('[远程主题] 忽略测试主题 ${s.id}');
        continue;
      }
      if (BuiltinThemes.isBuiltinId(s.id)) continue;
      specs.add(s);
    }
    // 状态行用的「已配置但可能未生效」的远程主题
    RemoteThemeSpec? spec;
    for (final s in specs) {
      if (!s.builtin) {
        spec = s;
        break;
      }
    }

    // 真正会抛错的是这里（结构对不上时才 throw）
    final flags = <String, bool>{...patch.featureFlags};
    final texts = <String, String>{...patch.texts};
    final banner = patch.bannerJson;

    // 提交（先算完再一次性赋值，避免半应用状态）
    _patch = patch;
    _flags = flags;
    _texts = texts;
    _banner = banner;
    _themeSpec = spec;
    _themes = List<RemoteThemeSpec>.unmodifiable(specs);
    _appliedVersion = patch.version;
    _lastGoodRaw = raw;

    _reevaluateTheme();

    if (persistVersion) {
      // 落盘失败不影响本次生效（下次冷启动会退回旧配置，但至少不崩）
      unawaited(_store.write(_kLastGood, raw));
      unawaited(_store.write(_kAppliedVersion, '${patch.version}'));
      unawaited(_store.write(_kLastCheckMs, '$_lastCheckMs'));
    }
  }

  /// 按时间窗决定「当前到底用不用这个主题」，并同步给 K
  /// 纯函数：按「用户选择 + 生效时间」挑出要用的主题
  ///
  ///  - `default` → 不套用任何主题（原主题）
  ///  - `auto`    → 生效期内的第一个主题（保持老行为）
  ///  - `<id>`    → 指定主题；不在生效期内则回退原主题
  static RemoteThemeSpec? pickTheme(
      List<RemoteThemeSpec> themes, String choice, DateTime now) {
    if (choice == 'default') return null;
    if (choice == 'auto') {
      // 只有远程「节日主题」参与自动套用；内置配色必须用户主动选
      for (final t in themes) {
        if (!t.builtin && t.isActiveAt(now)) return t;
      }
      return null;
    }
    for (final t in themes) {
      if (t.id == choice) return t.isActiveAt(now) ? t : null;
    }
    return null;
  }

  void _reevaluateTheme() {
    final pick = pickTheme(_themes, Store.settings.themeChoice, _clock());
    _activeTheme = pick;
    K.remoteTheme = pick;
  }

  /// 切换界面主题（'auto' / 'default' / 主题 id），持久化并立即生效
  Future<void> selectTheme(String choice) async {
    await Store.settings.setThemeChoice(choice);
    _reevaluateTheme();
    notifyListeners();
  }

  /// 在 from/to 的边界精确唤醒一次（到点自动上/下线）
  void _scheduleBoundary() {
    if (!_autoSchedule) return;
    _boundaryTimer?.cancel();
    _boundaryTimer = null;
    final spec = _themeSpec;
    if (spec == null) return;

    final now = _clock();
    final candidates = <DateTime>[
      if (spec.from != null) DateTime(spec.from!.year, spec.from!.month, spec.from!.day),
      if (spec.to != null)
        DateTime(spec.to!.year, spec.to!.month, spec.to!.day)
            .add(const Duration(days: 1)),
    ].where((d) => d.isAfter(now)).toList()
      ..sort();

    final next = candidates.isEmpty ? null : candidates.first;
    final delay = next == null
        ? const Duration(minutes: 30) // 没有边界：半小时兜底重算
        : next.difference(now);

    _boundaryTimer = Timer(delay, () {
      _reevaluateTheme();
      notifyListeners();
      _scheduleBoundary();
    });
  }

  void _clearAll() {
    _patch = null;
    _flags = const {};
    _texts = const {};
    _banner = null;
    _themeSpec = null;
    _activeTheme = null;
    _appliedVersion = 0;
    _lastGoodRaw = null;
    K.remoteTheme = null;
  }

  static Future<String> _httpGet(String url) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final req = await client.getUrl(Uri.parse(url));
      req.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      final res = await req.close().timeout(const Duration(seconds: 12));
      if (res.statusCode != 200) {
        throw 'HTTP ${res.statusCode}';
      }
      return await utf8.decoder.bind(res).join();
    } finally {
      client.close(force: true);
    }
  }
}

class _Snapshot {
  final RemotePatch patch;
  const _Snapshot(this.patch);
}

/// 语义化版本比较（a>b 返回正数）；非法输入按 0 处理
int _compareVersion(String a, String b) {
  List<int> parts(String s) {
    final core = s.split('+').first.split('-').first;
    return core.split('.').map((e) => int.tryParse(e) ?? 0).toList();
  }

  final pa = parts(a);
  final pb = parts(b);
  for (var i = 0; i < 3; i++) {
    final x = i < pa.length ? pa[i] : 0;
    final y = i < pb.length ? pb[i] : 0;
    if (x != y) return x - y;
  }
  return 0;
}
