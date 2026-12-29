import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import '../api/update_service.dart';
import '../store/local_store.dart';
import '../theme.dart';
import 'k_notice_dialog.dart';

bool _updateCheckInFlight = false;
DateTime? _lastAutoCheckSuccessAt;

/// 手动检查更新与自动弹窗共用互斥锁，避免重复弹窗或并发下载覆盖。
bool tryBeginUpdateFlow() {
  if (_updateCheckInFlight) return false;
  _updateCheckInFlight = true;
  return true;
}

void endUpdateFlow() {
  _updateCheckInFlight = false;
}

@visibleForTesting
void resetAutoUpdateSessionForTest() {
  _updateCheckInFlight = false;
  _lastAutoCheckSuccessAt = null;
}

/// Remember the highest offered release across restarts, including manual checks.
bool shouldShowUpdatePromptForVersion({
  required String candidateVersion,
  required String lastPromptedVersion,
}) {
  if (candidateVersion.trim().isEmpty) return false;
  return lastPromptedVersion.trim().isEmpty ||
      UpdateService.compare(candidateVersion, lastPromptedVersion) > 0;
}

bool canPresentNotices(BuildContext context) {
  final state = WidgetsBinding.instance.lifecycleState;
  return context.mounted &&
      (state == null || state == AppLifecycleState.resumed) &&
      ModalRoute.isCurrentOf(context) != false;
}

/// False means retry when the root page is visible again.
Future<bool> maybePromptUpdate(
  BuildContext context, {
  bool forceCheck = false,
  Duration minCheckInterval = const Duration(minutes: 30),
}) async {
  if (_updateCheckInFlight || !canPresentNotices(context)) return false;
  final last = _lastAutoCheckSuccessAt;
  if (!forceCheck && last != null) {
    final elapsed = DateTime.now().difference(last);
    if (!elapsed.isNegative && elapsed < minCheckInterval) return true;
  }
  _updateCheckInFlight = true;
  try {
    final cur = await UpdateService.currentVersion();
    final info = await UpdateService.check(current: cur);
    if (info != null &&
        shouldShowUpdatePromptForVersion(
          candidateVersion: info.version,
          lastPromptedVersion: Store.settings.updatePromptVersion,
        )) {
      if (!context.mounted || !canPresentNotices(context)) return false;
      final go = await showUpdatePrompt(context, info, current: cur);
      if (shouldShowUpdatePromptForVersion(
        candidateVersion: info.version,
        lastPromptedVersion: Store.settings.updatePromptVersion,
      )) {
        return false;
      }
      if (go && context.mounted) await _downloadAndInstall(context, info);
    }
    _lastAutoCheckSuccessAt = DateTime.now();
    return true;
  } catch (_) {
    return false;
  } finally {
    _updateCheckInFlight = false;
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
  final isWinSetup =
      windows && info.assetName.toLowerCase().endsWith('-setup.exe');
  final detail = ios
      ? '请在官网下载未签名的 IPA，完成签名后安装。'
      : isWinSetup
      ? '在浏览器中下载安装包，双击即可原地覆盖升级，追番和观看记录都会保留。'
      : windows
      ? '在浏览器中下载 ZIP，解压后运行 K酱。'
      : '下载完成后，按系统提示安装。追番和观看记录都会保留。';

  return showKNotice(
    context,
    onShown: () {
      if (!shouldShowUpdatePromptForVersion(
        candidateVersion: info.version,
        lastPromptedVersion: Store.settings.updatePromptVersion,
      )) {
        return;
      }
      Store.settings.setUpdatePromptVersion(info.version);
      Store.settings.setUpdatePromptAtMs(DateTime.now().millisecondsSinceEpoch);
    },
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
        : isWinSetup
        ? '下载安装包'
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
  var disposeDeferredToBar = false;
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
    if (bar != null) {
      disposeDeferredToBar = true;
      bar.closed.whenComplete(progress.dispose);
    }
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
    if (!disposeDeferredToBar) progress.dispose();
  }
}
