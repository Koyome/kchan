import 'package:flutter/material.dart';

import '../api/account/account_api.dart';
import '../api/danmaku_source.dart';
import '../store/local_store.dart';
import 'danmaku_controls.dart';

const danmakuHint = '发个友善弹幕见证当下';

/// An input affordance that does not take keyboard focus from the player
/// until the composer has its own route.
class DanmakuPrompt extends StatelessWidget {
  const DanmakuPrompt({super.key, required this.onTap});
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    textField: true,
    enabled: onTap != null,
    label: '发弹幕',
    child: Material(
      color: const Color(0x55222222),
      shape: const StadiumBorder(side: BorderSide(color: Colors.white38)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: const SizedBox(
          height: 36,
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: 10),
            child: Align(
              alignment: Alignment.centerLeft,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  danmakuHint,
                  maxLines: 1,
                  style: TextStyle(fontSize: 13, color: Colors.white),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

enum DanmakuPanelTab { settings, sources, send }

/// The video keeps playing behind the panel. No player or URL is passed to it.
class DanmakuPanel extends StatefulWidget {
  const DanmakuPanel({
    super.key,
    required this.initialTab,
    required this.title,
    required this.episode,
    required this.settings,
    required this.catalogs,
    required this.currentSource,
    required this.onSource,
    required this.onSend,
    required this.isCurrent,
    required this.canSend,
  });

  final DanmakuPanelTab initialTab;
  final String title;
  final String episode;
  final SettingsStore settings;
  final Map<String, DanmakuSearch> catalogs;
  final String? currentSource;
  final void Function(String? label, List<DanmakuItem> entries) onSource;
  final Future<void> Function(String text) onSend;
  final bool Function() isCurrent;
  final bool canSend;

  @override
  State<DanmakuPanel> createState() => _DanmakuPanelState();
}

class _DanmakuPanelState extends State<DanmakuPanel> {
  late var _tab = widget.initialTab;
  late final _query = TextEditingController(text: widget.title);
  final _comment = TextEditingController();
  late String _provider = widget.catalogs.keys.first;
  List<DanmakuSeries> _shows = const [];
  DanmakuSeries? _show;
  List<DanmakuEpisode> _episodes = const [];
  bool _busy = false;
  String? _message;
  int _revision = 0;
  bool _imeVisible = false;
  bool _closing = false;

  void _dismiss() {
    if (!mounted || _closing || ModalRoute.of(context)?.isCurrent != true)
      return;
    _closing = true;
    _revision++;
    FocusScope.of(context).unfocus();
    Navigator.of(context).pop();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = MediaQuery.viewInsetsOf(context).bottom > 0;
    // On Android, back is consumed by the IME. Do not leave a focused
    // editor sitting over the video when that back press hides the keyboard.
    if (_imeVisible &&
        !visible &&
        _tab == DanmakuPanelTab.send &&
        Theme.of(context).platform == TargetPlatform.android &&
        !_busy &&
        !_closing) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_imeVisible && !_busy) _dismiss();
      });
    }
    _imeVisible = visible;
  }

  @override
  void dispose() {
    _query.dispose();
    _comment.dispose();
    super.dispose();
  }

  void _resetSearch() {
    _revision++;
    _busy = false;
    _message = null;
    _shows = const [];
    _show = null;
    _episodes = const [];
  }

  bool _current(int revision) {
    if (!mounted ||
        revision != _revision ||
        ModalRoute.of(context)?.isCurrent == false) {
      return false;
    }
    if (widget.isCurrent()) return true;
    setState(() => _message = '已切换剧集，请关闭后重新打开');
    return false;
  }

