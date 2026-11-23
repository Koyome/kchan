/// 远程补丁（数据驱动的小幅改动）
///
/// ## 能做什么 / 不能做什么（必须说清楚）
///
/// Flutter release 是 **AOT 编译**，Dart 代码已经在 APK 里编译成机器码，
/// 运行时没有 JIT —— **不存在「下载一段 Dart 代码直接执行」**的合法方案
/// （第三方热更新要么改引擎、要么走插件化，都会破坏签名/稳定性）。
///
/// 所以这里的「补丁」是**数据驱动**的，覆盖的是「改个界面/功能参数」这一类：
///   · `theme`         —— 换肤（主题色、开屏图、文案）
///   · `featureFlags`  —— 功能开关（某个新功能出问题可远程关掉）
///   · `texts`         —— 界面文案替换
///   · `banner`        —— 顶部横幅（活动/通知）
///   · `rules`         —— 播放源规则（已有的规则更新通道）
///
/// 真正的**逻辑**改动仍然要发版 —— 这一点在设置页的说明里也写明了，
/// 不能给用户「什么都能热更」的错误预期。
///
/// ## 完整性校验
///
/// `sha256` 是 `payload` 的规范化 JSON 哈希（见 `canonical_json.dart`）。
/// 校验不过 = 整包丢弃，绝不「先用了再说」。
library;

import 'canonical_json.dart';

class RemotePatch {
  /// 单调递增的补丁版本号（1,2,3…）；只在比本地大时才应用
  final int version;

  /// 便于人看/排障的标识，如 `2026-12-t1`
  final String id;

  /// 最低客户端版本；低于此版本不应用（避免老版本遇到不认识的结构）
  final String? minAppVersion;

  final Map<String, dynamic> payload;

  /// payload 的规范化 sha256（小写 hex，64 字符）
  final String sha256;

  final String note;

  const RemotePatch({
    required this.version,
    required this.id,
    required this.payload,
    required this.sha256,
    this.minAppVersion,
    this.note = '',
  });

  // ── payload 便捷读取 ──

  Map<String, dynamic> get featureFlags {
    final v = payload['featureFlags'];
    if (v is! Map) return const {};
    return {
      for (final e in v.entries)
        if (e.value is bool) e.key.toString(): e.value as bool,
    };
  }

  Map<String, String> get texts {
    final v = payload['texts'];
    if (v is! Map) return const {};
    return {
      for (final e in v.entries)
        if (e.value is String) e.key.toString(): e.value as String,
    };
  }

  Map<String, dynamic>? get themeJson {
    final v = payload['theme'];
    return v is Map ? v.cast<String, dynamic>() : null;
  }

  /// 【v2.2.0】支持一次下发多个主题：
  ///   payload.themes = [ {...}, {...} ]
  /// 同时保留旧的单主题 `payload.theme`（会排在列表最前）。
  List<Map<String, dynamic>> get themesJson {
    final out = <Map<String, dynamic>>[];
    final single = themeJson;
    if (single != null) out.add(single);
    final many = payload['themes'];
    if (many is List) {
      for (final e in many) {
        if (e is Map) out.add(e.cast<String, dynamic>());
      }
    }
    return out;
  }

  Map<String, dynamic>? get bannerJson {
    final v = payload['banner'];
    return v is Map ? v.cast<String, dynamic>() : null;
  }

  /// 解析 + 校验。任何一步不对返回 [ParseError]，由调用方决定回滚/提示。
  static RemotePatchParse parse(Object? raw) {
    if (raw is! Map) {
      return const RemotePatchParse(error: '补丁格式不是对象');
    }
    final m = raw.cast<String, dynamic>();
    final version = _asInt(m['version']);
    if (version == null || version <= 0) {
      return const RemotePatchParse(error: '补丁缺少合法 version');
    }
    final id = (m['id'] ?? '').toString().trim();
    if (id.isEmpty) {
      return const RemotePatchParse(error: '补丁缺少 id');
    }
    final payloadRaw = m['payload'];
    if (payloadRaw is! Map) {
      return const RemotePatchParse(error: '补丁缺少 payload');
    }
    final payload = payloadRaw.cast<String, dynamic>();

    final expect = (m['sha256'] ?? '').toString().trim().toLowerCase();
    if (expect.length != 64) {
      return RemotePatchParse(
          version: version, id: id, error: '补丁缺少 sha256（或长度不对）');
    }
    final actual = sha256HexOfCanonical(payload).toLowerCase();
    if (actual != expect) {
      return RemotePatchParse(
        version: version,
        id: id,
        error: '完整性校验失败（期望 ${expect.substring(0, 8)}…，'
            '实际 ${actual.substring(0, 8)}…）',
      );
    }

    return RemotePatchParse(
      patch: RemotePatch(
        version: version,
        id: id,
        payload: payload,
        sha256: expect,
        minAppVersion: (m['minAppVersion'] ?? '').toString().trim().isEmpty
            ? null
            : (m['minAppVersion'] ?? '').toString().trim(),
        note: (m['note'] ?? '').toString(),
      ),
    );
  }

  static int? _asInt(Object? v) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v.trim());
    return null;
  }
}

/// 解析结果：成功带 [patch]，失败带 [error]（并尽量带上 version/id 便于排障）
class RemotePatchParse {
  final RemotePatch? patch;
  final String? error;
  final int? version;
  final String? id;

  const RemotePatchParse({this.patch, this.error, this.version, this.id});

  bool get ok => patch != null;
}
