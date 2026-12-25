/// 账号状态（单例）
///
/// 设计要点：
///   1. **本地优先**：没登录也能正常用追番/历史，全部落在本机；
///   2. **一个月免登录**：服务端会话 30 天且滚动顺延，这里启动时只做静默续期，
///      网络失败**不清 token**（只有 401 才清），所以断网/被墙都不会把人踢出去；
///   3. 头像落本地文件，冷启动离线也能显示。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../store/local_store.dart';
import 'account_api.dart';

class Account extends ChangeNotifier {
  Account._();
  static final Account instance = Account._();

  static const _kToken = 'acc_token';
  static const _kExpires = 'acc_expires';
  static const _kUser = 'acc_user';
  static const _kAvatarFrame = 'acc_avatar_frame';

  String? token;
  AccountUser? user;
  int expiresAt = 0;
  String _localAvatarFrame = '';
  DateTime _lastRefreshAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _frameOpSeq = 0;
  Future<void>? _initFuture;
  Future<({bool ok, AccountException? err})>? _refreshFuture;

  bool _checkedOnce = false;
  bool get checkedOnce => _checkedOnce;

  bool get loggedIn => token != null && token!.isNotEmpty;
  bool get hasProfile => user != null;

  /// 当前生效的主页头像框 ID（已登录优先用云端同步值，未登录用本机配置）
  String get effectiveAvatarFrame =>
      loggedIn && user != null ? user!.avatarFrame : _localAvatarFrame;

  /// 还剩几天到期（用于设置页显示，不参与逻辑判断）
  int get daysLeft {
    if (expiresAt <= 0) return 0;
    final ms = expiresAt - DateTime.now().millisecondsSinceEpoch;
    if (ms <= 0) return 0;
    return (ms / 86400000).ceil();
  }

  /// 头像本地缓存文件（离线也能显示）
  File? avatarFile;

  SharedPreferences? _sp;

  Future<void> init() {
    return _initFuture ??= _initImpl();
  }

  Future<void> _initImpl() async {
    try {
      _sp = await SharedPreferences.getInstance();
      token = _sp!.getString(_kToken);
      expiresAt = _sp!.getInt(_kExpires) ?? 0;
      _localAvatarFrame = _sp!.getString(_kAvatarFrame) ?? '';
      final raw = _sp!.getString(_kUser);
      if (raw != null && raw.isNotEmpty) {
        try {
          user = AccountUser.fromJson(jsonDecode(raw) as Map<String, dynamic>);
        } catch (_) {}
      }
      // 过期超过宽限期，或本地仅有残缺 token 缺少用户资料 → 清理后重新登录
      final expiredHard = loggedIn &&
          expiresAt > 0 &&
          DateTime.now().millisecondsSinceEpoch > expiresAt + 3 * 86400000;
      final brokenSession = loggedIn && user == null;
      if (expiredHard || brokenSession) {
        await _clearLocal();
      }
      _prepareAvatarFile();
    } catch (_) {/* 存储不可用也不影响启动 */}
    _checkedOnce = true;
    notifyListeners();

    // 已登录：静默校验（401 才登出；离线/网络抖动保持登录态）；
    // 未登录：立即并发预热最快账号节点，降低用户输入完毕后的登录延迟。
    if (loggedIn && user != null) {
      unawaited(refresh(silent: true));
    } else {
      unawaited(AccountApi.instance.prewarm());
    }
  }

  void _prepareAvatarFile() {
    final u = user;
    final dir = Store.dir;
    if (u == null || dir == null || u.avatarVer <= 0) {
      avatarFile = null;
      return;
    }
    final f = File('${dir.path}${Platform.pathSeparator}avatar_${u.id}_${u.avatarVer}.jpg');
    avatarFile = f.existsSync() ? f : null;
  }

  String _requireToken() {
    final t = token;
    if (t == null || t.isEmpty) {
      throw const AccountException('UNAUTHORIZED', '登录已过期，请重新登录', 401);
    }
    return t;
  }

