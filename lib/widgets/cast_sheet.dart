/// 投屏面板（设备发现 / 连接 / 控制）
///
/// 交互按用户习惯来：
///   1. 打开即自动搜索；
///   2. 点设备 = 连接 + 立刻投放当前这一集；
///   3. 已连接时面板变成遥控器（暂停/继续/停止/断开/重连）。
library;

import 'package:flutter/material.dart';
import 'loading.dart';

import '../api/cast/cast_service.dart';
import '../api/cast/dlna_device.dart';
import '../theme.dart';

/// 打开投屏面板并尝试投放 [url]
///
/// 返回值：关闭面板时是否处于投屏状态（播放页据此暂停本地播放）
Future<bool> showCastSheet(
  BuildContext context, {
  required String url,
  required Map<String, String> headers,
  required bool isHls,
  required String title,
}) async {
  final cast = CastService.instance;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    constraints: BoxConstraints(
      maxHeight: MediaQuery.sizeOf(context).height * 0.86,
    ),
    builder: (ctx) => _CastSheet(
      url: url,
      headers: headers,
      isHls: isHls,
      title: title,
      service: cast,
    ),
  );
  return CastService.instance.isCasting;
}

class _CastSheet extends StatefulWidget {
  final String url;
  final Map<String, String> headers;
  final bool isHls;
  final String title;
  final CastService service;

  const _CastSheet({
    required this.url,
    required this.headers,
    required this.isHls,
    required this.title,
    required this.service,
  });

  @override
  State<_CastSheet> createState() => _CastSheetState();
}

