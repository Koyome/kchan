library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../api/account/account_service.dart';
import '../widgets/account_level.dart';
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

/// The account panel is a route so it covers the entire shell, including
/// native iOS tabs. Child pages pop back into the same scroll position.
class MyAccountButton extends StatelessWidget {
  const MyAccountButton({super.key});

  static Future<void> open(BuildContext context) {
    FocusManager.instance.primaryFocus?.unfocus();
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    return showGeneralDialog<void>(
      context: context,
      barrierDismissible: true,
      barrierLabel: '关闭我的',
      barrierColor: Colors.black.withValues(alpha: .28),
      transitionDuration: Duration(milliseconds: reduceMotion ? 0 : 260),
      pageBuilder: (context, _, _) {
        final screen = MediaQuery.sizeOf(context);
        final width = (screen.width * .76)
            .clamp(292.0, 376.0)
            .clamp(0.0, (screen.width - 28).clamp(0.0, double.infinity));
        return Align(
          alignment: Alignment.centerLeft,
          child: GestureDetector(
            onHorizontalDragEnd: (details) {
              if ((details.primaryVelocity ?? 0) < -180 &&
                  ModalRoute.isCurrentOf(context) == true) {
                Navigator.of(context).pop();
              }
            },
            child: Drawer(
              width: width,
              semanticLabel: '我的',
              backgroundColor: Theme.of(context).colorScheme.surface,
              surfaceTintColor: Colors.transparent,
              shape: const RoundedRectangleBorder(
                borderRadius: BorderRadius.horizontal(
                  right: Radius.circular(26),
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: const MePage(inDrawer: true),
            ),
          ),
        );
      },
      transitionBuilder: (_, animation, _, child) => SlideTransition(
        position: Tween(
          begin: const Offset(-1, 0),
          end: Offset.zero,
        ).chain(CurveTween(curve: Curves.easeOutCubic)).animate(animation),
        child: child,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => IconButton(
    key: const ValueKey('home-account'),
    tooltip: '我的',
    padding: const EdgeInsets.all(5),
    onPressed: () => open(context),
    icon: const AccountAvatar(size: 38, nameFallback: 'K'),
  );
}

class MePage extends StatefulWidget {
  const MePage({super.key, this.inDrawer = false});
  final bool inDrawer;

  @override
  State<MePage> createState() => _MePageState();
}

class _MePageState extends State<MePage> {
  @override
  void initState() {
    super.initState();
    if (Account.instance.loggedIn) {
      // Fetch the level and any history earned on another device.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !Account.instance.loggedIn) return;
        final engine = SyncEngine.instance;
        if (engine.ready) {
          unawaited(engine.syncNow());
        } else {
          unawaited(engine.attach());
        }
      });
    }
  }

  Future<void> _openLogin({bool register = false}) async {
    final ok = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        allowSnapshotting: false,
        builder: (_) => LoginPage(startWithRegister: register),
      ),
    );
    if (ok != true || !mounted) return;
    await SyncEngine.instance.attach(waitForSync: true);
    final pulled = SyncEngine.instance.lastPulled;
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          pulled > 0 ? '已登录 · 从云端合并了 $pulled 条记录' : '已登录 · 本机数据会同步到云端',
        ),
      ),
    );
  }

  Future<void> _openProfile() async {
    await Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const AccountProfilePage()));
    if (!mounted) return;
    if (!Account.instance.loggedIn) {
      SyncEngine.instance.resetSession();
    }
  }

  void _openModule(Widget page) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final content = Scrollbar(
      child: ListView(
        primary: true,
        padding: const EdgeInsets.only(top: 12, bottom: 24),
        children: [
          _header(),
          _syncRow(),
          const Divider(indent: 22, endIndent: 22, height: 24),
          AnimatedBuilder(
            animation: Listenable.merge([Store.favorites, Store.history]),
            builder: (_, _) => Column(
              children: [
                _item(
                  '追番',
                  Icons.bookmark_border_rounded,
                  const LibraryPage(),
                  count: '${Store.favorites.map.length} 部',
                ),
                _item(
                  '历史记录',
                  Icons.history_rounded,
                  const HistoryPage(),
                  count:
                      '${{for (final entry in Store.history.items) entry.subject.id}.length} 部',
                ),
              ],
            ),
          ),
          _item(
            '离线下载',
            Icons.file_download_outlined,
            const OfflineDownloadPage(),
          ),
          AnimatedBuilder(
            animation: Store.watchFootprint,
            builder: (_, _) => _item(
              '观看足迹',
              Icons.insights_rounded,
              const WatchFootprintPage(),
              subtitle:
                  '${Store.watchFootprint.titleCount} 部番剧 · ${Store.watchFootprint.episodeCount} 集',
            ),
          ),
          const Divider(indent: 22, endIndent: 22, height: 24),
          _item('设置', Icons.settings_outlined, const SettingsPage()),
        ],
      ),
    );
    final body = SafeArea(child: content);
    return Scaffold(
      resizeToAvoidBottomInset: false,
      body: body,
      backgroundColor: colors.surface,
    );
  }

  Widget _item(
    String title,
    IconData icon,
    Widget page, {
    String? count,
    String? subtitle,
  }) {
    final theme = Theme.of(context);
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 23),
      horizontalTitleGap: 15,
      minLeadingWidth: 25,
      minTileHeight: 55,
      leading: Icon(icon, color: theme.colorScheme.onSurface, size: 25),
      title: Text(
        title,
        style: theme.textTheme.titleMedium?.copyWith(
          fontWeight: FontWeight.w600,
        ),
      ),
      subtitle: subtitle == null
          ? null
          : Text(subtitle, style: theme.textTheme.bodySmall),
      trailing: count == null
          ? null
          : Text(count, style: theme.textTheme.bodySmall),
      onTap: () => _openModule(page),
    );
  }

  Widget _header() => ListenableBuilder(
    listenable: Account.instance,
    builder: (context, _) {
      final acc = Account.instance;
      final user = acc.user;
      final logged = acc.loggedIn && user != null;
      final theme = Theme.of(context);
      void enter() => logged ? _openProfile() : _openLogin();
      return Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 14, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                InkResponse(
                  onTap: enter,
                  child: const AccountAvatar(size: 58, nameFallback: 'K'),
                ),
                const Spacer(),
                if (logged)
                  IconButton(
                    tooltip: '账号设置',
                    onPressed: _openProfile,
                    icon: const Icon(Icons.manage_accounts_outlined),
                  )
                else
                  FilledButton(
                    onPressed: () => _openLogin(),
                    child: const Text('登录'),
                  ),
                if (widget.inDrawer)
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close_rounded, size: 21),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            InkWell(
              onTap: enter,
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      logged ? user.name : '未登录',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (logged && user.hasBadge) ...[
                    const SizedBox(width: 7),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 88),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: UserBadge(
                          badge: user.badge,
                          label: user.effectiveBadgeLabel,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 3),
            Text(
              logged ? user.email : '登录同步追番与历史',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            if (logged) ...[
              const SizedBox(height: 14),
              AccountLevel(user: user),
            ],
          ],
        ),
      );
    },
  );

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
                Icon(
                  Icons.cloud_off_outlined,
                  size: 14,
                  color: cs.onSurfaceVariant,
                ),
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
                  child: Text(
                    '注册',
                    style: TextStyle(fontSize: 11.5, color: K.accent),
                  ),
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
                    : const SolarIcon(
                        'refresh',
                        fallback: Icons.sync,
                        size: 17,
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}
