/// 账号资料：头像 / 昵称 / 密码 / 登录设备 / 退出 / 注销
library;

import 'dart:async';

import 'package:flutter/material.dart';
import '../../widgets/loading.dart';

import '../../api/account/account_api.dart';
import '../../api/account/account_service.dart';
import '../../api/account/avatar_picker.dart';
import '../../theme.dart';
import '../../widgets/account_avatar.dart';
import '../../widgets/avatar_frame.dart';
import '../../widgets/owner_badge.dart';

class AccountProfilePage extends StatefulWidget {
  const AccountProfilePage({super.key});

  @override
  State<AccountProfilePage> createState() => _AccountProfilePageState();
}

class _AccountProfilePageState extends State<AccountProfilePage> {
  List<SessionInfo> _sessions = const [];
  bool _loadingSessions = false;
  bool _uploading = false;

  @override
  void initState() {
    super.initState();
    _loadSessions();
    unawaited(Account.instance.refreshIfStale(minInterval: const Duration(seconds: 5)));
  }

  Future<void> _loadSessions() async {
    if (!mounted || !Account.instance.loggedIn) return;
    setState(() => _loadingSessions = true);
    try {
      final list = await Account.instance.sessions();
      if (!mounted) return;
      setState(() => _sessions = list);
    } catch (_) {
      // 会话列表失败不影响主流程
    } finally {
      if (mounted) setState(() => _loadingSessions = false);
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  /* ── 头像 ── */

  Future<void> _changeAvatar() async {
    if (_uploading) return;
    setState(() => _uploading = true);
    try {
      final bytes = await AvatarPicker.pick();
      if (bytes == null || !mounted) return;
      await Account.instance.uploadAvatar(bytes);
      _toast('头像已更新');
    } on AccountException catch (e) {
      _toast(e.message);
    } on FormatException catch (e) {
      _toast(e.message);
    } catch (e) {
      _toast('上传失败：$e');
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  Future<void> _removeAvatar() async {
    try {
      await Account.instance.removeAvatar();
      _toast('已恢复默认头像');
    } catch (e) {
      _toast('操作失败：$e');
    }
  }

  /* ── 昵称 ── */

  Future<void> _editName() async {
    final values = await showDialog<List<String>>(
      context: context,
      builder: (_) => _AccountTextDialog(
        title: '修改昵称',
        confirmLabel: '保存',
        fields: [
          _DialogFieldSpec(
            label: '昵称',
            helperText: '最多 24 个字，同步到所有设备',
            initialValue: Account.instance.user?.name ?? '',
            autofocus: true,
            maxLength: 24,
          ),
        ],
      ),
    );
    if (values == null || values.isEmpty) return;
    final t = values.first.trim();
    if (t.isEmpty) {
      _toast('昵称不能为空');
      return;
    }
    try {
      await Account.instance.updateName(t);
      _toast('昵称已更新');
    } on AccountException catch (e) {
      _toast(e.message);
    }
  }

  /* ── 密码 ── */

  Future<void> _changePassword() async {
    final values = await showDialog<List<String>>(
      context: context,
      builder: (_) => const _AccountTextDialog(
        title: '修改密码',
        confirmLabel: '确认修改',
        fields: [
          _DialogFieldSpec(label: '当前密码', obscure: true),
          _DialogFieldSpec(
            label: '新密码',
            helperText: '至少 6 位；改完其它设备要重新登录',
            obscure: true,
          ),
        ],
      ),
    );
    if (values == null || values.length < 2) return;
    try {
      await Account.instance.changePassword(values[0], values[1]);
      _toast('密码已更新，其它设备需要重新登录');
      await _loadSessions();
    } on AccountException catch (e) {
      _toast(e.message);
    }
  }

  /* ── 退出 / 注销 ── */

  Future<void> _logout() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('退出登录？'),
        content: const Text('本机的追番与观看历史会保留，重新登录后继续同步。'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('退出')),
        ],
      ),
    );
    if (ok != true) return;
    await Account.instance.logout();
    if (!mounted) return;
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  Future<void> _deleteAccount() async {
    final values = await showDialog<List<String>>(
      context: context,
      builder: (_) => _AccountTextDialog(
        title: '注销账号？',
        description: '云端的追番、历史、头像会被永久删除，无法恢复。本机数据不受影响。',
        confirmLabel: '确认注销',
        confirmColor: K.accent,
        fields: const [
          _DialogFieldSpec(label: '输入密码确认', obscure: true),
        ],
      ),
    );
    if (values == null || values.isEmpty) return;
    try {
      await Account.instance.deleteAccount(values.first);
      if (!mounted) return;
      _toast('账号已注销');
      if (Navigator.of(context).canPop()) {
        Navigator.of(context).pop();
      }
    } on AccountException catch (e) {
      _toast(e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: Account.instance,
      builder: (context, _) {
        final acc = Account.instance;
        if (!acc.loggedIn || acc.user == null) {
          return Scaffold(
            appBar: AppBar(title: const Text('账号')),
            body: const Center(child: Text('未登录')),
          );
        }
        return Scaffold(
          appBar: AppBar(title: const Text('账号'), titleSpacing: 16),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 36),
            children: [
              /* 头像 + 昵称 */
              Row(
                children: [
                  GestureDetector(
                    onTap: _uploading ? null : _changeAvatar,
                    onLongPress: (acc.user?.avatarVer ?? 0) > 0 ? _removeAvatar : null,
                    child: Stack(
                      children: [
                        AccountAvatar(size: 68, nameFallback: acc.user?.name),
                        Positioned(
                          right: 0,
                          bottom: 0,
                          child: Container(
                            width: 22,
                            height: 22,
                            decoration: BoxDecoration(
                              color: K.accent,
                              shape: BoxShape.circle,
                              border: Border.all(color: cs.surface, width: 2),
                            ),
                            child: _uploading
                                ? const Padding(
                                    padding: EdgeInsets.all(4),
                                    child: KLoadingMark(
                                        strokeWidth: 1.6, color: Colors.white),
                                  )
                                : const Icon(Icons.photo_camera_outlined,
                                    size: 12, color: Colors.white),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                acc.user?.name ?? '',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontSize: 18, fontWeight: FontWeight.w700),
                              ),
                            ),
                            if (acc.user?.hasBadge ?? false) ...[
                              const SizedBox(width: 7),
                              UserBadge(
                                badge: acc.user!.badge,
                                label: acc.user!.effectiveBadgeLabel,
                                compact: false,
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 3),
                        Text(
                          acc.user?.email ?? '',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '点头像更换 · 长按恢复默认',
                          style: TextStyle(
                            fontSize: 10.5,
                            color: cs.onSurfaceVariant.withValues(alpha: .8),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (useWindowsPresentation && (acc.user?.avatarVer ?? 0) > 0)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    onPressed: _uploading ? null : _removeAvatar,
                    child: const Text('恢复默认头像'),
                  ),
                ),
              const SizedBox(height: 20),

              _group('资料', [
                if (acc.user?.hasBadge ?? false)
                  Builder(builder: (ctx) {
                    final isDark = Theme.of(ctx).brightness == Brightness.dark;
                    final st = UserBadgeStyle.resolve(
                      acc.user!.badge,
                      label: acc.user!.effectiveBadgeLabel,
                      dark: isDark,
                    );
                    return _row(
                      icon: Icons.verified_outlined,
                      title: '身份认证',
                      value: st.roleHint,
                      valueColor: st.bg,
                    );
                  }),
                _row(
                  icon: Icons.filter_tilt_shift_rounded,
                  title: '主页头像框',
                  value: avatarFrameById(acc.effectiveAvatarFrame).name,
                  onTap: () => showAvatarFramePicker(context),
                ),
                _row(
                  icon: Icons.badge_outlined,
                  title: '昵称',
                  value: acc.user?.name ?? '',
                  onTap: _editName,
                ),
                _row(
                  icon: isPureDigitsAccountId(acc.user?.email ?? '')
                      ? Icons.dialpad_rounded
                      : Icons.alternate_email,
                  title: isPureDigitsAccountId(acc.user?.email ?? '') ? '数字账号' : '邮箱',
                  value: acc.user?.email ?? '',
                  onTap: null,
                ),
                _row(
                  icon: Icons.key_outlined,
                  title: '修改密码',
                  value: '改完其它设备需要重新登录',
                  onTap: _changePassword,
                ),
              ]),

              const SizedBox(height: 16),
              _group('登录状态', [
                _row(
                  icon: Icons.verified_user_outlined,
                  title: '免登录有效期',
                  value: '还剩 ${acc.daysLeft} 天（自动续期）',
                  onTap: null,
                ),
              ]),

              const SizedBox(height: 16),
              _group(
                '登录设备',
                [
                  if (_loadingSessions)
                    if (useMobilePresentation)
                      const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 4),
                        child: KListSkeleton(rows: 2),
                      )
                    else const Padding(
                      padding: EdgeInsets.symmetric(vertical: 16),
                      child: Center(
                        child: SizedBox(
                          width: 18,
                          height: 18,
                          child: KLoadingMark(strokeWidth: 2),
                        ),
                      ),
                    )
                  else if (_sessions.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 4),
                      child: Text('暂时取不到设备列表',
                          style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                    )
                  else
                    for (final s in _sessions)
                      _sessionRow(s),
                ],
                trailing: IconButton(
                  tooltip: '刷新',
                  onPressed: _loadingSessions ? null : _loadSessions,
                  icon: const Icon(Icons.refresh, size: 18),
                ),
              ),

              const SizedBox(height: 22),
              OutlinedButton(
                onPressed: _logout,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size.fromHeight(44),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(K.radiusSm)),
                ),
                child: const Text('退出登录'),
              ),
              const SizedBox(height: 10),
              TextButton(
                onPressed: _deleteAccount,
                child: Text('注销账号',
                    style: TextStyle(fontSize: 12.5, color: K.accent)),
              ),
              const SizedBox(height: 18),
              Center(
                child: Text(
                  '忘记密码 / 遇到问题：2056415316（QQ 微信同号）',
                  style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _group(String title, List<Widget> children, {Widget? trailing}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
          child: Row(
            children: [
              Text(
                title,
                style: TextStyle(
                  fontFamily: K.monoFamily,
                  fontFamilyFallback: K.monoFallback,
                  fontSize: 10.5,
                  letterSpacing: 1.2,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
              const Spacer(),
              if (trailing != null) trailing,
            ],
          ),
        ),
        Container(
          decoration: BoxDecoration(
            border: Border.all(
                color: Theme.of(context).colorScheme.outlineVariant, width: .8),
            borderRadius: BorderRadius.circular(K.radiusSm),
          ),
          child: Column(children: children),
        ),
      ],
    );
  }

  Widget _row({
    required IconData icon,
    required String title,
    required String value,
    VoidCallback? onTap,
    Color? valueColor,
  }) {
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
        child: Row(
          children: [
            Icon(icon, size: 18, color: cs.onSurfaceVariant),
            const SizedBox(width: 12),
            Text(title, style: const TextStyle(fontSize: 13.5)),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                value,
                textAlign: TextAlign.right,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: valueColor ?? cs.onSurfaceVariant),
              ),
            ),
            if (onTap != null) ...[
              const SizedBox(width: 4),
              Icon(Icons.chevron_right, size: 16, color: cs.onSurfaceVariant),
            ],
          ],
        ),
      ),
    );
  }

  Widget _sessionRow(SessionInfo s) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 11, 8, 11),
      child: Row(
        children: [
          Icon(
            s.current ? Icons.smartphone : Icons.phone_android,
            size: 18,
            color: s.current ? K.accent : cs.onSurfaceVariant,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        s.device.isEmpty ? '未知设备' : s.device,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12.5),
                      ),
                    ),
                    if (s.current) ...[
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                        decoration: BoxDecoration(
                          color: K.accent.withValues(alpha: .12),
                          borderRadius: BorderRadius.circular(3),
                        ),
                        child: Text('本机',
                            style: TextStyle(fontSize: 9, color: K.accent)),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  '最近使用 ${_fmtTime(s.lastUsedAt)}',
                  style: TextStyle(fontSize: 10.5, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
          if (!s.current)
            TextButton(
              onPressed: () async {
                try {
                  await Account.instance.revokeSession(s.id);
                  await _loadSessions();
                  _toast('该设备已下线');
                } catch (e) {
                  _toast('操作失败：$e');
                }
              },
              child: Text('下线',
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant)),
            ),
        ],
      ),
    );
  }

  static String _fmtTime(int ms) {
    if (ms <= 0) return '—';
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    final now = DateTime.now();
    final diff = now.difference(d);
    if (diff.inMinutes < 1) return '刚刚';
    if (diff.inHours < 1) return '${diff.inMinutes} 分钟前';
    if (diff.inDays < 1) return '${diff.inHours} 小时前';
    if (diff.inDays < 30) return '${diff.inDays} 天前';
    return '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
  }
}

