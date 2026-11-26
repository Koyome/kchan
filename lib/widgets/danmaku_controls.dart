import 'package:flutter/material.dart';

import '../store/local_store.dart';

class DanmakuControls extends StatefulWidget {
  const DanmakuControls({super.key, required this.settings});

  final SettingsStore settings;

  @override
  State<DanmakuControls> createState() => _DanmakuControlsState();
}

class _DanmakuControlsState extends State<DanmakuControls> {
  final _input = TextEditingController();
  bool _saving = false;
  String? _feedback;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _addWords() async {
    if (_saving) return;
    final requested = _input.text
        .split(RegExp(r'[,，;；\r\n]+'))
        .map((word) => word.trim())
        .where((word) => word.isNotEmpty);
    if (requested.isEmpty) {
      setState(() => _feedback = '请输入要屏蔽的关键词');
      return;
    }
    final current = widget.settings.danmakuBlockedWords;
    final seen = current.map((word) => word.toLowerCase()).toSet();
    final additions = requested
        .where((word) => seen.add(word.toLowerCase()))
        .toList();
    if (additions.isEmpty) {
      _input.clear();
      setState(() => _feedback = '这些关键词已在屏蔽列表中');
      return;
    }
    await _saveWords(
      [...current, ...additions],
      success: '已添加并屏蔽 ${additions.length} 个关键词',
      clearInput: true,
    );
  }

  Future<void> _saveWords(
    List<String> words, {
    required String success,
    bool clearInput = false,
  }) async {
    if (_saving) return;
    setState(() => _saving = true);
    final saved = await widget.settings.setDanmakuBlockedWords(words);
    if (!mounted) return;
    if (saved && clearInput) _input.clear();
    setState(() {
      _saving = false;
      _feedback = saved ? success : '保存失败，请重试';
    });
  }

  @override
  Widget build(BuildContext context) {
    final settings = widget.settings;
    final theme = Theme.of(context);
    return ListenableBuilder(
      listenable: settings,
      builder: (context, _) {
        final current = settings.danmakuBlockedWords;
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  FilterChip(
                    label: const Text('跟随视频倍速'),
                    selected: settings.danmakuFollowSpeed,
                    onSelected: (value) => settings.setDanmakuPlaybackOptions(
                      followSpeed: value,
                      showTop: settings.danmakuShowTop,
                      showBottom: settings.danmakuShowBottom,
                    ),
                  ),
                  FilterChip(
                    label: const Text('顶部弹幕'),
                    selected: settings.danmakuShowTop,
                    onSelected: (value) => settings.setDanmakuPlaybackOptions(
                      followSpeed: settings.danmakuFollowSpeed,
                      showTop: value,
                      showBottom: settings.danmakuShowBottom,
                    ),
                  ),
                  FilterChip(
                    label: const Text('底部弹幕'),
                    selected: settings.danmakuShowBottom,
                    onSelected: (value) => settings.setDanmakuPlaybackOptions(
                      followSpeed: settings.danmakuFollowSpeed,
                      showTop: settings.danmakuShowTop,
                      showBottom: value,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _input,
                      minLines: 1,
                      maxLines: 3,
                      readOnly: _saving,
                      keyboardType: TextInputType.text,
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => _addWords(),
                      decoration: const InputDecoration(
                        labelText: '关键词屏蔽',
                        hintText: '用逗号或换行分隔',
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _saving ? null : _addWords,
                    child: const Text('添加'),
                  ),
                ],
              ),
              if (_feedback case final message?)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(message, style: theme.textTheme.bodySmall),
                  ),
                ),
              if (current.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text('已屏蔽关键词', style: theme.textTheme.titleSmall),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    for (final word in current)
                      InputChip(
                        label: Text(
                          word,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        deleteButtonTooltipMessage: '移除 $word',
                        onDeleted: _saving
                            ? null
                            : () => _saveWords(
                                current.where((item) => item != word).toList(),
                                success: '已移除 1 个关键词',
                              ),
                      ),
                  ],
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}
