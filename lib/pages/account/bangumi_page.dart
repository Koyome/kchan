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
  static const _url = 'https://next.bgm.tv/demo/access-token';

  @override
  void dispose() {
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
                return ListView(
                  padding: const EdgeInsets.all(22),
                  children: [
                    if (me != null) ...[
                      Text(me.name, style: theme.textTheme.titleLarge),
                      Text('@${me.username} · 已同步 ${_sync.count} 部'),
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
                    const Text(
                      '在 Bangumi 生成有收藏读写权限的令牌，粘贴到下方。令牌仅保存在本机，直接用于访问 Bangumi。',
                    ),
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
                                _text.clear();
                                FocusScope.of(context).unfocus();
                                await _sync.connect(draft);
                              },
                        child: Text(me == null ? '连接并同步' : '验证并更换'),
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
                      '连接后，追番页会合并显示 Bangumi 的想看、在看、看过、搁置和抛弃。同一部番以 Bangumi 为准。'
                      '\n\n在 K酱 手动选择这五种状态会写回 Bangumi，原有追番不会批量上传。取消追番仅在 K酱 生效。',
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