class _CastSheetState extends State<_CastSheet> {
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    // 已连接就不重复搜
    if (!widget.service.hasDevice) {
      widget.service.discover();
    }
  }

  Future<void> _connectAndCast(DlnaDevice d) async {
    if (_busy) return;
    setState(() => _busy = true);
    final ok = await widget.service.connect(d);
    if (!ok) {
      if (mounted) setState(() => _busy = false);
      return;
    }
    final casted = await widget.service.startCast(
      url: widget.url,
      headers: widget.headers,
      isHls: widget.isHls,
      title: widget.title,
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (casted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('已投放到「${d.name}」，电视继续播放，手机退出不影响'),
          duration: const Duration(seconds: 3),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: widget.service,
      builder: (context, _) {
        final s = widget.service;
        final connected = s.hasDevice;
        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.cast, size: 18, color: cs.primary),
                  const SizedBox(width: 7),
                  const Expanded(
                    child: Text('投屏到电视',
                        style: TextStyle(
                            fontSize: 15, fontWeight: FontWeight.w700)),
                  ),
                  InkWell(
                    onTap: () => Navigator.of(context).pop(),
                    borderRadius: BorderRadius.circular(20),
                    child: const Padding(
                      padding: EdgeInsets.all(4),
                      child: Icon(Icons.close, size: 18),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),

              if (connected) _connectedCard(s, cs) else _deviceList(s, cs),

              if (s.error.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(s.error,
                    style: TextStyle(fontSize: 11.5, color: cs.error)),
                if (s.hasDevice)
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton.icon(
                      onPressed: _busy
                          ? null
                          : () async {
                              setState(() => _busy = true);
                              await s.reconnect();
                              if (mounted) setState(() => _busy = false);
                            },
                      icon: const Icon(Icons.refresh, size: 16),
                      label: const Text('重连', style: TextStyle(fontSize: 12)),
                    ),
                  ),
              ],

              const SizedBox(height: 10),
              Text(
                '电视与手机需在同一 Wi-Fi；投屏期间手机会在局域网转发视频流，'
                '退出播放页不影响电视继续播放。',
                style: TextStyle(fontSize: 10.5, color: cs.onSurfaceVariant),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _deviceList(CastService s, ColorScheme cs) {
    if (s.phase == CastPhase.discovering) {
      if (useAndroidPresentation) {
        return const Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('正在搜索同一 Wi-Fi 下的电视…'),
            SizedBox(height: 8),
            KListSkeleton(rows: 2),
          ],
        );
      }
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 18),
        child: Row(
          children: [
            const SizedBox(
                width: 16,
                height: 16,
                child: KLoadingMark(strokeWidth: 2)),
            const SizedBox(width: 10),
            Text('正在搜索同一 Wi-Fi 下的电视…',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          ],
        ),
      );
    }
    if (s.devices.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('没有发现可投屏的设备',
              style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant)),
          const SizedBox(height: 6),
          OutlinedButton.icon(
            onPressed: () => s.discover(),
            icon: const Icon(Icons.search, size: 16),
            label: const Text('重新搜索', style: TextStyle(fontSize: 12)),
          ),
        ],
      );
    }
    return Column(
      children: [
        for (final d in s.devices)
          ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.tv, size: 20, color: cs.primary),
            title: Text(d.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13.5)),
            subtitle: Text(
              [d.model, d.host].where((e) => e.isNotEmpty).join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11),
            ),
            trailing: _busy
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: KLoadingMark(strokeWidth: 2))
                : const Icon(Icons.cast_connected, size: 18),
            onTap: _busy ? null : () => _connectAndCast(d),
          ),
        Row(
          children: [
            TextButton.icon(
              onPressed: _busy ? null : () => s.discover(),
              icon: const Icon(Icons.refresh, size: 15),
              label: const Text('重新搜索', style: TextStyle(fontSize: 11.5)),
            ),
          ],
        ),
      ],
    );
  }

  Widget _connectedCard(CastService s, ColorScheme cs) {
    final total = s.durationSec;
    final pos = s.positionSec;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      decoration: BoxDecoration(
        border: Border.all(color: cs.outlineVariant, width: .8),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.tv, size: 16, color: K.accent),
              const SizedBox(width: 6),
              Expanded(
                child: Text(s.device?.name ?? '',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 13.5, fontWeight: FontWeight.w600)),
              ),
              Text(s.phase == CastPhase.error ? '已断开' : (s.playing ? '播放中' : '已暂停'),
                  style: TextStyle(
                      fontSize: 11,
                      color: s.phase == CastPhase.error
                          ? cs.error
                          : (s.playing ? Colors.green.shade600 : cs.onSurfaceVariant))),
            ],
          ),
          const SizedBox(height: 2),
          Text(s.title.isEmpty ? '' : '正在投放：${s.title}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant)),
          if (total > 0) ...[
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(3),
              child: LinearProgressIndicator(
                value: (pos / total).clamp(0.0, 1.0),
                minHeight: 3,
                backgroundColor: cs.surfaceContainerHighest,
                color: K.accent,
              ),
            ),
            const SizedBox(height: 3),
            Text('${_hms(pos)} / ${_hms(total)}',
                style: TextStyle(fontSize: 10, color: cs.onSurfaceVariant)),
          ],
          const SizedBox(height: 6),
          Row(
            children: [
              IconButton(
                tooltip: s.playing ? '暂停' : '继续',
                icon: Icon(s.playing
                    ? Icons.pause_circle_outline
                    : Icons.play_circle_outline),
                onPressed: () => s.playing ? s.pause() : s.play(),
              ),
              IconButton(
                tooltip: '停止投屏',
                icon: const Icon(Icons.stop_circle_outlined),
                onPressed: () => s.stopPlayback(),
              ),
              const Spacer(),
              TextButton(
                onPressed: () async {
                  await s.disconnect();
                  if (mounted) Navigator.of(context).pop();
                },
                child: const Text('断开投屏',
                    style: TextStyle(fontSize: 12, color: Colors.redAccent)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  static String _hms(int s) {
    final h = s ~/ 3600;
    final m = (s % 3600) ~/ 60;
    final sec = s % 60;
    return h > 0
        ? '$h:${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}'
        : '${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
  }
}
