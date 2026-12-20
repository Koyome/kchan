/// 「我的」：账号头部 + 追番 / 历史（原来两个独立页签并入这里）
///
/// 未登录时数据落在本机，功能不受限；登录后自动同步（见 SyncEngine）。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../api/account/account_service.dart';
import '../api/account/sync_engine.dart';
import '../store/local_store.dart';
import '../theme.dart';
import '../widgets/account_avatar.dart';
import '../widgets/loading.dart';
import '../widgets/owner_badge.dart';
import '../widgets/solar_icon.dart';
import 'account/login_page.dart';
import 'account/profile_page.dart';
import 'history_page.dart';
import 'library_page.dart';
import 'offline_download_page.dart';
import 'settings_page.dart';
import 'watch_footprint_page.dart';

class MePage extends StatefulWidget {
  const MePage({super.key});

  @override
  State<MePage> createState() => _MePageState();
}

class _MePageState extends State<MePage> with WidgetsBindingObserver {
  int _tab = 0;
  DateTime _lastResumeSync = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    Account.instance.addListener(_onAccountChanged);
    // 冷启动已登录：直接挂同步（内部会做静默续期 + 全量拉取）
    if (Account.instance.loggedIn) {
      SyncEngine.instance.attach();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    Account.instance.removeListener(_onAccountChanged);
    super.dispose();
  }

