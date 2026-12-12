import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import '../api/update_service.dart';
import '../store/local_store.dart';
import '../theme.dart';
import 'k_notice_dialog.dart';

/// 开屏公告结束后再弹出更新提示，手动检查仍可随时使用。
Future<void> maybePromptUpdate(BuildContext context) async {
  final last = Store.settings.updatePromptAtMs;
  final now = DateTime.now().millisecondsSinceEpoch;
  if (last > 0 && now - last < const Duration(days: 1).inMilliseconds) return;
  if (!context.mounted || ModalRoute.isCurrentOf(context) == false) return;
  try {
    final cur = await UpdateService.currentVersion();
    final info = await UpdateService.check(current: cur);
    if (!context.mounted || ModalRoute.isCurrentOf(context) == false) return;
    await Store.settings.setUpdatePromptAtMs(now);
    if (info == null || !context.mounted) return;
    final go = await showUpdatePrompt(context, info, current: cur);
    if (!go || !context.mounted) return;
    await _downloadAndInstall(context, info);
  } catch (_) {
    // 自动检查失败时静默，手动检查在设置页显示错误。
  }
}

Future<bool> showUpdatePrompt(
  BuildContext context,
  UpdateInfo info, {
  required String current,
}) {
  final ios = useIosPresentation;
  final windows = useWindowsPresentation;
  final platform = ios
      ? 'iOS'
      : windows
      ? 'Windows'
      : 'Android';
  final size = info.size > 0
      ? '  ·  ${(info.size / 1048576).toStringAsFixed(1)} MB'
      : '';
  final from = current.isEmpty ? kAppVersionNumber : current;
  final detail = ios
      ? '请在官网下载未签名的 IPA，完成签名后安装。'
      : windows
      ? '在浏览器中下载 ZIP，解压后运行 K酱。'
      : '下载完成后，按系统提示安装。追番和观看记录都会保留。';

  return showKNotice(
    context,
    category: '版本更新',
    title: '发现新版本',
    body: _VersionDetails(
      current: from,
      next: info.version,
      description: detail,
      package: '$platform$size',
    ),
    accept: ios
        ? '前往官网'
        : windows
        ? '下载 ZIP'
        : '下载并安装',
    cancel: '稍后',
  );
}

class _VersionDetails extends StatelessWidget {
  const _VersionDetails({
    required this.current,
    required this.next,
    required this.description,
    required this.package,
  });

  final String current;
  final String next;
  final String description;
  final String package;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(vertical: 15, horizontal: 16),
          decoration: BoxDecoration(
            color: cs.onSurface.withValues(alpha: .048),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: cs.onSurface.withValues(alpha: .06)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 12,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    'v$current',
                    style: theme.textTheme.bodyLarge?.copyWith(
                      color: theme.textTheme.bodySmall?.color,
                      height: 1.2,
                    ),
                  ),
                  Icon(
                    Icons.arrow_forward_rounded,
                    size: 18,
                    color: theme.textTheme.bodySmall?.color,
                  ),
                  Text(
                    'v$next',
                    style: theme.textTheme.bodyLarge?.copyWith(
                      fontSize: 21,
                      height: 1.2,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 7),
              Text(
                package,
                style: theme.textTheme.bodySmall?.copyWith(letterSpacing: .3),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Text(description, style: theme.textTheme.bodyMedium),
      ],
    );
  }
}

Future<void> _downloadAndInstall(BuildContext context, UpdateInfo info) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final progress = ValueNotifier<double>(0);
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? bar;
  try {
    if (Platform.isIOS) return await UpdateService.openIosDownload();
    if (Platform.isWindows) return await UpdateService.openWindowsPackage(info);
    bar = messenger?.showSnackBar(
      SnackBar(
        duration: const Duration(hours: 1),
        behavior: SnackBarBehavior.floating,
        content: ValueListenableBuilder<double>(
          valueListenable: progress,
          builder: (context, value, _) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('正在下载 K酱 v${info.version}   ${(value * 100).floor()}%'),
              const SizedBox(height: 8),
              LinearProgressIndicator(
                value: value > 0 ? value : null,
                borderRadius: BorderRadius.circular(4),
                color: Theme.of(context).colorScheme.onInverseSurface,
                backgroundColor: Theme.of(
                  context,
                ).colorScheme.onInverseSurface.withValues(alpha: .18),
              ),
            ],
          ),
        ),
      ),
    );
    final file = await UpdateService.download(
      info,
      onProgress: (p) => progress.value = p.clamp(0.0, 1.0),
    );
    await UpdateService.install(file);
    bar?.close();
    if (messenger?.mounted == true) {
      messenger!.showSnackBar(const SnackBar(content: Text('请按系统提示完成安装')));
    }
  } catch (error) {
    bar?.close();
    if (messenger?.mounted == true) {
      messenger!.showSnackBar(SnackBar(content: Text('更新失败，$error')));
    }
  } finally {
    progress.dispose();
  }
}
