/// 账号头像（本地文件优先 → 网络 → 首字母兜底，自动套用主页头像框）
library;

import 'package:flutter/material.dart';

import '../api/account/account_service.dart';
import '../theme.dart';
import 'avatar_frame.dart';

class AccountAvatar extends StatelessWidget {
  final double size;
  final String? nameFallback;
  final bool showBorder;

  /// 是否套用当前选中的主页头像框（默认开启）
  final bool enableFrame;

  /// 强制预览指定头像框 ID（供头像框选择器实时预览用）
  final String? frameOverride;

  const AccountAvatar({
    super.key,
    this.size = 56,
    this.nameFallback,
    this.showBorder = true,
    this.enableFrame = true,
    this.frameOverride,
  });

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Account.instance,
      builder: (context, _) {
        final acc = Account.instance;
        final file = acc.avatarFile;
        final url = acc.avatarUrl();
        final letter = _letter(acc.user?.name ?? nameFallback ?? '');
        final activeFrame = enableFrame
            ? (frameOverride ?? acc.effectiveAvatarFrame)
            : '';

        Widget fallback() => Container(
              width: size,
              height: size,
              alignment: Alignment.center,
              color: K.accent,
              child: Text(
                letter,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: size * .42,
                  fontWeight: FontWeight.w600,
                  height: 1.0,
                ),
              ),
            );

        Widget img;
        if (file != null) {
          img = Image.file(
            file,
            width: size,
            height: size,
            fit: BoxFit.cover,
            filterQuality: FilterQuality.medium,
            errorBuilder: (_, __, ___) => fallback(),
          );
        } else if (url.isNotEmpty) {
          img = Image.network(
            url,
            width: size,
            height: size,
            fit: BoxFit.cover,
            filterQuality: FilterQuality.medium,
            errorBuilder: (_, __, ___) => fallback(),
            loadingBuilder: (c, child, p) => p == null ? child : fallback(),
          );
        } else {
          img = fallback();
        }

        return AvatarFrameView(
          size: size,
          frameId: activeFrame,
          showDefaultBorder: showBorder,
          child: img,
        );
      },
    );
  }

  static String _letter(String s) {
    final t = s.trim();
    if (t.isEmpty) return 'K';
    final r = t.runes.first;
    return String.fromCharCode(r).toUpperCase();
  }
}
