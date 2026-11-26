import 'package:flutter/material.dart';

import 'danmaku_layer.dart';

class DanmakuControls extends StatefulWidget {
  const DanmakuControls({
    super.key,
    required this.initialStyle,
    required this.onChanged,
  });

  final DanmakuStyle initialStyle;
  final ValueChanged<DanmakuStyle> onChanged;

  @override
  State<DanmakuControls> createState() => _DanmakuControlsState();
}

class _DanmakuControlsState extends State<DanmakuControls> {
  late DanmakuStyle _style = widget.initialStyle;
  late final _keywords = TextEditingController(
    text: _style.blockedWords.join('\n'),
  );

  @override
  void dispose() {
    _keywords.dispose();
    super.dispose();
  }

  void _update(DanmakuStyle style) {
    setState(() => _style = style);
    widget.onChanged(style);
  }

  void _applyKeywords() {
    final seen = <String>{};
    final words = _keywords.text
        .split(RegExp(r'[,，;；\r\n]+'))
        .map((part) => part.trim())
        .where((word) => word.isNotEmpty && seen.add(word.toLowerCase()))
        .toList(growable: false);
    _update(_style.copyWith(blockedWords: words));
    FocusScope.of(context).unfocus();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('弹幕设置', style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  FilterChip(
                    label: const Text('跟随视频倍速'),
                    selected: _style.followVideoSpeed,
                    onSelected: (value) =>
                        _update(_style.copyWith(followVideoSpeed: value)),
                  ),
                  FilterChip(
                    label: const Text('顶部弹幕'),
                    selected: _style.showTop,
                    onSelected: (value) =>
                        _update(_style.copyWith(showTop: value)),
                  ),
                  FilterChip(
                    label: const Text('底部弹幕'),
                    selected: _style.showBottom,
                    onSelected: (value) =>
                        _update(_style.copyWith(showBottom: value)),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _keywords,
                minLines: 2,
                maxLines: 4,
                decoration: const InputDecoration(
                  labelText: '关键词屏蔽',
                  hintText: '输入关键词',
                  helperText: '用逗号或换行分隔',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton(
                  onPressed: _applyKeywords,
                  child: const Text('应用关键词'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
