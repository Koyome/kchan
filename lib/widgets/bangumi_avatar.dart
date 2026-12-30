import 'package:flutter/material.dart';
import '../api/bangumi_api.dart' show ImageProxy;

/// 头像：多候选地址依次尝试，全失败就显示首字圆形占位
class BangumiAvatar extends StatefulWidget {
  const BangumiAvatar({super.key, required this.url, required this.name});
  final String url;
  final String name;

  @override
  State<BangumiAvatar> createState() => _BangumiAvatarState();
}

class _BangumiAvatarState extends State<BangumiAvatar> {
  late List<String> _cands;
  int _idx = 0;

  @override
  void initState() {
    super.initState();
    _cands = widget.url.isEmpty ? [] : ImageProxy.candidates(widget.url);
  }

  @override
  void didUpdateWidget(covariant BangumiAvatar old) {
    super.didUpdateWidget(old);
    if (old.url != widget.url) {
      _cands = widget.url.isEmpty ? [] : ImageProxy.candidates(widget.url);
      _idx = 0;
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final fallback = CircleAvatar(
      radius: 14,
      backgroundColor: cs.surfaceContainerHighest,
      child: Text(
        widget.name.isEmpty
            ? '?'
            : String.fromCharCode(widget.name.runes.first),
        style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
      ),
    );
    if (_cands.isEmpty) return fallback;
    final url = _cands[_idx.clamp(0, _cands.length - 1)];
    return ClipOval(
      child: Image.network(
        url,
        width: 28,
        height: 28,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) {
          if (_idx + 1 < _cands.length) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) setState(() => _idx++);
            });
            return fallback;
          }
          return fallback;
        },
      ),
    );
  }
}
