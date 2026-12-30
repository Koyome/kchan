import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../api/account/bangumi_sync.dart';

class BangumiPage extends StatefulWidget {
  const BangumiPage({super.key});
  @override
  State<BangumiPage> createState() => _BangumiPageState();
}

class _BangumiPageState extends State<BangumiPage> {
  final _text = TextEditingController();
  final _sync = BangumiSync.instance;
  bool _newRelay = false;
  late int _session;
  @override
  void initState() {
    super.initState();
    _session = _sync.session;
    _sync.addListener(_onSession);
  }

  void _onSession() {
    if (_session == _sync.session) return;
    _session = _sync.session;
    _newRelay = false;
    _text.clear();
  }

  static const _url = 'https://next.bgm.tv/demo/access-token';

  @override
  void dispose() {
    _sync.removeListener(_onSession);
    _text.dispose();
    super.dispose();
  }

  Future<void> _open() async {
    try {
      if (Platform.isWindows) {
        await Process.start('rundll32', ['url.dll,FileProtocolHandler', _url]);
      } else if (Platform.isIOS) {
        const channel = MethodChannel('me.koyome.kchan/ios_playback');
        if (await channel.invokeMethod<bool>('openWebPage', _url) != true) {
          throw StateError('browser');
        }
      } else {
        await const MethodChannel(
          'me.koyome.kchan/links',
        ).invokeMethod<void>('open', _url);
      }
    } catch (_) {
      if (!mounted) return;
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('请在浏览器中打开'),
          content: const SelectableText(_url),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
    }
  }

  Future<void> _disconnect() async {
    final current = _sync.profile;
    final pending = _sync.pending;
    final warning = pending == 0 ? '' : '还有 $pending 条修改没有传到 Bangumi。';
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('断开 Bangumi 连接？'),
        content: Text('将移除本机令牌和同步缓存，保留 K酱 原有追番。$warning'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('断开连接'),
          ),
        ],
      ),
    );
    if (yes == true && mounted && current == _sync.profile) {
      _text.clear();
      await _sync.disconnect();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Bangumi 账号')),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: ListenableBuilder(
              listenable: _sync,
              builder: (context, _) {
                final me = _sync.profile;
                final relay = me == null ? _newRelay : _sync.useRelay;
                return ListView(
                  padding: const EdgeInsets.all(22),
                  children: [
                    if (me != null) ...[
                      Text(me.name, style: theme.textTheme.titleLarge),
                      Text(
                        _sync.lastSync == null
                            ? '@${me.username} · 已连接'
                            : '@${me.username} · 已同步 ${_sync.count} 部',
                      ),
                    ],
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('使用 K酱中转'),
                      subtitle: const Text(
                        '大陆网络直连困难时可开启。开启即同意由 K酱服务器转发令牌和收藏请求至 Bangumi 官方，中转不记录令牌或缓存账号数据。',
                      ),
                      value: relay,
                      onChanged: _sync.busy
                          ? null
                          : (enabled) {
                              if (me == null) {
                                setState(() => _newRelay = enabled);
                              } else {
                                _sync.setUseRelay(enabled);
                              }
                            },
                    ),
                    SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('自动同步追番'),
                      subtitle: Text(
                        me == null
                            ? '连接 Bangumi 账号后可开启。'
                            : _sync.autoSync
                            ? '自动拉取收藏，并同步你在 K酱 修改的追番状态。'
                            : '仅在点击「立即同步」时同步追番。',
                      ),
                      value: _sync.autoSync,
                      onChanged: me == null || _sync.busy
                          ? null
                          : _sync.setAutoSync,
                    ),
                    if (me != null) ...[
                      if (_sync.pending > 0) Text('${_sync.pending} 条修改待同步'),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 12,
                        children: [
                          FilledButton.tonal(
                            onPressed: _sync.busy
                                ? null
                                : () => _sync.refresh(force: true),
                            child: const Text('立即同步'),
                          ),
                          TextButton(
                            onPressed: _sync.busy ? null : _disconnect,
                            child: const Text('断开连接'),
                          ),
                        ],
                      ),
                      const Divider(height: 40),
                    ],
                    Text(
                      me == null ? '连接 Bangumi' : '更换 Access Token',
                      style: theme.textTheme.titleMedium,
                    ),
                    const SizedBox(height: 10),
                    const Text('请在 Bangumi 官方页面生成有收藏读写权限的令牌，粘贴到下方。令牌仅保存在本机。'),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        onPressed: _open,
                        icon: const Icon(Icons.open_in_new, size: 18),
                        label: const Text('获取 Access Token'),
                      ),
                    ),
                    const SizedBox(height: 6),
                    TextField(
                      controller: _text,
                      obscureText: true,
                      autocorrect: false,
                      enableSuggestions: false,
                      enabled: !_sync.busy,
                      decoration: const InputDecoration(
                        labelText: 'Access Token',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 14),
                    ValueListenableBuilder(
                      valueListenable: _text,
                      builder: (_, value, child) => FilledButton(
                        onPressed: value.text.trim().isEmpty || _sync.busy
                            ? null
                            : () async {
                                final draft = _text.text;
                                FocusScope.of(context).unfocus();
                                await _sync.connect(draft, useRelay: relay);
                              },
                        child: Text(me == null ? '连接账号' : '验证并更换'),
                      ),
                    ),
                    if (_sync.busy)
                      const Padding(
                        padding: EdgeInsets.only(top: 14),
                        child: LinearProgressIndicator(),
                      ),
                    if (_sync.error != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: Text(
                          _sync.error!,
                          style: TextStyle(color: theme.colorScheme.error),
                        ),
                      ),
                    const SizedBox(height: 20),
                    Text(
                      '自动同步追番默认关闭。手动同步或开启自动同步时，会拉取五种收藏状态，并上传连接后在 K酱 修改的追番状态。'
                      '\n\n原有追番不会批量上传，取消追番仅在 K酱 生效。主动发表吐槽时会单独提交该番剧。',
                      style: theme.textTheme.bodyMedium?.copyWith(height: 1.55),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
