/// 登录 / 注册页 · Gemini 风格深浅光学玻璃主题
///
/// 支持：
///   - 纯数字账号（5~15 位）与邮箱双模式登录/注册（旧邮箱账号完整兼容）；
///   - 本地优先，不登录也能正常使用全部功能，登录后自动跨端同步；
///   - 挂载即并发预热多节点，降低国内网络延迟与失败率，网络抖动时支持一键重试；
///   - 自适应浅色（晴昼光学玻璃）与深色（深空光学玻璃）两种视觉模式，并支持页内切换。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../api/account/account_api.dart';
import '../../api/account/account_service.dart';
import '../../api/account/sync_engine.dart';
import '../../theme.dart';
import '../../widgets/app_logo.dart';
import '../../widgets/loading.dart';
import '../../widgets/optical_glass_backdrop.dart';

class LoginPage extends StatefulWidget {
  const LoginPage({
    super.key,
    this.startWithRegister = false,
  });

  final bool startWithRegister;

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> with SingleTickerProviderStateMixin {
  late final _mode = AnimationController(
    vsync: this, duration: const Duration(milliseconds: 260),
    value: widget.startWithRegister ? 1 : 0,
  );
  late final Animation<double> _phase = _mode.drive(CurveTween(curve: Curves.easeInOutCubic));
  late final _position = _phase.drive(Tween<AlignmentGeometry>(begin: Alignment.centerLeft, end: Alignment.centerRight));
  late bool _register = widget.startWithRegister;

  final _account = TextEditingController();
  final _pass = TextEditingController();
  final _name = TextEditingController();

  final _accountFocus = FocusNode();
  final _passFocus = FocusNode();
  final _nameFocus = FocusNode();

  bool _busy = false;
  bool _obscure = true;
  bool? _glassDarkOverride;
  String? _error;
  bool _lastWasNetworkError = false;
  bool _lastHasAccountText = false;
  bool _lastIsDigits = false;
  bool _lastIsValidId = false;

  @override
  void initState() {
    super.initState();
    _account.addListener(_onAccountInputChanged);
    // 页面刚打开即并发竞速预热最快账号节点，等用户输完点击登录时已建好 TLS 复用连接
    unawaited(AccountApi.instance.prewarm());
  }

  @override
  void dispose() {
    _mode.dispose();
    _account.removeListener(_onAccountInputChanged);
    _account.dispose();
    _pass.dispose();
    _name.dispose();
    _accountFocus.dispose();
    _passFocus.dispose();
    _nameFocus.dispose();
    super.dispose();
  }

  void _onAccountInputChanged() {
    if (!mounted) return;
    final raw = _account.text.trim();
    final hasText = raw.isNotEmpty;
    final isDigits = isPureDigitsAccountId(raw);
    final isValid = isValidAccountId(raw);
    final needRebuild = _error != null ||
        hasText != _lastHasAccountText ||
        isDigits != _lastIsDigits ||
        isValid != _lastIsValidId;
    _lastHasAccountText = hasText;
    _lastIsDigits = isDigits;
    _lastIsValidId = isValid;
    if (!needRebuild) return;
    setState(() {
      _error = null;
      _lastWasNetworkError = false;
    });
  }

  String? _validate() {
    final raw = _account.text.trim();
    if (raw.isEmpty) return '请输入纯数字账号或邮箱';
    if (!isValidAccountId(raw)) {
      if (RegExp(r'^\d+$').hasMatch(raw)) {
        return '纯数字账号需为 5~15 位数字';
      }
      return '请输入正确的邮箱或 5~15 位纯数字账号';
    }
    if (_pass.text.length < 6) return '密码至少需要 6 位';
    if (_pass.text.length > 128) return '密码过长，请控制在 128 位以内';
    if (_register && _name.text.trim().length > 24) return '昵称最多 24 个字';
    return null;
  }

  Future<void> _submit() async {
    if (_busy) return;
    final bad = _validate();
    if (bad != null) {
      setState(() {
        _error = bad;
        _lastWasNetworkError = false;
      });
      return;
    }
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _busy = true;
      _error = null;
      _lastWasNetworkError = false;
    });
    final id = normalizeAccountId(_account.text) ?? _account.text.trim();
    try {
      if (_register) {
        await Account.instance.register(id, _pass.text, _name.text.trim());
      } else {
        await Account.instance.login(id, _pass.text);
      }
      if (!mounted) return;
      // 登录/注册成功后立即后台挂载云同步
      unawaited(SyncEngine.instance.attach());
      if (ModalRoute.isCurrentOf(context) == true && Navigator.of(context).canPop()) {
        Navigator.of(context).pop(true);
      }
    } on AccountException catch (e) {
      if (!mounted) return;
      if (e.isNetwork) {
        // 遇到网络波动立即后台重测最快通道，方便用户点重试秒过
        unawaited(AccountApi.instance.prewarm(force: true));
      }
      setState(() {
        _error = e.message;
        _lastWasNetworkError = e.isNetwork;
      });
    } catch (e) {
      if (!mounted) return;
      unawaited(AccountApi.instance.prewarm(force: true));
      setState(() {
        _error = '连接异常，请检查网络后重试';
        _lastWasNetworkError = true;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _switchMode(bool toRegister) {
    if (_busy || _register == toRegister) return;
    unawaited(HapticFeedback.selectionClick());
    if (!toRegister && _nameFocus.hasFocus) _passFocus.requestFocus();
    if (MediaQuery.disableAnimationsOf(context)) {
      _mode.value = toRegister ? 1 : 0;
    } else if (toRegister) {
      _mode.forward();
    } else {
      _mode.reverse();
    }
    setState(() {
      _register = toRegister;
      _error = null;
      _lastWasNetworkError = false;
    });
  }

  void _toggleThemeMode() {
    final isDark = _glassDarkOverride ?? (Theme.of(context).brightness == Brightness.dark);
    // 仅在登录页内临时切换浅/深光学玻璃，不覆写全局「跟随系统」主题设置
    setState(() => _glassDarkOverride = !isDark);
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
            Text('请通过以下方式联系开发者重置密码：', style: TextStyle(fontSize: 13.5)),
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
              '提供注册的邮箱或纯数字账号即可，重置后会给你一个临时密码。',
              style: TextStyle(fontSize: 12, height: 1.5),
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
    final baseTheme = Theme.of(context);
    final isDark = _glassDarkOverride ?? (baseTheme.brightness == Brightness.dark);
    final primaryText = isDark ? const Color(0xFFF3F6FC) : const Color(0xFF101521);
    final secondaryText = isDark
        ? const Color(0xFF9AA5BA)
        : const Color(0xFF525D73);
    final rawAccount = _account.text.trim();
    final isDigits = isPureDigitsAccountId(rawAccount);
    final isValidId = isValidAccountId(rawAccount);

    final content = Scaffold(
      backgroundColor: isDark ? const Color(0xff091226) : const Color(0xfff3f7fe),
      body: OpticalGlassBackdrop(
        child: SafeArea(
          child: Stack(
            children: [
              // 主体居中卡片（支持手机键盘弹出与桌面宽屏）
              Positioned.fill(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final compact = constraints.maxHeight < 620;
                    return SingleChildScrollView(
                      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                      padding: EdgeInsets.fromLTRB(
                        20,
                        compact ? 56 : 64,
                        20,
                        28,
                      ),
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          minHeight: (constraints.maxHeight - (compact ? 84 : 92))
                              .clamp(0.0, double.infinity),
                        ),
                        child: Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 416),
                            child: AutofillGroup(
                              child: OpticalGlassCard(
                                padding: EdgeInsets.fromLTRB(
                                  24,
                                  compact ? 22 : 28,
                                  24,
                                  compact ? 20 : 24,
                                ),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    // 品牌徽标与标题
                                    Center(
                                      child: Container(
                                        padding: const EdgeInsets.all(5),
                                        decoration: BoxDecoration(
                                          borderRadius: BorderRadius.circular(19),
                                          gradient: LinearGradient(
                                            begin: Alignment.topLeft,
                                            end: Alignment.bottomRight,
                                            colors: isDark
                                                ? [
                                                    Colors.white.withValues(alpha: 0.16),
                                                    const Color(0xFF60A5FA).withValues(alpha: 0.14),
                                                  ]
                                                : [
                                                    Colors.white.withValues(alpha: 0.95),
                                                    const Color(0xFF93C5FD).withValues(alpha: 0.25),
                                                  ],
                                          ),
                                          border: Border.all(
                                            color: isDark
                                                ? Colors.white.withValues(alpha: 0.14)
                                                : Colors.white.withValues(alpha: 0.85),
                                          ),
                                          boxShadow: [
                                            BoxShadow(
                                              color: isDark
                                                  ? const Color(0xFF3B82F6).withValues(alpha: 0.22)
                                                  : const Color(0xFF2563EB).withValues(alpha: 0.12),
                                              blurRadius: 20,
                                              offset: const Offset(0, 8),
                                            ),
                                          ],
                                        ),
                                        child: const AppLogo(size: 52, radius: 14),
                                      ),
                                    ),
                                    const SizedBox(height: 16),
                                    _modeCaption(
                                      '欢迎回到 K酱', '创建 K酱 账号',
                                      style: TextStyle(
                                        fontFamily: K.serifFamily,
                                        fontFamilyFallback: K.serifFallback,
                                        fontSize: 24,
                                        fontWeight: FontWeight.w700,
                                        letterSpacing: 0.4,
                                        color: primaryText,
                                        height: 1.25,
                                      ),
                                    ),
                                    const SizedBox(height: 6),
                                    _modeCaption(
                                      '登录可跨端同步追番与历史，也可免登录使用',
                                      '可用数字账号或邮箱注册，追番与历史跨端同步',
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        height: 1.5,
                                        color: secondaryText,
                                      ),
                                    ),
                                    const SizedBox(height: 20),

                                    // 登录 / 注册 光学玻璃分段开关
                                    _modeSwitch(isDark, primaryText, secondaryText),
                                    const SizedBox(height: 20),

                                    // 账号输入（纯数字 / 邮箱双模）
                                    _glassField(
                                      controller: _account,
                                      focusNode: _accountFocus,
                                      label: '账号（纯数字 / 邮箱）',
                                      hint: '输入 5~15 位纯数字或邮箱地址',
                                      keyboard: TextInputType.emailAddress,
                                      textInputAction: TextInputAction.next,
                                      autofillHints: const [
                                        AutofillHints.username,
                                        AutofillHints.email,
                                      ],
                                      icon: isDigits
                                          ? Icons.dialpad_rounded
                                          : Icons.alternate_email_rounded,
                                      isDark: isDark,
                                      primaryText: primaryText,
                                      secondaryText: secondaryText,
                                      onSubmitted: (_) => _passFocus.requestFocus(),
                                      trailing: rawAccount.isEmpty
                                          ? null
                                          : Padding(
                                              padding: const EdgeInsets.only(right: 10),
                                              child: _accountTypePill(
                                                isDark: isDark,
                                                isValid: isValidId,
                                                isDigits: isDigits,
                                              ),
                                            ),
                                    ),
                                    const SizedBox(height: 13),

                                    // 密码输入
                                    _glassField(
                                      controller: _pass,
                                      focusNode: _passFocus,
                                      label: '密码',
                                      hint: _register ? '设置至少 6 位登录密码' : '输入登录密码',
                                      obscure: _obscure,
                                      textInputAction: _register
                                          ? TextInputAction.next
                                          : TextInputAction.done,
                                      autofillHints: [
                                        _register
                                            ? AutofillHints.newPassword
                                            : AutofillHints.password,
                                      ],
                                      icon: Icons.lock_outline_rounded,
                                      isDark: isDark,
                                      primaryText: primaryText,
                                      secondaryText: secondaryText,
                                      onSubmitted: (_) {
                                        if (_register) {
                                          _nameFocus.requestFocus();
                                        } else {
                                          unawaited(_submit());
                                        }
                                      },
                                      trailing: IconButton(
                                        tooltip: _obscure ? '显示密码' : '隐藏密码',
                                        onPressed: () =>
                                            setState(() => _obscure = !_obscure),
                                        icon: Icon(
                                          _obscure
                                              ? Icons.visibility_outlined
                                              : Icons.visibility_off_outlined,
                                          size: 19,
                                          color: secondaryText,
                                        ),
                                      ),
                                    ),

                                    AnimatedBuilder(
                                      animation: _mode,
                                      child: Padding(
                                        padding: const EdgeInsets.only(top: 13),
                                        child: _glassField(
                                          controller: _name, focusNode: _nameFocus,
                                          label: '昵称（选填）', hint: '留空将自动使用账号名',
                                          textInputAction: TextInputAction.done, icon: Icons.badge_outlined,
                                          isDark: isDark, primaryText: primaryText, secondaryText: secondaryText,
                                          onSubmitted: (_) => unawaited(_submit()),
                                        ),
                                      ),
                                      builder: (_, child) {
                                        if (!_register && _mode.isDismissed) return const SizedBox.shrink();
                                        return IgnorePointer(ignoring: !_register,
                                          child: ExcludeFocus(excluding: !_register,
                                            child: SizeTransition(
                                              sizeFactor: _phase, alignment: Alignment.topCenter,
                                              child: FadeTransition(opacity: _phase, child: child),
                                            ),
                                          ),
                                        );
                                      },
                                    ),

                                    // 错误提示条（网络异常提供一键重试）
                                    AnimatedSize(
                                      duration: const Duration(milliseconds: 180),
                                      curve: Curves.easeOut,
                                      child: _error == null
                                          ? const SizedBox.shrink()
                                          : Padding(
                                              padding: const EdgeInsets.only(top: 14),
                                              child: _errorBanner(isDark),
                                            ),
                                    ),

                                    const SizedBox(height: 20),

                                    // 主提交按钮（高对比墨曜质感）
                                    SizedBox(
                                      height: 48,
                                      child: FilledButton(
                                        onPressed: _busy ? null : _submit,
                                        style: FilledButton.styleFrom(
                                          backgroundColor: isDark
                                              ? const Color(0xFFF1F5FB)
                                              : const Color(0xFF111622),
                                          foregroundColor: isDark
                                              ? const Color(0xFF0B101B)
                                              : Colors.white,
                                          disabledBackgroundColor: (isDark
                                                  ? const Color(0xFFF1F5FB)
                                                  : const Color(0xFF111622))
                                              .withValues(alpha: 0.55),
                                          elevation: 0,
                                          shape: RoundedRectangleBorder(
                                            borderRadius: BorderRadius.circular(14),
                                          ),
                                        ),
                                        child: _busy
                                            ? Row(
                                                mainAxisAlignment: MainAxisAlignment.center,
                                                children: [
                                                  SizedBox(
                                                    width: 17,
                                                    height: 17,
                                                    child: KLoadingMark(
                                                      strokeWidth: 2,
                                                      color: isDark
                                                          ? const Color(0xFF0B101B)
                                                          : Colors.white,
                                                    ),
                                                  ),
                                                  const SizedBox(width: 10),
                                                  Text(
                                                    _register ? '正在创建账号…' : '正在登录…',
                                                    style: const TextStyle(
                                                      fontFamily: K.sansFamily,
                                                      fontFamilyFallback: K.sansFallback,
                                                      fontSize: 14.5,
                                                      fontWeight: FontWeight.w600,
                                                    ),
                                                  ),
                                                ],
                                              )
                                            : Text(
                                                _register ? '注册并登录' : '登录',
                                                style: const TextStyle(
                                                  fontFamily: K.sansFamily,
                                                  fontFamilyFallback: K.sansFallback,
                                                  fontSize: 15,
                                                  fontWeight: FontWeight.w600,
                                                  letterSpacing: 0.4,
                                                ),
                                              ),
                                      ),
                                    ),

                                    const SizedBox(height: 14),
                                    // Keep the card height stable as the footer changes.
                                    ConstrainedBox(constraints: const BoxConstraints(minHeight: 42), child: Row(
                                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                      children: [
                                        Flexible(child: FittedBox(fit: BoxFit.scaleDown, child: AnimatedBuilder(
                                          animation: Listenable.merge([
                                            AccountApi.instance.activeHost,
                                            AccountApi.instance.probing,
                                          ]),
                                          builder: (_, _) {
                                            final host = AccountApi.instance.activeHost.value;
                                            return _connectionPill(
                                              isDark: isDark,
                                              ready: host != null && host.isNotEmpty,
                                              probing: AccountApi.instance.probing.value,
                                              secondaryText: secondaryText,
                                            );
                                          },
                                        ))),
                                        const SizedBox(width: 6),
                                        if (!_register)
                                          TextButton(
                                            onPressed: _busy ? null : _forgot,
                                            style: TextButton.styleFrom(
                                              visualDensity: VisualDensity.compact,
                                              padding: const EdgeInsets.symmetric(
                                                horizontal: 8,
                                                vertical: 4,
                                              ),
                                            ),
                                            child: Text(
                                              '忘记密码？',
                                              style: TextStyle(
                                                fontSize: 12,
                                                color: secondaryText,
                                              ),
                                            ),
                                          )
                                        else
                                          Text(
                                            '30 天免重复登录',
                                            style: TextStyle(
                                              fontSize: 11.5,
                                              color: secondaryText.withValues(alpha: 0.85),
                                            ),
                                          ),
                                      ],
                                    )),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),

              // 顶部操作条：返回按钮 + 右上角浅/深光学玻璃切换胶囊
              Positioned(
                left: 14,
                right: 14,
                top: 10,
                child: Row(
                  children: [
                    if (Navigator.of(context).canPop())
                      _glassIconButton(
                        isDark: isDark,
                        icon: Icons.arrow_back_ios_new_rounded,
                        tooltip: '返回',
                        onTap: () {
                            FocusScope.of(context).unfocus();
                            if (ModalRoute.isCurrentOf(context) == true) Navigator.of(context).pop(false);
                          },
                      ),
                    const Spacer(),
                    _themeTogglePill(isDark),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );

    return Theme(
      data: _glassDarkOverride == null ? baseTheme : (isDark ? K.dark() : K.light()),
      child: RepaintBoundary(child: ClipRect(child: content)),
    );
  }

  // Reserve the taller caption during a transition; rapid reversals cannot
  // accumulate outgoing children or display both headings at once.
  Widget _modeCaption(String login, String registration, {required TextStyle style}) {
    return Stack(alignment: Alignment.center, children: [
      for (final register in [false, true])
        ExcludeSemantics(
          excluding: register != _register,
          child: FadeTransition(
            opacity: (register ? _phase : ReverseAnimation(_phase)).drive(
              CurveTween(curve: const Interval(.5, 1, curve: Curves.easeOut)),
            ),
            child: Text(register ? registration : login, textAlign: TextAlign.center, style: style),
          ),
        ),
    ]);
  }

  Widget _modeSwitch(bool isDark, Color primaryText, Color secondaryText) {
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: isDark ? Colors.white.withValues(alpha: .06) : const Color(0x0d0f172a),
        borderRadius: BorderRadius.circular(14),
      ),
      child: SizedBox(height: 38, child: Stack(fit: StackFit.expand, children: [
        AlignTransition(
          alignment: _position,
          child: FractionallySizedBox(
            widthFactor: .5, heightFactor: 1,
            child: DecoratedBox(
              key: const ValueKey('login-selection'),
              decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: isDark ? .15 : .95),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: isDark ? Colors.white12 : const Color(0x55cbd5e1)),
                boxShadow: const [BoxShadow(color: Color(0x10000000), blurRadius: 6, offset: Offset(0,2))],
              ),
            ),
          ),
        ),
        Row(children: [
          for (final registration in [false,true])
            Expanded(child: Semantics(
              button: true, selected: registration == _register,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _busy ? null : () => _switchMode(registration),
                child: Center(child: AnimatedDefaultTextStyle(
                  duration: Duration(milliseconds: MediaQuery.disableAnimationsOf(context) ? 0 : 160),
                  style: TextStyle(
                    fontFamily: K.sansFamily,
                    fontFamilyFallback: K.sansFallback,
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: registration == _register ? primaryText : secondaryText),
                  child: Text(registration ? '注册新账号' : '登录'),
                )),
              ),
            )),
        ]),
      ])),
    );
  }

  Widget _accountTypePill({
    required bool isDark,
    required bool isValid,
    required bool isDigits,
  }) {
    final label = isValid ? (isDigits ? '数字' : '邮箱') : '格式';
    final color = isValid
        ? (isDark ? const Color(0xFF60A5FA) : const Color(0xFF2563EB))
        : (isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B));
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: isDark ? 0.16 : 0.10),
        borderRadius: BorderRadius.circular(7),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (isValid) ...[
            Icon(Icons.check_rounded, size: 12, color: color),
            const SizedBox(width: 2),
          ],
          Text(
            label,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  Widget _errorBanner(bool isDark) {
    final accent = isDark ? const Color(0xFFFCA5A5) : const Color(0xFFB91C1C);
    final bg = isDark
        ? const Color(0xFF7F1D1D).withValues(alpha: 0.28)
        : const Color(0xFFFEF2F2).withValues(alpha: 0.90);
    final border = isDark
        ? const Color(0xFFF87171).withValues(alpha: 0.35)
        : const Color(0xFFFCA5A5).withValues(alpha: 0.70);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: bg,
        border: Border.all(color: border, width: 0.9),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(Icons.error_outline_rounded, size: 16, color: accent),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _error!,
              style: TextStyle(fontSize: 12.5, height: 1.4, color: accent),
            ),
          ),
          if (_lastWasNetworkError && !_busy)
            TextButton(
              onPressed: _submit,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                foregroundColor: accent,
              ),
              child: const Text('重试', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
            ),
        ],
      ),
    );
  }

  Widget _connectionPill({
    required bool isDark,
    required bool ready,
    required bool probing,
    required Color secondaryText,
  }) {
    final dot = ready
        ? (isDark ? const Color(0xFF34D399) : const Color(0xFF10B981))
        : probing
            ? (isDark ? const Color(0xFF60A5FA) : const Color(0xFF3B82F6))
            : (isDark ? const Color(0xFFFBBF24) : const Color(0xFFD97706));
    final label = ready
        ? '服务通道就绪'
        : (probing ? '正在优选通道…' : '通道暂不可达 · 点此重测');
    final row = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: dot,
            boxShadow: [
              BoxShadow(color: dot.withValues(alpha: 0.45), blurRadius: 5),
            ],
          ),
        ),
        const SizedBox(width: 6),
        Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            color: secondaryText.withValues(alpha: 0.88),
          ),
        ),
      ],
    );
    if (ready || probing) return row;
    return GestureDetector(
      onTap: () => unawaited(AccountApi.instance.prewarm(force: true)),
      behavior: HitTestBehavior.opaque,
      child: row,
    );
  }

  Widget _themeTogglePill(bool isDark) {
    final fg = isDark ? const Color(0xFFE2E8F0) : const Color(0xFF1E293B);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: _toggleThemeMode,
        borderRadius: BorderRadius.circular(20),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            color: isDark
                ? Colors.white.withValues(alpha: 0.08)
                : Colors.white.withValues(alpha: 0.72),
            border: Border.all(
              color: isDark
                  ? Colors.white.withValues(alpha: 0.14)
                  : Colors.white.withValues(alpha: 0.92),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                isDark ? Icons.light_mode_outlined : Icons.dark_mode_outlined,
                size: 15,
                color: fg,
              ),
              const SizedBox(width: 5),
              Text(
                isDark ? '浅色玻璃' : '深色玻璃',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _glassIconButton({
    required bool isDark,
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    final fg = isDark ? const Color(0xFFE2E8F0) : const Color(0xFF1E293B);
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(20),
          child: Container(
            width: 34,
            height: 34,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: isDark
                  ? Colors.white.withValues(alpha: 0.08)
                  : Colors.white.withValues(alpha: 0.72),
              border: Border.all(
                color: isDark
                    ? Colors.white.withValues(alpha: 0.14)
                    : Colors.white.withValues(alpha: 0.92),
              ),
            ),
            child: Icon(icon, size: 15, color: fg),
          ),
        ),
      ),
    );
  }

  Widget _glassField({
    required TextEditingController controller,
    required FocusNode focusNode,
    required String label,
    required bool isDark,
    required Color primaryText,
    required Color secondaryText,
    String? hint,
    bool obscure = false,
    TextInputType? keyboard,
    TextInputAction? textInputAction,
    Iterable<String>? autofillHints,
    IconData? icon,
    Widget? trailing,
    ValueChanged<String>? onSubmitted,
  }) {
    final fill = isDark
        ? Colors.white.withValues(alpha: 0.06)
        : Colors.white.withValues(alpha: 0.72);
    final restBorder = isDark
        ? Colors.white.withValues(alpha: 0.12)
        : const Color(0xFFCBD5E1).withValues(alpha: 0.75);
    final focusBorder = isDark
        ? const Color(0xFF60A5FA).withValues(alpha: 0.85)
        : const Color(0xFF2563EB).withValues(alpha: 0.78);

    return TextField(
      controller: controller,
      focusNode: focusNode,
      obscureText: obscure,
      keyboardType: keyboard,
      textInputAction: textInputAction,
      autofillHints: autofillHints,
      enabled: !_busy,
      onSubmitted: onSubmitted,
      style: TextStyle(fontSize: 14.5, color: primaryText),
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        labelStyle: TextStyle(fontSize: 13.5, color: secondaryText),
        floatingLabelStyle: TextStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
          color: focusBorder,
        ),
        hintStyle: TextStyle(
          fontSize: 13,
          color: secondaryText.withValues(alpha: 0.62),
        ),
        prefixIcon: icon == null
            ? null
            : Icon(icon, size: 18, color: secondaryText),
        suffixIcon: trailing,
        suffixIconConstraints: const BoxConstraints(minHeight: 36, minWidth: 36),
        filled: true,
        fillColor: fill,
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: restBorder, width: 1),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: focusBorder, width: 1.4),
        ),
        disabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: restBorder.withValues(alpha: 0.45), width: 1),
        ),
      ),
    );
  }
}
