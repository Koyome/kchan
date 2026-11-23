/// 登录 / 注册（同一个页面，顶部切换）
library;

import 'package:flutter/material.dart';
import '../../widgets/loading.dart';
import 'package:flutter/services.dart';

import '../../api/account/account_api.dart';
import '../../api/account/account_service.dart';
import '../../theme.dart';

class LoginPage extends StatefulWidget {
  const LoginPage({super.key, this.startWithRegister = false});

  final bool startWithRegister;

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  late bool _register = widget.startWithRegister;

  final _email = TextEditingController();
  final _pass = TextEditingController();
  final _name = TextEditingController();

  bool _busy = false;
  bool _obscure = true;
  String? _error;

  @override
  void dispose() {
    _email.dispose();
    _pass.dispose();
    _name.dispose();
    super.dispose();
  }

  String? _validate() {
    final e = _email.text.trim();
    if (e.isEmpty) return '请输入邮箱';
    if (!RegExp(r'^[^\s@]+@[^\s@.]+(\.[^\s@.]+)+$').hasMatch(e)) {
      return '邮箱格式不正确';
    }
    if (_pass.text.length < 6) return '密码至少 6 位';
    if (_register && _name.text.trim().length > 24) return '昵称最多 24 个字';
    return null;
  }

  Future<void> _submit() async {
    if (_busy) return;
    final bad = _validate();
    if (bad != null) {
      setState(() => _error = bad);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (_register) {
        await Account.instance.register(
          _email.text.trim(),
          _pass.text,
          _name.text.trim(),
        );
      } else {
        await Account.instance.login(_email.text.trim(), _pass.text);
      }
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } on AccountException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '操作失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _forgot() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('忘记密码'),
        content: const Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('请通过下面的方式联系开发者重置密码：', style: TextStyle(fontSize: 13.5)),
            SizedBox(height: 12),
            SelectableText(
              '2056415316',
              style: TextStyle(
                fontSize: 19,
                fontWeight: FontWeight.w700,
                letterSpacing: 1,
              ),
            ),
            SizedBox(height: 6),
            Text('QQ / 微信同号', style: TextStyle(fontSize: 12)),
            SizedBox(height: 12),
            Text(
              '提供注册邮箱即可，重置后会给你一个临时密码。',
              style: TextStyle(fontSize: 12),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(const ClipboardData(text: '2056415316'));
              Navigator.pop(ctx);
              ScaffoldMessenger.of(context)
                  .showSnackBar(const SnackBar(content: Text('已复制 2056415316')));
            },
            child: const Text('复制号码'),
          ),
          FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('知道了')),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 8,
        title: Text(_register ? '注册账号' : '登录'),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
        children: [
          Text(
            _register ? '创建一个 K酱 账号' : '欢迎回来',
            style: Theme.of(context).textTheme.displaySmall?.copyWith(fontSize: 25),
          ),
          const SizedBox(height: 6),
          Text(
            '账号只用来同步追番与观看历史，不登录也能正常使用全部功能。',
            style: TextStyle(fontSize: 12.5, height: 1.6, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 22),

          _field(
            controller: _email,
            label: '邮箱',
            hint: 'name@example.com',
            keyboard: TextInputType.emailAddress,
            icon: Icons.alternate_email,
          ),
          const SizedBox(height: 14),
          _field(
            controller: _pass,
            label: '密码',
            hint: _register ? '至少 6 位' : '输入密码',
            obscure: _obscure,
            icon: Icons.lock_outline,
            trailing: IconButton(
              onPressed: () => setState(() => _obscure = !_obscure),
              icon: Icon(
                _obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                size: 19,
              ),
            ),
          ),
          if (_register) ...[
            const SizedBox(height: 14),
            _field(
              controller: _name,
              label: '昵称（可留空）',
              hint: '留空就用邮箱前缀',
              icon: Icons.badge_outlined,
            ),
          ],

          if (_error != null) ...[
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: K.accent.withValues(alpha: .08),
                border: Border.all(color: K.accent.withValues(alpha: .35), width: .8),
                borderRadius: BorderRadius.circular(K.radiusSm),
              ),
              child: Row(
                children: [
                  Icon(Icons.error_outline, size: 16, color: K.accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(_error!, style: TextStyle(fontSize: 12.5, color: K.accent)),
                  ),
                ],
              ),
            ),
          ],

          const SizedBox(height: 22),
          SizedBox(
            height: 46,
            child: FilledButton(
              onPressed: _busy ? null : _submit,
              style: FilledButton.styleFrom(
                backgroundColor: K.accent,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(K.radiusSm),
                ),
              ),
              child: _busy
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: KLoadingMark(strokeWidth: 2, color: Colors.white),
                    )
                  : Text(_register ? '注册并登录' : '登录',
                      style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
            ),
          ),

          const SizedBox(height: 14),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                _register ? '已经有账号？' : '还没有账号？',
                style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
              ),
              TextButton(
                onPressed: _busy
                    ? null
                    : () => setState(() {
                          _register = !_register;
                          _error = null;
                        }),
                child: Text(_register ? '去登录' : '去注册',
                    style: TextStyle(fontSize: 12.5, color: K.accent)),
              ),
            ],
          ),
          if (!_register)
            Center(
              child: TextButton(
                onPressed: _forgot,
                child: Text('忘记密码？',
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              ),
            ),
          const SizedBox(height: 10),
          Center(
            child: Text(
              '登录后一个月内无需再次登录',
              style: TextStyle(
                fontFamily: K.monoFamily,
                fontFamilyFallback: K.monoFallback,
                fontSize: 10,
                letterSpacing: .8,
                color: cs.onSurfaceVariant.withValues(alpha: .75),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _field({
    required TextEditingController controller,
    required String label,
    String? hint,
    bool obscure = false,
    TextInputType? keyboard,
    IconData? icon,
    Widget? trailing,
  }) {
    return TextField(
      controller: controller,
      obscureText: obscure,
      keyboardType: keyboard,
      enabled: !_busy,
      style: const TextStyle(fontSize: 14),
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        prefixIcon: icon == null ? null : Icon(icon, size: 18),
        suffixIcon: trailing,
        isDense: true,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(K.radiusSm)),
      ),
    );
  }
}