  /// 拉一次 /me。返回是否仍然有效（并发调用自动复用同一次在途请求）。
  ///
  /// `silent` 为 true 时不抛错（启动阶段用），失败只保留原状态。
  Future<bool> refresh({bool silent = true}) async {
    if (!loggedIn) return false;
    final existing = _refreshFuture;
    if (existing != null) {
      final res = await existing;
      if (!silent && res.err != null) throw res.err!;
      return res.ok;
    }
    final future = _refreshCore();
    _refreshFuture = future;
    try {
      final res = await future;
      if (!silent && res.err != null) throw res.err!;
      return res.ok;
    } finally {
      if (identical(_refreshFuture, future)) _refreshFuture = null;
    }
  }

  Future<({bool ok, AccountException? err})> _refreshCore() async {
    final reqToken = token;
    final reqUid = user?.id;
    if (reqToken == null || reqToken.isEmpty) return (ok: false, err: null);
    try {
      final r = await AccountApi.instance.me(reqToken);
      if (token != reqToken || (reqUid != null && user != null && user!.id != reqUid)) {
        return (ok: false, err: null);
      }
      user = _mergeActivity(r.user);
      expiresAt = r.expiresAt;
      _localAvatarFrame = r.user.avatarFrame;
      _lastRefreshAt = DateTime.now();
      await _persist();
      await _sp?.setString(_kAvatarFrame, _localAvatarFrame);
      _prepareAvatarFile();
      notifyListeners();
      return (ok: true, err: null);
    } on AccountException catch (e) {
      if (token != reqToken) return (ok: false, err: null);
      if (e.isUnauthorized) {
        await _clearLocal();
        notifyListeners();
        return (ok: false, err: null);
      }
      // 网络问题：**不动登录态**（这是「一个月内不提示登录」的关键）
      return (ok: false, err: e);
    }
  }

  /// 节流静默拉取 /me，使站长远程开通/撤销身份认证后无需重新登录即可生效。
  Future<bool> refreshIfStale({
    Duration minInterval = const Duration(seconds: 15),
  }) async {
    if (!loggedIn) return false;
    if (DateTime.now().difference(_lastRefreshAt) < minInterval) return true;
    return refresh(silent: true);
  }

  /// 同步前调用：快到期就续一次。返回 token 是否可用。
  Future<bool> ensureValid() async {
    if (!loggedIn) return false;
    final left = expiresAt - DateTime.now().millisecondsSinceEpoch;
    if (left > 3 * 86400000) return true;
    return refresh(silent: true);
  }

  Future<void> login(String email, String password) async {
    final r = await AccountApi.instance.login(
      email: email,
      password: password,
      device: _deviceLabel(),
    );
    token = r.token;
    expiresAt = r.expiresAt;
    user = _mergeActivity(r.user);
    _checkedOnce = true;
    _lastRefreshAt = DateTime.now();
    // 若登录前在本机选过头像框、而云端尚未设置，则自动带到云端
    if (user!.avatarFrame.isEmpty && _localAvatarFrame.isNotEmpty) {
      final carry = _localAvatarFrame;
      final reqToken = token!;
      final reqUid = user!.id;
      final seq = ++_frameOpSeq;
      user = user!.copyWith(avatarFrame: carry);
      unawaited(AccountApi.instance.updateAvatarFrame(reqToken, carry).then((u) async {
        if (token != reqToken || user?.id != reqUid || seq != _frameOpSeq) return;
        user = _mergeActivity(u);
        await _persist();
        notifyListeners();
      }).catchError((_) {}));
    } else {
      _localAvatarFrame = user!.avatarFrame;
    }
    await _persist();
    await _sp?.setString(_kAvatarFrame, _localAvatarFrame);
    _prepareAvatarFile();
    notifyListeners();
    unawaited(_prefetchAvatar());
  }

