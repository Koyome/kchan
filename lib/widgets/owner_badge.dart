/// 站长认证徽章
///
/// 只会在 `AccountUser.badge == 'owner'` 时出现。这个字段**完全由服务端下发**
/// （服务端按邮箱判定），客户端不做任何推断 —— 所以改昵称、改头像都冒充不了。
library;

import 'package:flutter/material.dart';

import '../theme.dart';

class OwnerBadge extends StatelessWidget {
  /// compact = 昵称旁边的小徽章；非 compact 用于资料页的「身份认证」行
  const OwnerBadge({super.key, this.compact = true});

  final bool compact;

  @override
  Widget build(BuildContext context) {
    final h = compact ? 16.0 : 22.0;
    final fs = compact ? 9.5 : 11.5;
    return Semantics(
      label: '站长认证',
      child: Container(
        height: h,
        padding: EdgeInsets.symmetric(horizontal: compact ? 5 : 8),
        decoration: BoxDecoration(
          color: K.accent,
          borderRadius: BorderRadius.circular(4),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.verified, size: compact ? 9 : 12, color: Colors.white),
            SizedBox(width: compact ? 2.5 : 4),
            Text(
              '站长',
              style: TextStyle(
                fontSize: fs,
                height: 1.1,
                letterSpacing: .6,
                fontWeight: FontWeight.w600,
                color: Colors.white,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
