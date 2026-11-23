import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'loading.dart';

import '../api/update_service.dart';
import '../store/local_store.dart';

/// 【v2.1.12】启动自动检查更新 —— 用**底部横幅（SnackBar）**而不是对话框。
///
/// 为什么不用 showDialog：对话框是 Navigator 路由，会被别处的
/// `Navigator.pop` 误弹（公告关闭时就发生过：更新窗只显示 2 秒被带走）。
/// SnackBar 不属于路由栈，**不可能被任何导航操作关掉**，也不会挡住操作。
Future<void> maybePromptUpdate(BuildContext context) async {
  if (Platform.isIOS) return;
  // 24 小时节流：避免每次冷启动都请求
  final last = Store.settings.updatePromptAtMs;
  final now = DateTime.now().millisecondsSinceEpoch;
  if (last > 0 && now - last < 24 * 60 * 60 * 1000) return;
  if (!context.mounted) return;

  UpdateInfo? info;
  try {
    info = await UpdateService.check();
  } catch (_) {
    return;
  }
  // 无论是否发现新版本都记一次，避免频繁请求
  await Store.settings.setUpdatePromptAtMs(now);
  if (info == null || !context.mounted) return;

  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;

  final size =
      info.size > 0 ? '${(info.size / 1024 / 1024).toStringAsFixed(1)}MB' : '';
  messenger.showSnackBar(
    SnackBar(
      duration: const Duration(hours: 12),
      behavior: SnackBarBehavior.floating,
      content: Text(Platform.isWindows
          ? '发现 Windows 新版本 v${info.version}  $size'
          : '发现新版本 v${info.version}  $size\n可在应用内直接更新，数据不会丢失'),
      action: SnackBarAction(
        label: Platform.isWindows ? '下载 ZIP' : '立即更新',
        onPressed: () => _downloadAndInstall(context, info!),
      ),
    ),
  );
}

Future<void> _downloadAndInstall(BuildContext context, UpdateInfo info) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (Platform.isWindows) {
    try {
      await UpdateService.openWindowsPackage(info);
    } catch (e) {
      messenger?.showSnackBar(SnackBar(content: Text('无法下载更新：$e')));
    }
    return;
  }
  final progress = ValueNotifier<double>(0);
  messenger?.showSnackBar(SnackBar(
    duration: const Duration(hours: 1),
    content: ValueListenableBuilder<double>(
      valueListenable: progress,
      builder: (_, v, __) => Row(
        children: [
          const SizedBox(
              width: 14,
              height: 14,
              child: KLoadingMark(
                  strokeWidth: 2, color: Colors.white)),
          const SizedBox(width: 12),
          Expanded(
              child:
                  Text('正在下载更新… ${(v * 100).toStringAsFixed(0)}%')),
        ],
      ),
    ),
  ));
  try {
    final f =
        await UpdateService.download(info, onProgress: (p) => progress.value = p);
    await UpdateService.install(f);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(
      const SnackBar(content: Text('已调起安装器，请点「安装」完成更新')),
    );
  } catch (e) {
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(SnackBar(content: Text('更新失败：$e')));
  }
}