class _DialogFieldSpec {
  const _DialogFieldSpec({
    required this.label,
    this.helperText,
    this.initialValue = '',
    this.obscure = false,
    this.autofocus = false,
    this.maxLength,
  });

  final String label;
  final String? helperText;
  final String initialValue;
  final bool obscure;
  final bool autofocus;
  final int? maxLength;
}

/// 独立管理 TextEditingController 生命周期的弹窗，随退场动画自动安全释放，避免内存泄漏或退场报错。
class _AccountTextDialog extends StatefulWidget {
  const _AccountTextDialog({
    required this.title,
    required this.confirmLabel,
    required this.fields,
    this.description,
    this.confirmColor,
  });

  final String title;
  final String? description;
  final String confirmLabel;
  final Color? confirmColor;
  final List<_DialogFieldSpec> fields;

  @override
  State<_AccountTextDialog> createState() => _AccountTextDialogState();
}

class _AccountTextDialogState extends State<_AccountTextDialog> {
  late final List<TextEditingController> _controllers = [
    for (final f in widget.fields) TextEditingController(text: f.initialValue),
  ];

  @override
  void dispose() {
    for (final c in _controllers) {
      c.dispose();
    }
    super.dispose();
  }

  void _submit() {
    Navigator.pop(context, [for (final c in _controllers) c.text]);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.description != null) ...[
            Text(
              widget.description!,
              style: const TextStyle(fontSize: 13, height: 1.6),
            ),
            const SizedBox(height: 14),
          ],
          for (var i = 0; i < widget.fields.length; i++) ...[
            if (i > 0) const SizedBox(height: 10),
            TextField(
              controller: _controllers[i],
              autofocus: widget.fields[i].autofocus,
              obscureText: widget.fields[i].obscure,
              maxLength: widget.fields[i].maxLength,
              decoration: InputDecoration(
                labelText: widget.fields[i].label,
                helperText: widget.fields[i].helperText,
              ),
              onSubmitted: i == widget.fields.length - 1 ? (_) => _submit() : null,
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          style: widget.confirmColor != null
              ? FilledButton.styleFrom(backgroundColor: widget.confirmColor)
              : null,
          onPressed: _submit,
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}
