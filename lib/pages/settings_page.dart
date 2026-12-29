/// 设置页：数据源镜像 / 图片代理 / 播放源 / 外观 / 数据管理 / 关于
library;

import 'announcement_history_page.dart';
import 'ad_removal_log_page.dart';
import 'dart:io' show Platform, Process, ProcessException;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../api/account/account_service.dart';
import '../api/bangumi_api.dart';
import '../api/self_check.dart';
import '../api/update_service.dart';
import '../widgets/update_prompt.dart';
import '../api/danmaku_api.dart' show DandanCredentials;
import '../widgets/danmaku_controls.dart';
import '../api/follow_updates.dart';
import '../api/kazumi_rules.dart' show BuiltinRules, RuleRegistry;
import '../api/remote/remote_config.dart';
import '../api/rule_update.dart';
import '../api/source_groups.dart';
import '../api/source_health.dart';
import 'source_access_page.dart';
import '../api/super_resolution.dart';
import '../api/system_proxy.dart';
import '../api/video_sources.dart';
import '../store/local_store.dart';
import '../widgets/playback_levels.dart';
import '../theme.dart';
import '../widgets/app_logo.dart';
import '../widgets/avatar_frame.dart';
import '../widgets/loading.dart';
import '../widgets/solar_icon.dart';

enum _SettingsSection {
  sources('播放线路', 'playlist', Icons.playlist_play),
  playback('播放', 'play-circle', Icons.play_circle_outline),
  danmaku('弹幕', 'chat-round', Icons.subtitles_outlined),
  appearance('外观', 'palette', Icons.palette_outlined),
  data('本地数据', 'database', Icons.storage_outlined),
  network('网络自检', 'wi-fi-router', Icons.wifi),
  about('关于', 'info-circle', Icons.info_outline);

