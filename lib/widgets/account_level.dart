import 'package:flutter/material.dart';

import '../api/account/account_api.dart';

class AccountLevel extends StatelessWidget {
  const AccountLevel({super.key, required this.user});
  final AccountUser user;

  static Color colorFor(int level, bool dark) {
    if (level >= 9) {
      return dark ? const Color(0xffffca76) : const Color(0xff985000);
    }
    if (level >= 7) {
      return dark ? const Color(0xffd1b6ff) : const Color(0xff7346aa);
    }
    if (level >= 4) {
      return dark ? const Color(0xff7ddbc9) : const Color(0xff087367);
    }
    return dark ? const Color(0xffa7ceff) : const Color(0xff326394);
  }

  @override
  Widget build(BuildContext context) {
    final data = user.activity;
    final theme = Theme.of(context);
    if (data == null && !user.isOwner) {
      return Text('等级待同步', style: theme.textTheme.bodySmall);
    }
    final level = user.isOwner ? 10 : data!.level;
    final color = colorFor(level, theme.brightness == Brightness.dark);
    final next = data?.next;
    final progress = level == 10 || data == null || next == null
        ? 1.0
        : ((data.score - data.floor) / (next - data.floor)).clamp(0.0, 1.0);
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => _details(context, level, color),
      child: Padding(
        padding: const EdgeInsets.only(right: 4, bottom: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: .12),
                    borderRadius: BorderRadius.circular(7),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 4,
                    ),
                    child: Text(
                      'Lv.$level',
                      style: theme.textTheme.labelLarge?.copyWith(
                        color: color,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    level == 10 ? '已达最高等级' : '还差 ${next! - data!.score} 分升级',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
                const Icon(Icons.chevron_right_rounded, size: 18),
              ],
            ),
            const SizedBox(height: 9),
            LinearProgressIndicator(
              value: progress,
              color: color,
              backgroundColor: color.withValues(alpha: .13),
              minHeight: 4,
              borderRadius: BorderRadius.circular(4),
            ),
            if (data != null) ...[
              const SizedBox(height: 9),
              Text(
                '活跃 ${data.activeDays} 天  ·  有效观看 ${data.episodes} 集',
                style: theme.textTheme.bodySmall,
              ),
            ],
          ],
        ),
      ),
    );
  }

  void _details(BuildContext context, int level, Color color) {
    final data = user.activity;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      constraints: const BoxConstraints(maxWidth: 480),
      builder: (ctx) {
        final theme = Theme.of(ctx);
        return SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'K酱等级  Lv.$level',
                  style: theme.textTheme.titleLarge?.copyWith(
                    color: color,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 8),
                if (user.isOwner)
                  const Text('站长账号固定为 10 级。')
                else if (data != null)
                  Text('成长值 ${data.score} / 1000'),
                const SizedBox(height: 12),
                if (data != null)
                  for (final entry in [
                    ('注册时长', '${data.registeredDays} 天', '20% · 365 天封顶'),
                    ('登录活跃', '${data.activeDays} 天', '45% · 180 天封顶'),
                    ('有效观看', '${data.episodes} 集', '35% · 500 集封顶'),
                  ])
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(entry.$1),
                      subtitle: Text(entry.$3),
                      trailing: Text(
                        entry.$2,
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                const Divider(height: 24),
                const Text(
                  '同一账号的所有设备合并统计。登录活跃按北京时间每天计一次。观看进度达到 60 秒并同步后计入，同一集只算一次。清除历史不会扣除已获得的成长值。',
                ),
                const SizedBox(height: 12),
                Text('每项按完成比例计分，相加后向下取整。', style: theme.textTheme.bodySmall),
              ],
            ),
          ),
        );
      },
    );
  }
}