  Future<void> register(String email, String password, String name) async {
    final r = await AccountApi.instance.register(
      email: email,
      password: password,
      name: name,
      device: _deviceLabel(),
    );
    token = r.token;
    expiresAt = r.expiresAt;
    user = _mergeActivity(r.user);
    _checkedOnce = true;
    _lastRefreshAt = DateTime.now();
    if (_localAvatarFrame.isNotEmpty) {
      final carry = _localAvatarFrame;
      final reqToken = token!;
      final reqUid = user!.id;
      final seq = ++_frameOpSeq;
      user = user!.copyWith(avatarFrame: carry);
      unawaited(AccountApi.instance.updateAvatarFrame(reqToken, carry).then((u) async {
        if (token != reqToken || user?.id != reqUid || seq != _frameOpSeq) return;
        user = _mergeActivity(u);
        await _persist();
        notifyListeners();
      }).catchError((_) {}));
    }
    await _persist();
    _prepareAvatarFile();
    notifyListeners();
  }

  /// 退出登录：只清账号态，**不动本机追番/历史**（同一台设备的数据仍然有效）
  Future<void> logout() async {
    final t = token;
    if (t != null && t.isNotEmpty) {
      try {
        await AccountApi.instance.logout(t);
      } catch (_) {/* 服务端失败也要本地登出 */}
    }
    await _clearLocal();
    notifyListeners();
  }

  Future<void> updateName(String name) async {
    final reqToken = _requireToken();
    final updated = await AccountApi.instance.updateName(reqToken, name);
    if (token != reqToken) return;
    user = _mergeActivity(updated);
    await _persist();
    notifyListeners();
  }

  /// 切换主页头像框：所有用户可用；已登录时立即同步云端，未登录时保存在本机。
  Future<void> setAvatarFrame(String frameId) async {
    final seq = ++_frameOpSeq;
    _localAvatarFrame = frameId;
    final sp = _sp ??= await SharedPreferences.getInstance();
    await sp.setString(_kAvatarFrame, frameId);
    final reqToken = token;
    if (loggedIn && user != null && reqToken != null) {
      user = user!.copyWith(avatarFrame: frameId);
      await _persist();
      notifyListeners();
      final updated = await AccountApi.instance.updateAvatarFrame(reqToken, frameId);
      // 防止并发切换或中途登出导致旧请求覆盖新状态
      if (!loggedIn || token != reqToken || seq != _frameOpSeq) return;
      user = _mergeActivity(updated);
      _localAvatarFrame = updated.avatarFrame;
      await sp.setString(_kAvatarFrame, _localAvatarFrame);
      await _persist();
      notifyListeners();
      return;
    }
    notifyListeners();
  }

  Future<void> changePassword(String oldPassword, String newPassword) async {
    await AccountApi.instance.changePassword(_requireToken(), oldPassword, newPassword);
  }

  Future<List<SessionInfo>> sessions() => AccountApi.instance.sessions(_requireToken());

  Future<void> revokeSession(String id) =>
      AccountApi.instance.revokeSession(_requireToken(), id);

  Future<void> deleteAccount(String password) async {
    final reqToken = _requireToken();
    await AccountApi.instance.deleteAccount(reqToken, password);
    if (token != reqToken) return;
    await _clearLocal();
    notifyListeners();
  }

  /// 上传头像：字节由原生相册选择器给（已压到 256×256 JPEG）
  Future<void> uploadAvatar(List<int> bytes) async {
    final reqToken = _requireToken();
    final ver = await AccountApi.instance.uploadAvatar(reqToken, bytes);
    if (token != reqToken) return;
    user = user?.copyWith(avatarVer: ver);
    await _persist();
    await _saveAvatarFile(bytes, ver);
    notifyListeners();
  }

  Future<void> removeAvatar() async {
    final reqToken = _requireToken();
    final reqUid = user?.id;
    final ver = await AccountApi.instance.deleteAvatar(reqToken);
    if (token != reqToken) return;
    user = user?.copyWith(avatarVer: ver);
    await _persist();
    final dir = Store.dir;
    if (dir != null && reqUid != null && reqUid.isNotEmpty) {
      try {
        for (final f in dir.listSync()) {
          final n = f.path.split(Platform.pathSeparator).last;
          if (n.startsWith('avatar_${reqUid}_')) f.deleteSync();
        }
      } catch (_) {}
    }
    avatarFile = null;
    notifyListeners();
  }