  const _SettingsSection(this.title, this.icon, this.fallback);
  final String title;
  final String icon;
  final IconData fallback;
}

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key}) : _section = null;
  const SettingsPage._category(this._section);
  final _SettingsSection? _section;
  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  static const _links = MethodChannel('me.koyome.kchan/links');

  Future<void> _openLink(String url) async {
    try {
      if (useWindowsPresentation) {
        await Process.start('rundll32', ['url.dll,FileProtocolHandler', url]);
        return;
      }
      await _links.invokeMethod<void>('open', url);
      return;
    } on PlatformException {
      // The system could not resolve an activity for the link.
    } on MissingPluginException {
      // The running app has no native link handler.
    } on ProcessException {
      // The system could not start its link handler.
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('无法打开链接，请检查默认浏览器。')),
    );
  }
  final _customBaseCtl = TextEditingController();
  final _imgPrefixCtl = TextEditingController();
  final _danmakuIdCtl = TextEditingController();
  final _danmakuAggCtl = TextEditingController();
  final _danmakuSecretCtl = TextEditingController();
  final _proxyUrlCtl = TextEditingController();
  bool _probing = false;
  List<({String base, int latencyMs})>? _probeResult;

  // ── 网络自检（v2.1.12）──
  bool _checking = false;
  List<SelfCheckItem>? _checks;

  // ── 应用内更新（v2.1.12）──
  bool _updating = false;
  String _updateMsg = '';

  // ── 远程配置（主题/补丁）──
  bool _remoteChecking = false;

  Future<void> _checkRemoteConfig() async {
    if (_remoteChecking) return;
    setState(() => _remoteChecking = true);
    final r = await RemoteConfig.instance.check(force: true);
    if (!mounted) return;
    setState(() => _remoteChecking = false);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(r.message),
      duration: const Duration(seconds: 3),
    ));
  }

  Future<void> _checkAppUpdate() async {
    if (_updating || !tryBeginUpdateFlow()) return;
    setState(() {
      _updating = true;
      _updateMsg = '正在检查…';
    });
    try {
      final cur = await UpdateService.currentVersion();
      final info = await UpdateService.check(current: cur);
      if (!mounted) return;
      if (info == null) {
        setState(() {
          _updating = false;
          _updateMsg = '已是最新版本（v${cur.isEmpty ? "?" : cur}）';
        });
        return;
      }
      final go = await showUpdatePrompt(context, info, current: cur);
      if (!mounted) return;
      if (go != true) {
        if (mounted) setState(() { _updating = false; _updateMsg = '已取消'; });
        return;
      }
      if (Platform.isIOS) {
        await UpdateService.openIosDownload();
        if (mounted) setState(() {
          _updating = false;
          _updateMsg = '已打开官网，请下载 IPA 并自行签名安装';
        });
        return;
      }
      if (Platform.isWindows) {
        await UpdateService.openWindowsPackage(info);
        if (mounted) setState(() {
          _updating = false;
          _updateMsg = '已在浏览器打开 Windows 下载链接';
        });
        return;
      }
      setState(() => _updateMsg = '下载中 0%');
      final f = await UpdateService.download(info, onProgress: (p) {
        if (!mounted) return;
        setState(() => _updateMsg = '下载中 ${(p * 100).toStringAsFixed(0)}%');
      });
      if (!mounted) return;
      setState(() => _updateMsg = '正在调起安装器…');
      await UpdateService.install(f);
      if (!mounted) return;
      setState(() {
        _updating = false;
        _updateMsg = '已调起安装器，请点「安装」完成更新';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _updating = false;
        _updateMsg = '更新失败：$e';
      });
    } finally {
      endUpdateFlow();
    }
  }

  Future<void> _runSelfCheck() async {
    if (_checking) return;
    setState(() {
      _checking = true;
      _checks = null;
    });
    List<SelfCheckItem> r;
    try {
      r = await runNetworkSelfCheck();
    } catch (e) {
      r = [SelfCheckItem('自检', false, '$e', 0)];
    }
    if (!mounted) return;
    setState(() {
      _checking = false;
      _checks = r;
    });
  }

  /// 设置页里已展开的「线路大类」（v1.9.3）
  final Set<SourceKind> _expandedKinds = {};

  /// 规则库更新（v2.1.0）：手动刷新中的转圈与最近一次结果
  bool _ruleUpdating = false;
  late final Future<String> _aboutVersion = UpdateService.currentVersion();
  RuleUpdateReport? _ruleReport;

  /// 追番更新检测（v2.1.0）：手动检测中的转圈
  bool _followScanning = false;

  /// 把当前的源开关 + 线路大类偏好写回本地存储。
  ///
  /// 【为什么要显式保存】`SourceRegistry` 是静态状态，改完只活在内存里；
  /// 不落盘的话重启就回到默认，用户会以为「设置了没用」。
  Future<void> _persistSourcePrefs() async {
    final all = SourceRegistry.sources;
    final overrides = <String, bool>{
      for (final s in all) s.name: s.enabled,
    };
    await Store.settings.setSourceOverrides(overrides);
    await Store.settings.setSourceGroups(SourceRegistry.groupPrefs.toJson());
  }

  @override
  void initState() {
    super.initState();
    _customBaseCtl.text = Store.settings.customBase;
    _imgPrefixCtl.text = Store.settings.imageProxyPrefix;
    _danmakuAggCtl.text = Store.settings.danmakuApiBaseUrl;
    _danmakuIdCtl.text = Store.settings.danmakuAppId;
    _danmakuSecretCtl.text = Store.settings.danmakuAppSecret;
    _proxyUrlCtl.text = Store.settings.proxyManualUrl;
  }

  @override
  void dispose() {
    _customBaseCtl.dispose();
    _imgPrefixCtl.dispose();
    _danmakuAggCtl.dispose();
    _danmakuIdCtl.dispose();
    _danmakuSecretCtl.dispose();
    _proxyUrlCtl.dispose();
    super.dispose();
  }

  Future<void> _probe() async {
    setState(() {
      _probing = true;
      _probeResult = null;
    });
    final r = await BangumiApiHolder.api.probe();
    if (!mounted) return;
    setState(() {
      _probeResult = r;
      _probing = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final section = widget._section;
    if (useMobilePresentation && section == null) return _categoryIndex(cs);
    return Scaffold(
        appBar: AppBar(
        titleSpacing: section == null ? 16 : null,
        title: Text(section?.title ?? '设置'),
      ),
      body: AnimatedBuilder(
        animation: Store.settings,
        builder: (context, _) => ListView(
          padding: const EdgeInsets.only(bottom: 32),
          children: [
            if (section == null || section == _SettingsSection.sources) ...[
              if (!useMobilePresentation) K.sectionLabel('播放源（线路）', cs.onSurface),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // 【v2.1.12】按用户要求：不再显示「播放源（线路）」的说明文字
                    ListenableBuilder(
                      listenable: SourceRegistry.revision,
                      builder: (_, _) => _sourceGroupSection(cs),
                    ),
                  ],
                ),
              ),
            ],

            if (section == null || section == _SettingsSection.danmaku) ...[
              if (!useMobilePresentation) K.sectionLabel('弹幕', cs.onSurface),
              SwitchListTile(
                title: const Text('播放时加载弹幕', style: TextStyle(fontSize: 14)),
                subtitle: useMobilePresentation ? null : Text(
                  // 【修】原来只判 `danmakuAppId.isEmpty`（用户手填的字段），
                  // 于是**打了内置凭证的包也显示「哔哩哔哩（免配置）」**，
                  // 手机上看起来就像「弹弹play 没接入」。
                  // 正确判据是 DandanCredentials.resolve 的结果：
                  // 用户填了用用户的，没填用编译期注入的。
                  () {
                    final (id, _) = DandanCredentials.resolve(
                      Store.settings.danmakuAppId,
                      Store.settings.danmakuAppSecret,
                    );
                    if (id.isEmpty) {
                      return '当前来源：哔哩哔哩（免配置）\n'
                          '填入下方弹弹play凭证后会优先使用它';
                    }
                    final builtin = DandanCredentials.builtinAppId.isNotEmpty &&
                        Store.settings.danmakuAppId.isEmpty;
                    return builtin
                        ? '当前来源：弹弹play（内置凭证，开箱即用）+ 哔哩哔哩兜底'
                        : '当前来源：弹弹play（已配置）+ 哔哩哔哩兜底';
                  }(),
                  style: const TextStyle(fontSize: 11.5),
                ),
                value: Store.settings.danmakuEnabled,
                activeThumbColor: K.accent,
                onChanged: (v) => Store.settings.setDanmakuEnabled(v),
              ),
              if (useMobilePresentation) DanmakuControls(settings: Store.settings),
              // ---- 弹幕聚合实例（覆盖率关键）----
              //
              // 为什么放在最前面：B站单源实测只覆盖约 85%
              // （进击的巨人 / 我推的孩子 / Code Geass R2 等版权受限的番拿不到）。
              // 自建 danmu_api 聚合实例后，这些番都能拿到弹幕。
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                child: Text(
                  useMobilePresentation ? '弹幕聚合' : '弹幕聚合实例（强烈建议 · 免费）',
                  style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: Store.settings.danmakuApiBaseUrl.isNotEmpty
                          ? K.accent
                          : cs.onSurface.withValues(alpha: 0.75)),
                ),
              ),
              if (!useMobilePresentation)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                child: Text(
                  Store.settings.danmakuApiBaseUrl.isNotEmpty
                      ? '已配置：聚合「爱优腾芒哔巴」等十多个源的弹幕，覆盖率最高'
                      : '默认只用 B站（免配置），但其番剧库只收录约八成作品，'
                          '进击的巨人 / 我推的孩子 / Code Geass 这类会没有弹幕。\n'
                          '部署一个免费聚合实例即可让这些番也有弹幕：'
                          '打开 github.com/huangxd-/danmu_api 按 README 一键部署到 '
                          'Vercel / Netlify / Cloudflare，然后把地址填在下面。',
                  style: TextStyle(
                      fontSize: 11,
                      height: 1.5,
                      color: cs.onSurface.withValues(alpha: 0.55)),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _danmakuAggCtl,
                        decoration: const InputDecoration(
                          labelText: '聚合实例地址',
                          hintText: 'https://你的实例.vercel.app',
                          prefixIcon: Icon(Icons.hub_outlined, size: 18),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: FilledButton(
                        onPressed: () async {
                          await Store.settings
                              .setDanmakuApiBaseUrl(_danmakuAggCtl.text);
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(_danmakuAggCtl.text.trim().isEmpty
                                  ? '已清空，只用 B站弹幕'
                                  : '已保存，下次播放生效'),
                            ),
                          );
                          setState(() {});
                        },
                        child: const Text('保存'),
                      ),
                    ),
                  ],
                ),
              ),
              if (Store.settings.danmakuEnabled)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // 不透明度
                      Row(
                        children: [
                          const SizedBox(
                              width: 64,
                              child: Text('不透明度',
                                  style: TextStyle(fontSize: 12.5))),
                          Expanded(
                            child: Slider(
                              value: Store.settings.danmakuOpacity,
                              min: 0.1,
                              max: 1.0,
                              divisions: 18,
                              label:
                                  '${(Store.settings.danmakuOpacity * 100).round()}%',
                              activeColor: K.accent,
                              onChanged: (v) => Store.settings.setDanmakuOpacity(v),
                            ),
                          ),
                          SizedBox(
                            width: 44,
                            child: Text(
                              '${(Store.settings.danmakuOpacity * 100).round()}%',
                              style: const TextStyle(fontSize: 12),
                              textAlign: TextAlign.right,
                            ),
                          ),
                        ],
                      ),
                      // 字号
                      Row(
                        children: [
                          const SizedBox(
                              width: 64,
                              child: Text('弹幕字号',
                                  style: TextStyle(fontSize: 12.5))),
                          Expanded(
                            child: Slider(
                              value: Store.settings.danmakuFontSize,
                              min: 10,
                              max: 40,
                              divisions: 30,
                              label:
                                  '${Store.settings.danmakuFontSize.round()}',
                              activeColor: K.accent,
                              onChanged: (v) =>
                                  Store.settings.setDanmakuFontSize(v),
                            ),
                          ),
                          SizedBox(
                            width: 44,
                            child: Text(
                              '${Store.settings.danmakuFontSize.round()}',
                              style: const TextStyle(fontSize: 12),
                              textAlign: TextAlign.right,
                            ),
                          ),
                        ],
                      ),
                      if (!useMobilePresentation)
                      Padding(
                        padding: const EdgeInsets.only(top: 4, bottom: 8),
                        child: Text(
                          '说明：B站弹幕只覆盖其番剧库已收录的作品；'
                          '未收录的番会显示「未找到弹幕」，不影响播放。',
                          style: TextStyle(
                              fontSize: 11,
                              color: cs.onSurface.withValues(alpha: 0.55)),
                        ),
                      ),
                    ],
                  ),
                ),

              // ---- 弹弹play 凭证（可选，审核通过后填入即生效）----
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                child: Text(
                  useMobilePresentation ? '弹弹play' : '弹弹play（可选 · 待审核）',
                  style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurface.withValues(alpha: 0.75)),
                ),
              ),
              if (!useMobilePresentation)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
                child: Text(
                  '弹弹play 接口需要开放平台凭证（实测无凭证一律 403）。'
                  '到 doc.dandanplay.com/open 注册应用，把两项填在这里即可启用；'
                  '未填写时自动只用 B站。',
                  style: TextStyle(
                      fontSize: 11,
                      color: cs.onSurface.withValues(alpha: 0.55)),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  children: [
                    TextField(
                      controller: _danmakuIdCtl,
                      decoration: const InputDecoration(
                        labelText: 'AppId',
                        hintText: '弹弹play开放平台 AppId',
                        prefixIcon: Icon(Icons.key_outlined, size: 18),
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _danmakuSecretCtl,
                      obscureText: true,
                      decoration: const InputDecoration(
                        labelText: 'AppSecret',
                        hintText: '弹弹play开放平台 AppSecret',
                        prefixIcon: Icon(Icons.lock_outline, size: 18),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: FilledButton(
                        onPressed: () {
                          Store.settings.setDanmakuCredentials(
                              _danmakuIdCtl.text, _danmakuSecretCtl.text);
                          ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('弹幕凭证已保存')));
                        },
                        child: const Text('保存凭证'),
                      ),
                    ),
                  ],
                ),
              ),
            ],

            if (section == null || section == _SettingsSection.playback) ...[
              if (!useMobilePresentation) K.sectionLabel('播放', cs.onSurface),
              if (useMobilePresentation)
                const ExpansionTile(
                  title: Text('亮度与音量', style: TextStyle(fontSize: 14)),
                  children: [PlaybackLevels()],
                ),
              SwitchListTile(
                title: Text(useMobilePresentation || Platform.isWindows ? '自动连播' : '播完自动标记已看',
                    style: const TextStyle(fontSize: 14)),
                subtitle: useMobilePresentation ? null : Text(
                  Platform.isWindows ? '播放结束后自动切换到下一集' : '观看进度超过 80% 或播放结束时自动记录',
                  style: const TextStyle(fontSize: 11.5),
                ),
                value: Store.settings.autoNext,
                activeThumbColor: K.accent,
                onChanged: (v) => setState(() => Store.settings.setAutoNext(v)),
              ),
              SwitchListTile(
                title: const Text('广告过滤', style: TextStyle(fontSize: 14)),
                subtitle: const Text(
                  '播放前移除 HLS 清单中的广告与疑似广告分片',
                  style: TextStyle(fontSize: 11.5),
                ),
                value: Store.settings.adFilterEnabled,
                activeThumbColor: K.accent,
                onChanged: Store.settings.setAdFilterEnabled,
              ),
              if (useMobilePresentation)
                ListTile(
                  title: const Text('广告过滤日志', style: TextStyle(fontSize: 14)),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                    builder: (_) => const AdRemovalLogPage(),
                  )),
                ),
              if (SuperResolution.supported) ..._superResolutionSettings(),
            ],

            if (section == null || section == _SettingsSection.appearance) ...[
              if (!useMobilePresentation) K.sectionLabel('外观', cs.onSurface),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: SegmentedButton<int>(
                  segments: const [
                    ButtonSegment(value: 0, label: Text('跟随系统'), icon: Icon(Icons.brightness_auto, size: 16)),
                    ButtonSegment(value: 1, label: Text('浅色'), icon: Icon(Icons.light_mode, size: 16)),
                    ButtonSegment(value: 2, label: Text('深色'), icon: Icon(Icons.dark_mode, size: 16)),
                  ],
                  selected: {Store.settings.themeMode},
                  onSelectionChanged: (s) => Store.settings.setThemeMode(s.first),
                ),
              ),
              // 【v2.2.0】远程主题：合并进「外观」，不再单独占一节；
              // 补丁状态不对用户展示（仍照常校验/应用/回滚）。
              Padding(
                padding: const EdgeInsets.only(left: 16, right: 16, top: 6),
                child: AnimatedBuilder(
                  animation: RemoteConfig.instance,
                  builder: (context, _) {
                    final rc = RemoteConfig.instance;
                    final active = rc.activeTheme;
                    final configured = rc.configuredTheme;
                    String line;
                    if (active != null && active.builtin) {
                      line = '当前：${active.name}（内置配色，常驻）';
                    } else if (active != null) {
                      final f = active.from;
                      final to = active.to;
                      final range = (f == null && to == null)
                          ? '长期'
                          : '${f == null ? "即日" : "${f.month}月${f.day}日"}'
                              ' – ${to == null ? "长期" : "${to.month}月${to.day}日"}';
                      line = '生效中：${active.name}（$range）';
                    } else if (Store.settings.themeChoice == 'default') {
                      line = configured == null
                          ? '默认配色（纸墨朱红）'
                          : '已选择原主题（节日主题「${configured.name}」已关闭）';
                    } else if (configured != null) {
                      line = '「${configured.name}」已配置，未到生效时间，当前为默认配色';
                    } else {
                      line = '默认配色（纸墨朱红）';
                    }
                    final monochrome = useMobilePresentation || useWindowsPresentation;
                    if (monochrome) line = active?.name ?? '黑白';
                    final bad = rc.status == RemoteConfigStatus.error ||
                        rc.status == RemoteConfigStatus.rolledBack;
                    final chips = <Widget>[
                      _themeChip('auto', '自动'),
                      _themeChip('default', monochrome ? '黑白' : '原主题'),
                      for (final t in rc.themes)
                        _themeChip(
                          t.id,
                          t.isActiveAt(DateTime.now()) ? t.name : '${t.name}（未到时间）',
                        ),
                    ];
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      leading: Icon(Icons.palette_outlined,
                          size: 20, color: K.accent),
                      title: const Text('界面主题',
                          style: TextStyle(fontSize: 14)),
                      subtitle: Text(line,
                          style: TextStyle(
                              fontSize: 11.5,
                              color: bad ? cs.error : cs.onSurfaceVariant)),
                      trailing: _remoteChecking
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: KLoadingMark(strokeWidth: 2))
                          : IconButton(
                              tooltip: '检查主题更新',
                              visualDensity: VisualDensity.compact,
                              onPressed: _checkRemoteConfig,
                              icon: const Icon(Icons.refresh, size: 18),
                            ),
                    ),
                        Padding(
                          padding: const EdgeInsets.only(left: 2, bottom: 4),
                          child: Wrap(spacing: 8, runSpacing: 6, children: chips),
                        ),
                      ],
                    );
                  },
                ),
              ),
              SwitchListTile(
                secondary: Icon(Icons.ac_unit_rounded, size: 20, color: K.accent),
                title: const Text('飘雪与导航栏冰封', style: TextStyle(fontSize: 14)),
                subtitle: const Text(
                  '细雪飘落并在底部导航栏自然堆积，播放视频与后台时自动暂停省电',
                  style: TextStyle(fontSize: 11.5),
                ),
                value: Store.settings.snowfallEnabled,
                activeThumbColor: K.accent,
                onChanged: Store.settings.setSnowfallEnabled,
              ),
              AnimatedBuilder(
                animation: Account.instance,
                builder: (context, _) {
                  final spec = avatarFrameById(Account.instance.effectiveAvatarFrame);
                  return ListTile(
                    leading: Icon(Icons.filter_tilt_shift_rounded,
                        size: 20, color: K.accent),
                    title: const Text('主页头像框', style: TextStyle(fontSize: 14)),
                    subtitle: Text(
                      '当前：${spec.name} · 适用于「我的」主页与资料页',
                      style: const TextStyle(fontSize: 11.5),
                    ),
                    trailing: Icon(Icons.chevron_right_rounded,
                        color: cs.onSurfaceVariant),
                    onTap: () => showAvatarFramePicker(context),
                  );
                },
              ),
            ],

            if (section == null || section == _SettingsSection.data) ...[
              if (!useMobilePresentation) K.sectionLabel('本地数据', cs.onSurface),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  children: [
                    _dataRow('收藏', '${Store.favorites.map.length} 部'),
                    _dataRow('进度记录', '${Store.progress.map.length} 部'),
                    _dataRow('观看历史', '${Store.history.items.length} 条'),
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: () async {
                          final ok = await showDialog<bool>(
                            context: context,
                            builder: (ctx) => AlertDialog(
                              title: const Text('清除全部本地数据？'),
                              content: const Text('将删除本机的收藏、观看进度、历史记录与观看足迹（不会删除云端已同步数据）。此操作不可撤销。'),
                              actions: [
                                TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
                                FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('确认清除')),
                              ],
                            ),
                          );
                          if (ok == true) {
                            await Store.clearAllUserData();
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已清除本地数据')));
                            }
                          }
                        },
                        icon: const Icon(Icons.delete_outline, size: 17),
                        label: const Text('清除全部本地数据'),
                      ),
                    ),
                  ],
                ),
              ),
            ],

            if (section == null || section == _SettingsSection.network) ...[
              if (!useMobilePresentation) K.sectionLabel('网络自检', cs.onSurface),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '一次测通数据源、封面图、弹幕三条链路，\n'
                            '出问题时先点这里，就能看出是哪一段断了。',
                            style: Theme.of(context)
                                .textTheme
                                .bodySmall
                                ?.copyWith(fontSize: 12, height: 1.5),
                          ),
                        ),
                        const SizedBox(width: 8),
                        TextButton(
                          onPressed: _checking ? null : _runSelfCheck,
                          child: Text(_checking ? '检测中…' : '开始自检'),
                        ),
                      ],
                    ),
                    if (_checks != null) ...[
                      const SizedBox(height: 6),
                      for (final c in _checks!)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 3),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                c.ok ? Icons.check_circle : Icons.cancel,
                                size: 15,
                                color: c.ok ? K.accent : cs.error,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: RichText(
                                  text: TextSpan(
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      height: 1.45,
                                      color: cs.onSurface,
                                    ),
                                    children: [
                                      TextSpan(
                                          text: c.label,
                                          style: const TextStyle(
                                              fontWeight: FontWeight.w600)),
                                      TextSpan(
                                          text: '  ${c.detail}'
                                              '${c.ms > 0 ? " · ${c.ms}ms" : ""}',
                                          style: TextStyle(
                                              color: c.ok
                                                  ? cs.onSurfaceVariant
                                                  : cs.error)),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      const SizedBox(height: 4),
                      if (!useMobilePresentation) Text(
                        '提示：弹幕是**直连** api.dandanplay.net 与 B站 的，'
                        '不走自建反代；如果这里失败而上面都正常，'
                        '说明是手机网络到这两个服务的问题。',
                        style: Theme.of(context)
                            .textTheme
                            .bodySmall
                            ?.copyWith(fontSize: 11, height: 1.5),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 18),
            ],

            if (section == null || section == _SettingsSection.about) ...[
              if (!useMobilePresentation) K.sectionLabel('关于', cs.onSurface),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        // 【项1】应用内 Logo 与桌面图标保持一致（同一张图）
                        // 走 rootBundle + Image.memory，绕开手工资产阶段的 manifest 问题
                        const AppLogo(size: 42),
                        const SizedBox(width: 12),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('K酱', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
                            FutureBuilder<String>(
                              future: _aboutVersion,
                              builder: (context, snapshot) {
                                final version = snapshot.data;
                                return Text(
                                  '${version == null || version.isEmpty ? kAppVersion : 'v$version'} · 追番客户端',
                                  style: Theme.of(context).textTheme.bodySmall?.copyWith(fontSize: 11.5),
                                );
                              },
                            ),
                          ],
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    if (useMobilePresentation || useWindowsPresentation) ...[
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.language_rounded, size: 20),
                        title: const Text('项目主页'),
                        trailing: const Icon(Icons.open_in_new_rounded, size: 16),
                        onTap: () => _openLink('https://kchan.top/'),
                      ),
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.code_rounded, size: 20),
                        title: const Text('源代码'),
                        subtitle: const Text('点个 Star 支持一下吧'),
                        trailing: const Icon(Icons.open_in_new_rounded, size: 16),
                        onTap: () => _openLink('https://github.com/Koyome/kchan'),
                      ),
                    ],
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.description_outlined, size: 20),
                      title: const Text('开源许可'),
                      trailing: const Icon(Icons.chevron_right, size: 18),
                      onTap: () => showLicensePage(
                        context: context,
                        applicationName: 'K酱',
                        applicationVersion: kAppVersion,
                        applicationLegalese: 'Copyright (C) 2026 Koyome · GNU GPL v3.0',
                        useRootNavigator: true,
                      ),
                    ),
                    // 仅提示当前平台的正式版本。
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.campaign_outlined, size: 20),
                      title: const Text('更新公告'),
                      trailing: const Icon(Icons.chevron_right, size: 18),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(builder: (_) => const AnnouncementHistoryPage()),
                      ),
                    ),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      leading: const Icon(Icons.system_update_alt, size: 20),
                      title: const Text('检查更新', style: TextStyle(fontSize: 14)),
                      subtitle: _updateMsg.isEmpty
                          ? Text(
                              Platform.isIOS ? '检查 iOS 和 iPadOS 版本' :
                              Platform.isWindows ? '检查 Windows 发布包' : '下载并安装最新版本',
                              style: const TextStyle(fontSize: 11.5))
                          : Text(_updateMsg,
                              style: TextStyle(
                                  fontSize: 11.5,
                                  color: _updateMsg.startsWith('更新失败')
                                      ? cs.error
                                      : null)),
                      trailing: _updating
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: KLoadingMark(strokeWidth: 2))
                          : const Icon(Icons.chevron_right, size: 18),
                      onTap: _updating ? null : _checkAppUpdate,
                    ),
                    // 【项8】问题反馈 + 联系方式 + 口号
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      leading: const Icon(Icons.mail_outline, size: 20),
                      title: const Text('问题反馈',
                          style: TextStyle(fontSize: 14)),
                      subtitle: const Text('2056415316@qq.com',
                          style: TextStyle(fontSize: 11.5)),
                      trailing: const Icon(Icons.copy_rounded, size: 16),
                      onTap: () async {
                        await Clipboard.setData(
                            const ClipboardData(text: '2056415316@qq.com'));
                        if (!mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text('邮箱已复制：2056415316@qq.com'),
                            duration: Duration(seconds: 2),
                          ),
                        );
                      },
                    ),
                    Padding(
                      padding: const EdgeInsets.only(top: 2, bottom: 4),
                      child: Text(
                        '—— 技术宅拯救世界',
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                              fontSize: 11.5,
                              letterSpacing: .3,
                              color: K.accent.withValues(alpha: .85),
                            ),
                      ),
                    ),
                    const SizedBox(height: 6),
                    // ── 免责声明（简略）──
                    Text('免责声明',
                        style: Theme.of(context).textTheme.labelLarge?.copyWith(
                            fontSize: 13, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 4),
                    Text(
                      '本应用不提供、不存储、不制作任何音视频内容；'
                      '所有播放地址均来自第三方公开页面，版权归原权利人所有。\n'
                      '仅供个人学习交流，请于 24 小时内删除，喜欢请支持正版。\n'
                      '因使用本应用产生的任何后果由使用者自行承担。',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          fontSize: 11.5, height: 1.7,
                          color: cs.onSurfaceVariant),
                    ),
                    const SizedBox(height: 14),
                    // ── 致谢 ──
                    Text('致谢',
                        style: Theme.of(context).textTheme.labelLarge?.copyWith(
                            fontSize: 13, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 4),
                    Text(
                      '· 番组数据：Bangumi 番组计划（bgm.tv）\n'
                      '· 弹幕来源：弹弹play、哔哩哔哩\n'
                      '· 播放内核：libmpv / media_kit、ExoPlayer / fvp\n'
                      '· 线路规则：Kazumi（KazumiRules）\n'
                      '· 站点解析：各第三方动漫站点\n'
                      '· 感谢所有开源作者与无偿维护者',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          fontSize: 11.5, height: 1.75,
                          color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
            ],


          ],
        ),
      ),
    );
  }

  Widget _categoryIndex(ColorScheme cs) => Scaffold(
    appBar: AppBar(title: const Text('设置')),
    body: ListView.separated(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
      itemCount: _SettingsSection.values.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        final section = _SettingsSection.values[index];
        return Material(
          color: cs.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(16),
          clipBehavior: Clip.antiAlias,
          child: ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
            leading: SolarIcon(section.icon, fallback: section.fallback),
            title: Text(section.title, style: const TextStyle(fontWeight: FontWeight.w600)),
            trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
            onTap: () => Navigator.of(context).push<void>(
              MaterialPageRoute(builder: (_) => SettingsPage._category(section)),
            ),
          ),
        );
      },
    ),
  );

  List<Widget> _superResolutionSettings() {
    final settings = Store.settings;
    final mode = SuperResolutionMode.fromStorage(settings.superResolutionMode);
    final hasLightweight = Platform.isWindows || useIosPresentation;
    return [
      ListTile(
        title: const Text('超分辨率', style: TextStyle(fontSize: 14)),
        subtitle: Text('Anime4K · ${mode.desc}'),
        trailing: DropdownButton<SuperResolutionMode>(
          value: mode == SuperResolutionMode.lightweight && !hasLightweight
              ? SuperResolutionMode.off
              : mode,
          items: [
            for (final option in SuperResolutionMode.values)
              if (hasLightweight || option != SuperResolutionMode.lightweight)
                DropdownMenuItem(value: option, child: Text(option.label)),
          ],
          onChanged: (option) {
            if (option != null) {
              settings.setSuperResolutionMode(option.storageValue);
            }
          },
        ),
      ),
      SwitchListTile(
        title: const Text('掉帧时自动降档', style: TextStyle(fontSize: 14)),
        subtitle: Text(useIosPresentation
            ? '持续掉帧时临时减轻超分负载，必要时关闭'
            : '质量档持续掉帧时切到效率档'),
        value: settings.superResolutionAutoDowngrade,
        onChanged: settings.setSuperResolutionAutoDowngrade,
      ),
    ];
  }

  // ═══════════════ 规则库在线更新（v2.1.0）═══════════════
  //
  // 对齐 Kazumi「规则商店 → 检查更新 → 批量更新」的机制：
  //   - 启动时后台自动检查（可在卡片上关掉）；
  //   - 手动「检查并更新」入口，结果就地展示；
  //   - 更新失败不影响任何现有规则（失败只写日志与提示）。

  /// 【手动刷新入口 · 第一段】只拉远程目录并比对版本（1 个请求），
  /// 有可更新项时给一个「全部更新」动作（对齐 Kazumi 的 toast + action）。
  Future<void> _checkRuleUpdate() async {
    if (_ruleUpdating) return;
    setState(() => _ruleUpdating = true);
    final check = await RuleUpdater.instance.checkForUpdates(force: true);
    if (!mounted) return;
    setState(() => _ruleUpdating = false);
    _showRuleSnack(
      check.summary,
      actionLabel: check.hasUpdate ? '全部更新' : null,
      onAction: () => _applyRuleUpdate(check.updatable),
    );
  }

  /// 【手动刷新入口 · 第二段】只下载真正有更新的那几条 → 校验 → 合并 → 落盘
  Future<void> _applyRuleUpdate(List<RuleCatalogItem> items) async {
    if (_ruleUpdating) return;
    setState(() => _ruleUpdating = true);
    final report = await RuleUpdater.instance.applyUpdates(items);
    if (report.hasUpdate) {
      // 规则换新 → 重建源列表；用户开关按名匹配，不受影响
      SourceRegistry.invalidate();
    }
    if (!mounted) return;
    setState(() {
      _ruleUpdating = false;
      _ruleReport = report;
    });
    _showRuleSnack(report.summary);
  }

  /// 【手动检测入口】扫一遍「在看/想看」的番，看有没有出新一集
  Future<void> _scanFollowUpdates() async {
    if (_followScanning) return;
    setState(() => _followScanning = true);
    final report = await FollowUpdateService.instance.scan(force: true);
    if (!mounted) return;
    setState(() => _followScanning = false);
    final msg = report.updated > 0
        ? '${report.updated} 部番剧有新一集'
        : (report.failed > 0
            ? '暂未检测到更新（${report.failed} 部没扫到）'
            : '暂未检测到更新');
    _showRuleSnack(msg);
  }

  void _showRuleSnack(String msg,
      {String? actionLabel, VoidCallback? onAction}) {
    final snack = SnackBar(
      content: Text(msg),
      behavior: SnackBarBehavior.floating,
      duration: const Duration(seconds: 4),
      action: actionLabel == null || onAction == null
          ? null
          : SnackBarAction(label: actionLabel, onPressed: onAction),
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(snack);
  }

  Widget _ruleUpdateCard(ColorScheme cs) {
    final last = RuleUpdater.instance.lastCheck;
    final installed = BuiltinRules.externalRules.length;
    final r = _ruleReport;
    final String status;
    if (r != null) {
      status = r.summary;
    } else if (last == null) {
      status = '尚未检查（启动时会自动检查一次）';
    } else {
      status = '上次检查：${_agoText(last)}';
    }
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        border: Border.all(color: cs.outlineVariant, width: .9),
        borderRadius: BorderRadius.circular(K.radiusSm),
      ),
      child: Column(
        children: [
          Row(
            children: [
              Icon(Icons.sync_rounded, size: 16, color: cs.onSurfaceVariant),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('规则库在线更新',
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 2),
                    Text(
                      '内置 ${BuiltinRules.assetRules.length} 条'
                      '${installed > 0 ? " · 在线更新 $installed 条" : ""}'
                      '\n$status',
                      style: Theme.of(context)
                          .textTheme
                          .bodySmall
                          ?.copyWith(fontSize: 11, height: 1.5),
                    ),
                  ],
                ),
              ),
              if (_ruleUpdating)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 12),
                  child: SizedBox(
                      width: 16, height: 16,
                      child: KLoadingMark(strokeWidth: 1.8)),
                )
              else
                TextButton(
                  onPressed: _checkRuleUpdate,
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                  child: const Text('检查更新', style: TextStyle(fontSize: 12.5)),
                ),
            ],
          ),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: const Text('启动时自动检查', style: TextStyle(fontSize: 12.5)),
            subtitle: const Text('后台拉取 KazumiRules 官方规则，失败不影响现有线路',
                style: TextStyle(fontSize: 10.5)),
            value: Store.settings.rulesAutoUpdate,
            activeThumbColor: K.accent,
            onChanged: (v) => Store.settings.setRulesAutoUpdate(v),
          ),
        ],
      ),
    );
  }

  /// 【v2.1.0】追番更新检测：动漫更新后自动识别出新一集
  Widget _followUpdateCard(ColorScheme cs) {
    final svc = FollowUpdateService.instance;
    final pending = svc.pendingCount;
    final last = svc.lastScanAt;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        border: Border.all(color: cs.outlineVariant, width: .9),
        borderRadius: BorderRadius.circular(K.radiusSm),
      ),
      child: Column(
        children: [
          Row(
            children: [
              Icon(Icons.notifications_active_outlined, size: 16, color: cs.onSurfaceVariant),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('追番更新检测',
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 2),
                    Text(
                      pending > 0
                          ? '$pending 部番剧有新一集'
                              '${last == null ? '' : ' · 上次检查 ${_agoText(last)}'}'
                          : (last == null ? '尚未检测（启动时会自动检测一次）' : '上次检查：${_agoText(last)}'),
                      style: Theme.of(context)
                          .textTheme
                          .bodySmall
                          ?.copyWith(fontSize: 11, height: 1.5),
                    ),
                  ],
                ),
              ),
              if (_followScanning)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 12),
                  child: SizedBox(
                      width: 16, height: 16,
                      child: KLoadingMark(strokeWidth: 1.8)),
                )
              else
                TextButton(
                  onPressed: _scanFollowUpdates,
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                  child: const Text('立即检测', style: TextStyle(fontSize: 12.5)),
                ),
            ],
          ),
          SwitchListTile.adaptive(
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: const Text('启动时自动检测', style: TextStyle(fontSize: 12.5)),
            subtitle: const Text('扫描「在看/想看」的番，比对最新集数，失败不影响现有功能',
                style: TextStyle(fontSize: 10.5)),
            value: Store.settings.followAutoScan,
            activeThumbColor: K.accent,
            onChanged: (v) {
              Store.settings.setFollowAutoScan(v);
              // 周期扫描跟着开关走（v2.1.1：常开场景每 30 分钟兜底扫一轮）
              if (v) {
                FollowUpdateService.instance.startAutoScan();
              } else {
                FollowUpdateService.instance.stopAutoScan();
              }
            },
          ),
        ],
      ),
    );
  }

  /// 「x 分钟前 / x 小时前 / x 天前」
  static String _agoText(DateTime t) {
    final d = DateTime.now().difference(t);
    if (d.inMinutes < 1) return '刚刚';
    if (d.inMinutes < 60) return '${d.inMinutes} 分钟前';
    if (d.inHours < 24) return '${d.inHours} 小时前';
    return '${d.inDays} 天前';
  }

  // ═══════════════ 播放源（线路）分组管理 ═══════════════
  //
  // 【v1.9.3 完全重做】
  // 旧版把 86 条规则平铺成一个长列表，用户没法用；而且默认只开 2 条
  // （AGE + DM84），其中 AGE 实测是死的 → 实际只剩 1 条线路。
  //
  // 现在按「用起来是什么体验」分 4 个大类（直链/云播/接口/人机验证）
  // + 2 个地区类（国内/海外），每个类可一键开关；
  // 单条源仍可单独控制，并且**标出实测可用性与耗时**，
  // 让用户知道「哪些真的能播、哪条最快」。

  Widget _sourceGroupSection(ColorScheme cs) {
    final all = SourceRegistry.sources;
    final activeNames = SourceRegistry.active.map((s) => s.name).toSet();
    // 按大类分组
    final byKind = <SourceKind, List<VideoSource>>{};
    for (final s in all) {
      final c = SourceClassifier.classify(s.rule);
      byKind.putIfAbsent(c.kind, () => []).add(s);
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 【v2.1.12】说明与规则库计数文案已按要求移除，只留功能卡片
          // ── 规则库在线更新（v2.1.0）──
          _ruleUpdateCard(cs),
          const SizedBox(height: 10),
          Text('已启用 ${activeNames.length} 条 · 已加载 ${all.length} 条',
              style: Theme.of(context).textTheme.labelMedium),
          const SizedBox(height: 10),
          // ── 追番更新检测（v2.1.0）──
          _followUpdateCard(cs),
          const SizedBox(height: 10),
          // 快速操作
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              ActionChip(
                avatar: const Icon(Icons.bolt, size: 15),
                label: const Text('仅启用内置实测', style: TextStyle(fontSize: 11.5)),
                onPressed: () {
                  setState(() {
                    final verified =
                        SourceClassifier.verifiedStats.keys.toSet();
                    SourceRegistry.setManyEnabled(all.map((s) => s.name), false);
                    SourceRegistry.setManyEnabled(verified, true);
                    // 大类全部放开，否则刚开的又被过滤掉
                    for (final k in SourceKind.values) {
                      SourceRegistry.setKindEnabled(k, true);
                    }
                    for (final r in SourceRegion.values) {
                      SourceRegistry.setRegionEnabled(r, true);
                    }
                  });
                  _persistSourcePrefs();
                },
              ),
              ActionChip(
                avatar: const Icon(Icons.restart_alt, size: 15),
                label: const Text('恢复默认', style: TextStyle(fontSize: 11.5)),
                onPressed: () {
                  setState(() {
                    for (final s in all) {
                      SourceRegistry.setEnabled(s.name,
                          RuleRegistry.defaultEnabledNames.contains(s.name));
                    }
                    for (final k in SourceKind.values) {
                      SourceRegistry.setKindEnabled(k, true);
                    }
                    for (final r in SourceRegion.values) {
                      SourceRegistry.setRegionEnabled(r, true);
                    }
                  });
                  _persistSourcePrefs();
                },
              ),
              ActionChip(
                avatar: const Icon(Icons.check_box, size: 15),
                label: const Text('全开', style: TextStyle(fontSize: 11.5)),
                onPressed: () {
                  setState(() =>
                      SourceRegistry.setManyEnabled(all.map((s) => s.name), true));
                  _persistSourcePrefs();
                },
              ),
              ActionChip(
                avatar: const Icon(Icons.check_box_outline_blank, size: 15),
                label: const Text('全关', style: TextStyle(fontSize: 11.5)),
                onPressed: () {
                  setState(() =>
                      SourceRegistry.setManyEnabled(all.map((s) => s.name), false));
                  _persistSourcePrefs();
                },
              ),
            ],
          ),
          const SizedBox(height: 12),
          // ── 线路大类（每个类一个开关 + 可展开看详情）──
          Text('线路大类（按解析方式）',
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  fontSize: 11, letterSpacing: .8, color: cs.onSurfaceVariant)),
          const SizedBox(height: 6),
          for (final kind in SourceKind.values)
            _kindGroupTile(kind, byKind[kind] ?? const [], cs, activeNames),
          const SizedBox(height: 10),
          Text('地区（按网络可达性）',
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  fontSize: 11, letterSpacing: .8, color: cs.onSurfaceVariant)),
          const SizedBox(height: 6),
          for (final region in SourceRegion.values)
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              dense: true,
              title: Text(region.label, style: const TextStyle(fontSize: 13.5)),
              subtitle: Text(
                '${all.where((s) => SourceClassifier.classify(s.rule).region == region).length} 条 · ${region.desc}',
                style: const TextStyle(fontSize: 11),
              ),
              value: SourceRegistry.groupPrefs.allowsRegion(region),
              activeThumbColor: K.accent,
              onChanged: (v) => setState(() =>
                  SourceRegistry.setRegionEnabled(region, v)),
            ),
        ],
      ),
    );
  }

  /// 一个大类的折叠卡片：开关 + 该类的实测可用数 + 展开看单条源
  Widget _kindGroupTile(
      SourceKind kind, List<VideoSource> list, ColorScheme cs, Set<String> activeNames) {
    final on = SourceRegistry.groupPrefs.allows(kind);
    final active = list.where((s) => activeNames.contains(s.name)).length;
    final expanded = _expandedKinds.contains(kind);
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        border: Border.all(
            color: on ? K.accent.withValues(alpha: .35) : cs.outlineVariant,
            width: .8),
        borderRadius: BorderRadius.circular(K.radiusSm),
        color: on ? K.accent.withValues(alpha: .03) : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(K.radiusSm),
            onTap: () => setState(() {
              if (expanded) {
                _expandedKinds.remove(kind);
              } else {
                _expandedKinds.add(kind);
              }
            }),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
              child: Row(
                children: [
                  Icon(
                    expanded
                        ? Icons.keyboard_arrow_down_rounded
                        : Icons.keyboard_arrow_right_rounded,
                    size: 18,
                    color: cs.onSurfaceVariant,
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(kind.label,
                            style: const TextStyle(
                                fontSize: 13.5, fontWeight: FontWeight.w600)),
                        Text(
                          '${list.length} 条 · 已启用 $active 条',
                          style: TextStyle(
                              fontSize: 10.5, color: cs.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    value: on,
                    activeThumbColor: K.accent,
                    onChanged: (v) {
                      setState(() => SourceRegistry.setKindEnabled(kind, v));
                      _persistSourcePrefs();
                    },
                  ),
                ],
              ),
            ),
          ),
          if (expanded)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text(kind.desc,
                        style: TextStyle(
                            fontSize: 11, color: cs.onSurfaceVariant, height: 1.5)),
                  ),
                  if (list.isEmpty)
                    Text('（该大类暂无规则）',
                        style: TextStyle(fontSize: 11.5, color: cs.outline))
                  else
                    for (final s in list)
                      _sourceTile(s, cs, active: activeNames.contains(s.name)),
                ],
              ),
            ),
        ],
      ),
    );
  }

  List<Widget> _latencyBadge(String base) {
    final r = _probeResult?.firstWhere(
      (e) => e.base == base,
      orElse: () => (base: base, latencyMs: -2),
    );
    final ms = r?.latencyMs ?? -2;
    final ok = ms >= 0;
    return [
      Text(ok ? '$ms ms' : '不可达',
          style: TextStyle(fontFamily: K.monoFamily, fontFamilyFallback: K.monoFallback, fontSize: 11, color: ok ? K.accent : Colors.grey)),
    ];
  }

  /// 主题选择 chip：选中态高亮，点击立即切换并持久化
  Widget _themeChip(String id, String label) {
    final cs = Theme.of(context).colorScheme;
    final selected = Store.settings.themeChoice == id;
    return ChoiceChip(
      label: Text(label, style: const TextStyle(fontSize: 12)),
      selected: selected,
      visualDensity: VisualDensity.compact,
      showCheckmark: false,
      selectedColor: K.accent.withValues(alpha: .22),
      side: BorderSide(
        color: selected ? K.accent : cs.outlineVariant,
        width: selected ? 1.2 : .6,
      ),
      labelStyle: TextStyle(
        color: selected ? K.accent : cs.onSurfaceVariant,
        fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
      ),
      onSelected: (_) async {
        await RemoteConfig.instance.selectTheme(id);
        if (mounted) setState(() {});
      },
    );
  }

  Widget _dataRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Text(label, style: const TextStyle(fontSize: 13.5)),
          const Spacer(),
          Text(value, style: Theme.of(context).textTheme.bodySmall?.copyWith(fontSize: 12.5)),
        ],
      ),
    );
  }

  Widget _sourceTile(VideoSource s, ColorScheme cs, {required bool active}) {
    final access = useMobilePresentation ? sourceAccessLabel(s.name) : null;
    final latency = SourceHealth.latencyOf(s.name);
    final (status, statusColor) = switch ((s.supported, s.enabled, active)) {
      (false, _, _) => ('当前版本不支持', cs.onSurfaceVariant),
      (true, false, _) => ('已关闭', cs.onSurfaceVariant),
      (true, true, false) => ('被分组过滤', cs.onSurfaceVariant),
      _ when SourceHealth.isDegraded(s.name) => ('近期搜索失败', cs.error),
      _ when latency != null => ('近期搜索 $latency ms', cs.primary),
      _ => ('已启用', cs.primary),
    };

    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
      decoration: BoxDecoration(
        border: Border.all(
            color: active ? cs.primary.withValues(alpha: .35) : cs.outlineVariant,
            width: .8),
        borderRadius: BorderRadius.circular(K.radiusSm),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        s.name,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                          color: active ? null : cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    _miniBadge(status, statusColor),
                  ],
                ),
                const SizedBox(height: 1),
                InkWell(
                  onTap: access == null ? null : () => openSourceAccess(context, s.name, s.homepage),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 5),
                    child: Text(
                      s.homepage,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontFamily: K.monoFamily,
                          fontFamilyFallback: K.monoFallback,
                          fontSize: access == null ? 9.5 : 11,
                          decoration: access == null ? null : TextDecoration.underline,
                          color: access == null ? cs.onSurfaceVariant : cs.primary),
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (access != null)
            IconButton(
              tooltip: access,
              onPressed: () => openSourceAccess(context, s.name, s.homepage),
              icon: const Icon(Icons.language, size: 18),
            ),
          Switch(
            value: s.enabled && s.supported,
            activeThumbColor: K.accent,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            onChanged: !s.supported ? null : (v) {
              setState(() => SourceRegistry.setEnabled(s.name, v));
              _persistSourcePrefs();
            },
          ),
        ],
      ),
    );
  }

  Widget _miniBadge(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        border: Border.all(color: color.withValues(alpha: .5), width: .7),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(text, style: TextStyle(fontSize: 9, color: color, height: 1.3)),
    );
  }
}
