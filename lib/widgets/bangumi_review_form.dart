import 'dart:async';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../api/account/bangumi_sync.dart';
import '../api/bangumi_collection.dart';
import '../store/local_store.dart';

String reviewFailure(Object error) => switch (error) {
  BangumiFailure() => error.message,
  FormatException() || TypeError() => 'Bangumi 返回的收藏数据不完整，请稍后重试。',
  TimeoutException() => '读取 Bangumi 收藏超时，请稍后重试。',
  IOException() || http.ClientException() => '无法读取 Bangumi 收藏，请检查网络和中转设置。',
  _ => '处理 Bangumi 吐槽时出错，请稍后重试。',
};

class BangumiReviewForm extends StatefulWidget {
  const BangumiReviewForm({
    super.key,
    required this.sync,
    required this.original,
    required this.hotTags,
  });
  final BangumiSync sync;
  final BangumiReview original;
  final List<String> hotTags;

  @override
  State<BangumiReviewForm> createState() => _BangumiReviewFormState();
}

class _BangumiReviewFormState extends State<BangumiReviewForm> {
  late final _text = TextEditingController(text: widget.original.text);
  late int _score = widget.original.rate;
  late final _selected = widget.original.tags.toSet();
  late final _options = <String>{
    ...widget.original.tags,
    ...widget.hotTags.where(BangumiReview.validTag).take(30),
  };
  bool _saving = false;
  String? _error;
  bool get _editing => widget.original.text.isNotEmpty;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final saved = await widget.sync.saveReview(
        widget.original,
        _text.text,
        _score,
        _selected.toList(),
      );
      if (mounted && ModalRoute.isCurrentOf(context) == true) {
        Navigator.of(context).pop(saved);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = reviewFailure(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final original = widget.original;
    return AnimatedBuilder(
      animation: Listenable.merge([widget.sync, widget.sync.favorites]),
      builder: (context, _) {
        final status = widget.sync.favorites.statusOf(original.subjectId);
        final valid = status != FavStatus.none;
        if (widget.sync.session != original.session ||
            widget.sync.profile == null) {
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text('Bangumi 账号已变更，请重新打开吐槽。'),
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('关闭'),
                  ),
                ],
              ),
            ),
          );
        }
        return PopScope(
          canPop: !_saving,
          child: SafeArea(
            top: false,
            child: Padding(
              padding: EdgeInsets.only(
                bottom: MediaQuery.viewInsetsOf(context).bottom,
              ),
              // In landscape the IME can leave less space than the title,
              // validation message and send button combined.
              child: LayoutBuilder(
                builder: (context, bounds) => SingleChildScrollView(
                  primary: false,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: bounds.maxHeight < 260
                          ? 260
                          : bounds.maxHeight,
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(20, 8, 8, 0),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  _editing ? '修改我的吐槽' : '发表吐槽',
                                  style: theme.textTheme.titleMedium?.copyWith(
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                              IconButton(
                                onPressed: _saving
                                    ? null
                                    : () => Navigator.pop(context),
                                tooltip: '关闭',
                                icon: const Icon(Icons.close_rounded),
                              ),
                            ],
                          ),
                        ),
                        Flexible(
                          child: SingleChildScrollView(
                            padding: const EdgeInsets.fromLTRB(20, 4, 20, 14),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Text(
                                  original.isPrivate
                                      ? '当前为私密收藏，修改后仍仅自己可见。'
                                      : original.collected
                                      ? '发布到 Bangumi，保留当前收藏状态。'
                                      : '发布时会同时在 Bangumi 公开收藏为「${status.label}」。',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                                const SizedBox(height: 14),
                                TextField(
                                  key: const ValueKey('review-text'),
                                  controller: _text,
                                  enabled: valid && !_saving,
                                  minLines: 3,
                                  maxLines: 6,
                                  keyboardType: TextInputType.multiline,
                                  inputFormatters: [
                                    TextInputFormatter.withFunction((
                                      old,
                                      value,
                                    ) {
                                      if (!value.composing.isCollapsed ||
                                          value.text.runes.length <=
                                              BangumiReview.maxLength) {
                                        return value;
                                      }
                                      final limited = String.fromCharCodes(
                                        value.text.runes.take(
                                          BangumiReview.maxLength,
                                        ),
                                      );
                                      return TextEditingValue(
                                        text: limited,
                                        selection: TextSelection.collapsed(
                                          offset: limited.length,
                                        ),
                                      );
                                    }),
                                  ],
                                  onChanged: (_) => setState(() {
                                    _error = null;
                                  }),
                                  decoration: InputDecoration(
                                    hintText: '下面我简单喵两句',
                                    border: const OutlineInputBorder(),
                                    counterText:
                                        '${_text.text.runes.length} / 380',
                                  ),
                                ),
                                const SizedBox(height: 10),
                                Text(
                                  _score == 0 ? '评分 · 可选' : '评分 · $_score 分',
                                  style: theme.textTheme.titleSmall,
                                ),
                                const SizedBox(height: 5),
                                Wrap(
                                  spacing: 5,
                                  runSpacing: 4,
                                  children: [
                                    for (int n = 1; n <= 10; n++)
                                      ChoiceChip(
                                        key: ValueKey('review-score-$n'),
                                        label: Text('$n'),
                                        showCheckmark: false,
                                        visualDensity: VisualDensity.compact,
                                        selected: n == _score,
                                        onSelected: !valid || _saving
                                            ? null
                                            : (selected) => setState(
                                                () => _score = selected ? n : 0,
                                              ),
                                      ),
                                  ],
                                ),
                                if (_options.isNotEmpty) ...[
                                  const SizedBox(height: 12),
                                  Text(
                                    '热门标签 · ${_selected.length} / 10',
                                    style: theme.textTheme.titleSmall,
                                  ),
                                  const SizedBox(height: 5),
                                  Wrap(
                                    spacing: 7,
                                    runSpacing: 4,
                                    children: [
                                      for (final tag in _options)
                                        FilterChip(
                                          label: Text(
                                            tag,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                          selected: _selected.contains(tag),
                                          visualDensity: VisualDensity.compact,
                                          onSelected:
                                              !valid ||
                                                  _saving ||
                                                  (!_selected.contains(tag) &&
                                                      _selected.length >=
                                                          BangumiReview.maxTags)
                                              ? null
                                              : (selected) => setState(() {
                                                  if (selected) {
                                                    _selected.add(tag);
                                                  } else {
                                                    _selected.remove(tag);
                                                  }
                                                }),
                                        ),
                                    ],
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                        if (_error != null || !valid)
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 20,
                              vertical: 4,
                            ),
                            child: Text(
                              valid ? _error! : '账号或追番状态已改变，请关闭后重新打开。',
                              style: TextStyle(color: cs.error),
                            ),
                          ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
                          child: SizedBox(
                            width: double.infinity,
                            child: FilledButton(
                              onPressed:
                                  valid &&
                                      !_saving &&
                                      _text.text.trim().isNotEmpty &&
                                      _text.text.runes.length <= 380 &&
                                      _selected.length <= 10
                                  ? _save
                                  : null,
                              child: Text(
                                _saving
                                    ? '提交中…'
                                    : _editing
                                    ? '保存修改'
                                    : '发布到 Bangumi',
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