  String avatarUrl() {
    final u = user;
    if (u == null || u.avatarVer <= 0) return '';
    return AccountApi.instance.avatarUrl(u.id, u.avatarVer);
  }

  Future<void> _saveAvatarFile(List<int> bytes, int ver) async {
    final u = user;
    final dir = Store.dir;
    if (u == null || dir == null) return;
    try {
      final f = File('${dir.path}${Platform.pathSeparator}avatar_${u.id}_$ver.jpg');
      await f.writeAsBytes(bytes, flush: true);
      avatarFile = f;
      // 清掉旧版本
      for (final old in dir.listSync()) {
        final n = old.path.split(Platform.pathSeparator).last;
        if (n.startsWith('avatar_${u.id}_') && n != 'avatar_${u.id}_$ver.jpg') {
          try {
            old.deleteSync();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  /// 首次登录后把头像拉到本地（离线可显示）
  Future<void> _prefetchAvatar() async {
    final u = user;
    final reqToken = token;
    if (u == null || reqToken == null || u.avatarVer <= 0) return;
    if (avatarFile != null) return;
    final url = avatarUrl();
    if (url.isEmpty) return;
    try {
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 8);
      try {
        final req = await client.getUrl(Uri.parse(url));
        final res = await req.close().timeout(const Duration(seconds: 12));
        if (res.statusCode == 200) {
          final bytes = await res.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
          if (bytes.isNotEmpty &&
              token == reqToken &&
              user?.id == u.id &&
              user?.avatarVer == u.avatarVer) {
            await _saveAvatarFile(bytes, u.avatarVer);
            notifyListeners();
          }
        }
      } finally {
        client.close();
      }
    } catch (_) {}
  }

  AccountUser _mergeActivity(AccountUser incoming) {
    final current = user;
    if (current == null || current.id != incoming.id ||
        incoming.activity?.advances(current.activity) == true) {
      return incoming;
    }
    return incoming.copyWith(activity: current.activity);
  }

  void acceptActivity(String uid, String session, AccountActivity? snapshot) {
    final current = user;
    if (current == null || current.id != uid || token != session ||
        snapshot == null || !snapshot.advances(current.activity)) {
      return;
    }
    user = current.copyWith(activity: snapshot);
    final sp = _sp;
    if (sp != null) {
      unawaited(sp.setString(_kUser, jsonEncode(user!.toJson())).catchError((_) => false));
    }
    notifyListeners();
  }

  Future<void> _persist() async {
    final sp = _sp ??= await SharedPreferences.getInstance();
    if (token == null) {
      await sp.remove(_kToken);
      await sp.remove(_kExpires);
      await sp.remove(_kUser);
    } else {
      await sp.setString(_kToken, token!);
      await sp.setInt(_kExpires, expiresAt);
      if (user != null) await sp.setString(_kUser, jsonEncode(user!.toJson()));
    }
  }

  Future<void> _clearLocal() async {
    _frameOpSeq++;
    token = null;
    user = null;
    expiresAt = 0;
    avatarFile = null;
    _localAvatarFrame = '';
    _lastRefreshAt = DateTime.fromMillisecondsSinceEpoch(0);
    final sp = _sp ??= await SharedPreferences.getInstance();
    await sp.remove(_kToken);
    await sp.remove(_kExpires);
    await sp.remove(_kUser);
    await sp.remove(_kAvatarFrame);
  }

  String _deviceLabel() {
    try {
      final v = Platform.operatingSystemVersion;
      // Android 的返回值形如 "Android 14 (SDK 34)"，取前 40 字符够用
      final s = v.length > 40 ? v.substring(0, 40) : v;
      return '${Platform.operatingSystem} · $s';
    } catch (_) {
      return 'K酱';
    }
  }
}
