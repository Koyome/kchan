/// 身份认证徽章（站长专属 + 站长远程授予的用户认证）
///
/// 认证字段 (`badge` / `badgeLabel`) **完全由服务端下发**：
///   - `owner`       站长认证（服务端按站长邮箱硬锁定）
///   - `verified`    认证用户（钴蓝）
///   - `pioneer`     内测元老（暖琥珀金）
///   - `contributor` 贡献者（松石青）
///   - `partner`     赞助伙伴 / 亲友等特别认证（清雅暮紫）
///   - 空字符串      普通用户（不显示徽章，资料页也不出现「身份认证」项）
library;

import 'package:flutter/material.dart';

class UserBadgeStyle {
  final String text;
  final Color bg;
  final IconData icon;
  final String roleHint;

  const UserBadgeStyle({
    required this.text,
    required this.bg,
    required this.icon,
    required this.roleHint,
  });

  static UserBadgeStyle resolve(
    String badge, {
    String label = '',
    required bool dark,
  }) {
    final key = badge.trim().toLowerCase();
    final custom = label.trim();
    switch (key) {
      case 'owner':
        return UserBadgeStyle(
          text: '站长',
          bg: dark ? const Color(0xFFB33730) : const Color(0xFF9E2B25),
          icon: Icons.verified,
          roleHint: '站长（专属）',
        );
      case 'pioneer':
        final t = custom.isNotEmpty ? custom : '内测元老';
        return UserBadgeStyle(
          text: t,
          bg: dark ? const Color(0xFFB8843E) : const Color(0xFF9A6B2F),
          icon: Icons.star_rounded,
          roleHint: '$t（站长授予）',
        );
      case 'contributor':
        final t = custom.isNotEmpty ? custom : '贡献者';
        return UserBadgeStyle(
          text: t,
          bg: dark ? const Color(0xFF398A7E) : const Color(0xFF2B6E64),
          icon: Icons.verified_user_rounded,
          roleHint: '$t（站长授予）',
        );
      case 'partner':
        final t = custom.isNotEmpty ? custom : '赞助伙伴';
        return UserBadgeStyle(
          text: t,
          bg: dark ? const Color(0xFF7F68AD) : const Color(0xFF64508C),
          icon: Icons.auto_awesome_rounded,
          roleHint: '$t（站长授予）',
        );
      case 'verified':
      default:
        final t = custom.isNotEmpty ? custom : '认证用户';
        return UserBadgeStyle(
          text: t,
          bg: dark ? const Color(0xFF3B79B0) : const Color(0xFF2C5E8A),
          icon: Icons.verified_user_rounded,
          roleHint: '$t（站长授予）',
        );
    }
  }
}

class UserBadge extends StatelessWidget {
  final String badge;
  final String label;

  /// compact = 昵称旁边的小徽章；非 compact 用于资料页头部
  final bool compact;

  const UserBadge({
    super.key,
    required this.badge,
    this.label = '',
    this.compact = true,
  });

  @override
  Widget build(BuildContext context) {
    if (badge.trim().isEmpty) return const SizedBox.shrink();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final style = UserBadgeStyle.resolve(badge, label: label, dark: isDark);
    final h = compact ? 17.5 : 22.0;
    final fs = compact ? 9.8 : 11.5;

    return Semantics(
      label: '${style.text}认证',
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: compact ? 124 : 168),
        child: Container(
          height: h,
          padding: EdgeInsets.symmetric(horizontal: compact ? 5.5 : 8),
          decoration: BoxDecoration(
            color: style.bg,
            borderRadius: BorderRadius.circular(compact ? 4 : 5),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(style.icon, size: compact ? 9.5 : 12, color: Colors.white),
              SizedBox(width: compact ? 2.8 : 4),
              Flexible(
                child: Text(
                  style.text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: fs,
                    height: 1.1,
                    letterSpacing: .4,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 兼容旧调用的站长徽章封装
class OwnerBadge extends StatelessWidget {
  const OwnerBadge({super.key, this.compact = true});

  final bool compact;

  @override
  Widget build(BuildContext context) => UserBadge(
        badge: 'owner',
        label: '站长',
        compact: compact,
      );
}
