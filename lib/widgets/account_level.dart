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
    if (data == null && !user.isOwner) return const SizedBox.shrink();
    final level = user.isOwner ? 10 : data!.level;
    final color = colorFor(level, theme.brightness == Brightness.dark);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: color.withValues(alpha: .12),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 2),
        child: Text(
          'Lv.$level',
          maxLines: 1,
          style: TextStyle(
            color: color,
            fontWeight: FontWeight.w800,
            fontSize: 10.5,
            height: 1.3,
          ),
        ),
      ),
    );
  }
}
