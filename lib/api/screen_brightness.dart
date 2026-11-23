/// 【v2.2.0】屏幕亮度（0–100）
///
/// ## 为什么不用 mpv 的 `brightness`
///
/// 那是**视频画面的 EQ**（只改解码出来的画面），不改屏幕背光 ——
/// 用户说「亮度应该是调整屏幕亮度」就是这一点。两者观感完全不同：
///   · 画面 EQ：黑色被抬灰、UI 不跟着变，看起来「发灰」；
///   · 屏幕亮度：整块屏幕（含 UI）一起变暗，和手机下拉亮度条一致。
///
/// ## 实现
///
/// 走原生 MethodChannel（`MainActivity.kt`）设置
/// `WindowManager.LayoutParams.screenBrightness`：
///   · **不需要权限**（改系统亮度才需要 `WRITE_SETTINGS`）；
///   · 只影响本应用窗口，**退出播放页/切到后台自动恢复系统亮度**；
///   · 0 = 最暗（原生下限 0.01，避免全黑），100 = 当前系统亮度上限。
///
/// 失败一律静默：亮度调节绝不能影响播放。
library;

import 'dart:io';

import 'package:flutter/services.dart' show MethodChannel;

import 'diag_log.dart' show kLog;

class ScreenBrightness {
  static const MethodChannel _ch = MethodChannel('me.koyome.kchan/brightness');

  static bool get supported => Platform.isAndroid || Platform.isIOS;

  /// 设置亮度（0–100）
  static Future<bool> set(double percent) async {
    if (!supported) return false;
    try {
      final v = percent.clamp(0.0, 100.0);
      final ok = await _ch.invokeMethod<bool>('set', {'value': v});
      kLog('[播放] 屏幕亮度 → ${v.round()}');
      return ok ?? false;
    } catch (e) {
      kLog('[播放] 设置屏幕亮度失败（忽略）: $e');
      return false;
    }
  }

  /// 恢复系统亮度（离开播放页时调用）
  static Future<void> reset() async {
    if (!supported) return;
    try {
      await _ch.invokeMethod<bool>('reset');
    } catch (_) {}
  }

  /// 读取当前窗口亮度（0–100）；跟随系统时返回 null
  static Future<int?> current() async {
    if (!supported) return null;
    try {
      return await _ch.invokeMethod<int>('get');
    } catch (_) {
      return null;
    }
  }
}