  Future<void> _run<T>(
    Future<T> Function() request,
    void Function(T) commit,
  ) async {
    if (_busy) return;
    final revision = ++_revision;
    if (!_current(revision)) return;
    if (_tab != DanmakuPanelTab.send) FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final result = await request();
      if (_current(revision)) commit(result);
    } on AccountException catch (e) {
      if (_current(revision)) setState(() => _message = e.message);
    } catch (_) {
      if (_current(revision)) {
        setState(
          () => _message = _tab == DanmakuPanelTab.send
              ? '发送失败，请稍后再试'
              : '弹幕源暂时无法访问，请重试或换个来源',
        );
      }
    } finally {
      if (mounted && revision == _revision) setState(() => _busy = false);
    }
  }

  void _search() {
    final title = _query.text.trim();
    if (title.isEmpty || _busy) return;
    setState(_resetSearch);
    _run(() => widget.catalogs[_provider]!(title), (results) {
      setState(() {
        _shows = results;
        if (results.isEmpty) _message = '没有匹配的番剧，试试其他名称或来源';
      });
    });
  }

  void _send() {
    final text = _comment.text.trim();
    if (text.isEmpty || text.runes.length > 50) {
      setState(() => _message = '请输入 1 至 50 字');
      return;
    }
    _run<void>(() => widget.onSend(text), (_) => _dismiss());
  }

  void _choose(String? label, List<DanmakuItem> items) {
    if (!_current(_revision)) return;
    if (label != null && items.isEmpty) {
      setState(() => _message = '这集暂无弹幕，已保留原来源');
      return;
    }
    widget.onSource(label, items);
    _dismiss();
  }

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final send = _tab == DanmakuPanelTab.send;
    final side = !send && screen.width > screen.height && screen.width >= 580;
    final theme = Theme.of(context);
    final keyboardSpace =
        (screen.height - keyboard - MediaQuery.paddingOf(context).vertical)
            .clamp(0.0, screen.height);
    final height = side || keyboard > 0 ? keyboardSpace : screen.height * .68;
    final source = _tab == DanmakuPanelTab.sources;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: keyboard),
        child: Align(
          alignment: side ? Alignment.centerRight : Alignment.bottomCenter,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: side ? (screen.width * .54).clamp(328, 412) : 540,
              maxHeight: height,
            ),
            child: Material(
              color: theme.colorScheme.surface,
              borderRadius: side
                  ? const BorderRadius.horizontal(left: Radius.circular(20))
                  : const BorderRadius.vertical(top: Radius.circular(20)),
              clipBehavior: Clip.antiAlias,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!send && height >= 130) ...[
                    Padding(
                      padding: const EdgeInsets.fromLTRB(14, 4, 6, 4),
                      child: Row(
                        children: [
                          if (source &&
                              widget.initialTab == DanmakuPanelTab.settings)
                            IconButton(
                              tooltip: '返回弹幕设置',
                              onPressed: () => setState(() {
                                _resetSearch();
                                _tab = DanmakuPanelTab.settings;
                              }),
                              icon: const Icon(Icons.arrow_back_rounded),
                            ),
                          Expanded(
                            child: Text(
                              source ? '切换弹幕源' : '弹幕设置',
                              style: theme.textTheme.titleMedium,
                            ),
                          ),
                          IconButton(
                            tooltip: '关闭',
                            onPressed: _dismiss,
                            icon: const Icon(Icons.close_rounded),
                          ),
                        ],
                      ),
                    ),
                    const Divider(height: 1),
                  ],
                  Flexible(
                    child: SingleChildScrollView(
                      key: ValueKey(_tab),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (_tab == DanmakuPanelTab.settings)
                            ..._settings()
                          else
                            Padding(
                              padding: EdgeInsets.fromLTRB(
                                16,
                                send ? 4 : 10,
                                16,
                                12,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: send ? _compose() : _sources(),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _adjustment(
    String label,
    String valueText,
    double value,
    double min,
    double max,
    int divisions,
    ValueChanged<double> onChange,
  ) {
    final step = (max - min) / divisions;
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 2),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Row(
              children: [
                Expanded(child: Text(label, style: theme.textTheme.bodyMedium)),
                Text(
                  valueText,
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: theme.colorScheme.primary,
                  ),
                ),
              ],
            ),
          ),
          Row(
            children: [
              IconButton(
                tooltip: '减小$label',
                onPressed: value <= min
                    ? null
                    : () => onChange((value - step).clamp(min, max)),
                icon: const Icon(Icons.remove_rounded, size: 19),
              ),
              Expanded(
                child: Slider(
                  key: ValueKey(label),
                  allowedInteraction: SliderInteraction.slideOnly,
                  min: min,
                  max: max,
                  divisions: divisions,
                  value: value,
                  onChanged: onChange,
                  label: valueText,
                ),
              ),
              IconButton(
                tooltip: '增大$label',
                onPressed: value >= max
                    ? null
                    : () => onChange((value + step).clamp(min, max)),
                icon: const Icon(Icons.add_rounded, size: 19),
              ),
            ],
          ),
        ],
      ),
    );
  }

  List<Widget> _settings() {
    final settings = widget.settings;
    return [
      if (widget.catalogs.isNotEmpty)
        ListTile(
          leading: const Icon(Icons.swap_horiz_rounded),
          title: const Text('切换弹幕源'),
          subtitle: Text(
            widget.currentSource ??
                '自动匹配 · ${widget.title} · ${widget.episode}',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => setState(() => _tab = DanmakuPanelTab.sources),
        ),
      ListenableBuilder(
        listenable: settings,
        builder: (_, __) => Column(
          children: [
            _adjustment(
              '不透明度',
              '${(settings.danmakuOpacity * 100).round()}%',
              settings.danmakuOpacity,
              .1,
              1,
              18,
              settings.setDanmakuOpacity,
            ),
            _adjustment(
              '弹幕字号',
              '${settings.danmakuFontSize.round()}',
              settings.danmakuFontSize,
              10,
              40,
              30,
              settings.setDanmakuFontSize,
            ),
          ],
        ),
      ),
      const Divider(height: 20, indent: 16, endIndent: 16),
      DanmakuControls(settings: settings),
    ];
  }

  List<Widget> _feedback() => [
    if (_busy) const LinearProgressIndicator(),
    if (_message != null)
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text(
          _message!,
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
      ),
  ];

  List<Widget> _compose() => [
    Row(
      children: [
        Expanded(
          child: Text(
            '发到 K酱 · ${widget.title} · ${widget.episode}',
            style: Theme.of(context).textTheme.bodySmall,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        TextButton(
          key: const ValueKey('danmaku-cancel'),
          onPressed: _dismiss,
          child: Text(_busy ? '关闭' : '取消'),
        ),
      ],
    ),
    if (!widget.canSend)
      const Text('请先在「我的」登录 K酱账号，再发送弹幕。')
    else ...[
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: TextField(
              autofocus: true,
              controller: _comment,
              readOnly: _busy,
              maxLength: 50,
              textInputAction: TextInputAction.send,
              onEditingComplete: () {},
              onSubmitted: (_) => _send(),
              onTapOutside: (_) {},
              decoration: const InputDecoration(
                hintText: danmakuHint,
                hintStyle: TextStyle(fontSize: 13),
                isDense: true,
                border: OutlineInputBorder(),
              ),
            ),
          ),
          const SizedBox(width: 10),
          FilledButton(
            onPressed: _busy ? null : _send,
            child: Text(_busy ? '发送中' : '发送'),
          ),
        ],
      ),
      ..._feedback(),
      Text(
        '公开发送，请勿发布辱骂、血腥、政治、色情或广告内容。',
        style: Theme.of(context).textTheme.bodySmall,
      ),
    ],
  ];

  List<Widget> _sources() => [
    Text(
      '正在使用 · ${widget.currentSource ?? "自动匹配"}',
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    ),
    Row(
      children: [
        Expanded(
          child: Text(
            '当前视频 · ${widget.episode}',
            style: Theme.of(context).textTheme.bodySmall,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        TextButton(
          onPressed: _busy ? null : () => _choose(null, const []),
          child: const Text('恢复自动匹配'),
        ),
      ],
    ),
    Wrap(
      spacing: 8,
      children: [
        for (final name in widget.catalogs.keys)
          ChoiceChip(
            label: Text(name),
            selected: name == _provider,
            onSelected: (_) {
              if (_provider != name)
                setState(() {
                  _provider = name;
                  _resetSearch();
                });
            },
          ),
      ],
    ),
    const SizedBox(height: 8),
    TextField(
      controller: _query,
      textInputAction: TextInputAction.search,
      onSubmitted: (_) => _search(),
      onChanged: (_) => setState(_resetSearch),
      decoration: InputDecoration(
        hintText: '搜索番剧名称',
        isDense: true,
        border: const OutlineInputBorder(),
        suffixIcon: IconButton(
          tooltip: '搜索',
          icon: const Icon(Icons.search),
          onPressed: _search,
        ),
      ),
    ),
    ..._feedback(),
    if (_show == null)
      for (final series in _shows)
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(series.title),
          trailing: const Icon(Icons.chevron_right),
          onTap: _busy
              ? null
              : () => _run(series.episodes, (results) {
                  setState(() {
                    if (results.isEmpty) {
                      _message = '暂时没有可选集数';
                    } else {
                      _show = series;
                      _episodes = results;
                    }
                  });
                }),
        )
    else ...[
      ListTile(
        contentPadding: EdgeInsets.zero,
        leading: const Icon(Icons.arrow_back),
        title: Text(_show!.title),
        subtitle: const Text('选择对应集数，只切换弹幕'),
        onTap: _busy
            ? null
            : () => setState(() {
                _show = null;
                _message = null;
              }),
      ),
      SizedBox(
        height: 210,
        child: ListView.builder(
          primary: false,
          itemCount: _episodes.length,
          itemBuilder: (_, index) {
            final episode = _episodes[index];
            return ListTile(
              title: Text(episode.title),
              onTap: _busy
                  ? null
                  : () => _run(
                      episode.load,
                      (items) => _choose(
                        '$_provider · ${_show!.title} · ${episode.title}',
                        items,
                      ),
                    ),
            );
          },
        ),
      ),
    ],
  ];
}