  /// 从后台回到前台时拉一次：另一台设备刚改的东西能马上看到。
  /// 20 秒内不重复（来回切应用不应反复打接口）。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    if (!Account.instance.loggedIn) return;
    final now = DateTime.now();
    if (now.difference(_lastResumeSync).inSeconds < 20) return;
    _lastResumeSync = now;
    // `/me` 静默刷新已由 RootShell 统一触发，这里仅触发跨端数据同步避免双发请求
    SyncEngine.instance.syncNow();
  }

  void _onAccountChanged() {
    if (!mounted) return;
    if (Account.instance.loggedIn) {
      // 冷启动时 Account.init() 是异步的，MePage 首帧可能还读不到 token；
      // 这里等它加载完（会 notify）再把同步挂上。
      if (!SyncEngine.instance.ready) SyncEngine.instance.attach();
    } else {
      SyncEngine.instance.resetSession();
    }
    setState(() {});
  }

  Future<void> _openLogin({bool register = false}) async {
    final ok = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => LoginPage(startWithRegister: register)),
    );
    if (ok != true || !mounted) return;
    await SyncEngine.instance.attach(waitForSync: true);
    final pulled = SyncEngine.instance.lastPulled;
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(pulled > 0
          ? '已登录 · 从云端合并了 $pulled 条记录'
          : '已登录 · 本机数据会同步到云端'),
    ));
  }

  Future<void> _openProfile() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const AccountProfilePage()),
    );
    if (!mounted) return;
    if (!Account.instance.loggedIn) {
      SyncEngine.instance.resetSession();
      setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    if (useMobilePresentation || useWindowsPresentation) return _modulePage();
    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            _header(),
            const Divider(height: 1),
            _syncRow(),
            _segments(),
            Expanded(
              child: IndexedStack(
                index: _tab,
                children: const [
                  LibraryPage(embedded: true),
                  HistoryPage(embedded: true),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _modulePage() {
    final colors = Theme.of(context).colorScheme;
    final modules = ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          Card(
            child: Column(
              children: [
                _header(),
                const Divider(indent: 16, endIndent: 16),
                _syncRow(),
              ],
            ),
          ),
          const SizedBox(height: 14),
          AnimatedBuilder(
            animation: Listenable.merge([Store.favorites, Store.history]),
            builder: (context, _) => Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: _module(
                    '追番',
                    Icons.bookmark_border_rounded,
                    '${Store.favorites.map.length} 部',
                    const LibraryPage(),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _module(
                    '历史记录',
                    Icons.history_rounded,
                    '${{for (final entry in Store.history.items) entry.subject.id}.length} 部',
                    const HistoryPage(),
                  ),
                ),
              ],
            ),
          ),
          if (useMobilePresentation) ...[
            const SizedBox(height: 14),
            Card(
              clipBehavior: Clip.antiAlias,
              child: ListTile(
                leading: const SolarIcon('download-minimalistic', fallback: Icons.download_outlined),
                title: const Text('离线下载'),
                trailing: Icon(Icons.chevron_right_rounded, color: colors.onSurfaceVariant),
                onTap: () => _openModule(const OfflineDownloadPage()),
              ),
            ),
            const SizedBox(height: 8),
            AnimatedBuilder(
              animation: Store.watchFootprint,
              builder: (_, __) => Card(
                clipBehavior: Clip.antiAlias,
                child: ListTile(
                  leading: const Icon(Icons.insights_rounded),
                  title: const Text('观看足迹'),
                  subtitle: Text(
                    '${Store.watchFootprint.titleCount} 部番剧 · '
                    '${Store.watchFootprint.episodeCount} 集',
                  ),
                  trailing: Icon(Icons.chevron_right_rounded, color: colors.onSurfaceVariant),
                  onTap: () => _openModule(const WatchFootprintPage()),
                ),
              ),
            ),
          ],
          const SizedBox(height: 14),
          Card(
            clipBehavior: Clip.antiAlias,
            child: ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
              leading: const SolarIcon('settings', fallback: Icons.settings_outlined),
              title: const Text('设置'),
              trailing: Icon(Icons.chevron_right_rounded, color: colors.onSurfaceVariant),
              onTap: () => _openModule(const SettingsPage()),
            ),
          ),
        ],
    );
    return Scaffold(
      appBar: AppBar(title: const Text('我的'), titleSpacing: 18),
      body: useWindowsPresentation
          ? Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 900),
                child: modules,
              ),
            )
          : modules,
    );
  }

  void _openModule(Widget page) => Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => page),
      );

  Widget _module(String title, IconData icon, String count, Widget page) {
    final theme = Theme.of(context);
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => _openModule(page),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(icon, size: 22, color: theme.colorScheme.onSurface),
                  const Spacer(),
                  Icon(Icons.chevron_right_rounded, size: 18, color: theme.colorScheme.onSurfaceVariant),
                ],
              ),
              const SizedBox(height: 10),
              Text(title, style: theme.textTheme.titleSmall),
              const SizedBox(height: 2),
              Text(count, style: theme.textTheme.bodySmall),
            ],
          ),
        ),
      ),
    );
  }

  /* ───────── 头部 ───────── */

  Widget _header() {
    final cs = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: Account.instance,
      builder: (context, _) {
        final acc = Account.instance;
        final logged = acc.loggedIn;
        return Padding(
          padding: const EdgeInsets.fromLTRB(18, 14, 12, 14),
          child: Row(
            children: [
              GestureDetector(
                onTap: logged ? _openProfile : () => _openLogin(),
                child: AccountAvatar(size: 54, nameFallback: 'K'),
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
                            logged ? (acc.user?.name ?? '已登录') : '未登录',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.titleLarge?.copyWith(
                                  fontSize: 19,
                                  fontWeight: FontWeight.w700,
                                ),
                          ),
                        ),
                        if (logged && (acc.user?.hasBadge ?? false)) ...[
                          const SizedBox(width: 7),
                          UserBadge(
                            badge: acc.user!.badge,
                            label: acc.user!.effectiveBadgeLabel,
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      logged
                          ? (acc.user?.email ?? '')
                          : useMobilePresentation ? '登录同步追番与历史' : '登录后追番与历史自动同步到其它设备',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              if (logged)
                IconButton(
                  tooltip: '账号设置',
                  onPressed: _openProfile,
                  icon: const SolarIcon('settings', fallback: Icons.settings_outlined, size: 20),
                )
              else
                FilledButton(
                  onPressed: () => _openLogin(),
                  style: FilledButton.styleFrom(
                    backgroundColor: K.accent,
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(K.radiusSm),
                    ),
                  ),
                  child: const Text('登录', style: TextStyle(fontSize: 13)),
                ),
            ],
          ),
        );
      },
    );
  }

  /* ───────── 同步状态行 ───────── */

  Widget _syncRow() {
    final cs = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: Listenable.merge([Account.instance, SyncEngine.instance]),
      builder: (context, _) {
        final engine = SyncEngine.instance;
        final acc = Account.instance;
        if (!acc.loggedIn) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(18, 8, 12, 8),
            child: Row(
              children: [
                Icon(Icons.cloud_off_outlined, size: 14, color: cs.onSurfaceVariant),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    useMobilePresentation ? '数据保存在本机' : '数据只在本机 · 换设备不会自动同步',
                    style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                  ),
                ),
                TextButton(
                  onPressed: () => _openLogin(register: true),
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 30),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                  ),
                  child: Text('注册', style: TextStyle(fontSize: 11.5, color: K.accent)),
                ),
              ],
            ),
          );
        }
        return Padding(
          padding: const EdgeInsets.fromLTRB(18, 6, 10, 6),
          child: Row(
            children: [
              Icon(
                engine.lastError != null && engine.lastError!.isNotEmpty
                    ? Icons.cloud_off_outlined
                    : Icons.cloud_done_outlined,
                size: 14,
                color: engine.lastError != null && engine.lastError!.isNotEmpty
                    ? K.accent
                    : cs.onSurfaceVariant,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  engine.statusText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
                ),
              ),
              IconButton(
                tooltip: '立即同步',
                onPressed: engine.busy ? null : () => engine.syncNow(),
                visualDensity: VisualDensity.compact,
                icon: engine.busy
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: KLoadingMark(strokeWidth: 1.8, label: '正在同步'),
                      )
                    : const SolarIcon('refresh', fallback: Icons.sync, size: 17),
              ),
            ],
          ),
        );
      },
    );
  }

  /* ───────── 追番 / 历史 分段 ───────── */

  Widget _segments() {
    return AnimatedBuilder(
      animation: Listenable.merge([Store.favorites, Store.history]),
      builder: (context, _) {
        final favCount = Store.favorites.map.length;
        final hisCount = Store.history.groups(limit: 9999).length;
        return Container(
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                  color: Theme.of(context).colorScheme.outlineVariant, width: .8),
            ),
          ),
          child: Row(
            children: [
              _seg('追番', favCount, 0),
              _seg('历史', hisCount, 1),
            ],
          ),
        );
      },
    );
  }

  Widget _seg(String label, int count, int index) {
    final active = _tab == index;
    final cs = Theme.of(context).colorScheme;
    return Expanded(
      child: InkWell(
        onTap: () => setState(() => _tab = index),
        child: Container(
          height: 42,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: active ? K.accent : Colors.transparent,
                width: 2,
              ),
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                  color: active ? cs.onSurface : cs.onSurfaceVariant,
                ),
              ),
              if (count > 0) ...[
                const SizedBox(width: 5),
                Text(
                  '$count',
                  style: TextStyle(
                    fontFamily: K.monoFamily,
                    fontFamilyFallback: K.monoFallback,
                    fontSize: 10.5,
                    color: active ? K.accent : cs.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
