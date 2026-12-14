import 'package:flutter/material.dart';

import '../theme.dart';

class PlayerTimeline extends StatelessWidget {
  const PlayerTimeline({
    super.key,
    required this.position,
    required this.duration,
    this.ranges = const [],
    this.onSeek,
    this.onDragStart,
    this.onDragEnd,
  });

  final Duration position;
  final Duration duration;
  final List<({int startMs, int endMs})> ranges;
  final ValueChanged<Duration>? onSeek;
  final VoidCallback? onDragStart;
  final VoidCallback? onDragEnd;

  @override
  Widget build(BuildContext context) {
    final hasDuration = duration > Duration.zero;
    final seek = hasDuration ? onSeek : null;
    final elapsed = _format(position);
    final total = hasDuration ? _format(duration) : '–:––';
    const timeStyle = TextStyle(
      color: Colors.white70,
      fontSize: 11,
      fontFamily: K.monoFamily,
      fontFamilyFallback: K.monoFallback,
    );
    Duration offsetBy(int seconds) => Duration(
      milliseconds: (position.inMilliseconds + seconds * 1000).clamp(
        0,
        hasDuration ? duration.inMilliseconds : 0,
      ),
    );
    final forward = offsetBy(10);
    final backward = offsetBy(-10);

    return Semantics(
      label: '播放进度',
      value: '$elapsed / $total',
      slider: true,
      increasedValue: seek == null ? null : '${_format(forward)} / $total',
      decreasedValue: seek == null ? null : '${_format(backward)} / $total',
      onIncrease: seek == null ? null : () => seek(forward),
      onDecrease: seek == null ? null : () => seek(backward),
      child: Row(
        children: [
          Text(elapsed, style: timeStyle),
          const SizedBox(width: 8),
          Expanded(
            child: _CachedProgressBar(
              position: hasDuration ? position : Duration.zero,
              duration: duration,
              ranges: hasDuration ? ranges : const [],
              accent: K.accent,
              onSeek: seek,
              onDragStart: onDragStart,
              onDragEnd: onDragEnd,
            ),
          ),
          const SizedBox(width: 8),
          Text(total, style: timeStyle),
        ],
      ),
    );
  }

  static String _format(Duration duration) {
    final hours = duration.inHours;
    final minutes = duration.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = duration.inSeconds.remainder(60).toString().padLeft(2, '0');
    return hours > 0 ? '$hours:$minutes:$seconds' : '$minutes:$seconds';
  }
}

class _CachedProgressBar extends StatefulWidget {
  const _CachedProgressBar({
    required this.position,
    required this.duration,
    required this.ranges,
    required this.accent,
    required this.onSeek,
    this.onDragStart,
    this.onDragEnd,
  });

  final Duration position;
  final Duration duration;
  final List<({int startMs, int endMs})> ranges;
  final Color accent;
  final ValueChanged<Duration>? onSeek;
  final VoidCallback? onDragStart;
  final VoidCallback? onDragEnd;

  @override
  State<_CachedProgressBar> createState() => _CachedProgressBarState();
}

class _CachedProgressBarState extends State<_CachedProgressBar> {
  /// 拖动中的预览位置（毫秒）；null = 没有在拖
  double? _dragMs;
  bool _dragging = false;
  bool _dragMoved = false;

  /// 松手/点按后的目标位置锁定：在播放器完成网络 seek 前避免滑块闪回旧位置。
  double? _pendingSeekMs;
  DateTime? _pendingSeekUntil;

  double get _durMs =>
      widget.duration.inMilliseconds.toDouble().clamp(1.0, double.infinity);

  double get _posMs {
    final active = _dragMs ?? _activePendingMs();
    return (active ?? widget.position.inMilliseconds.toDouble()).clamp(0.0, _durMs);
  }

  double? _activePendingMs() {
    final target = _pendingSeekMs;
    final until = _pendingSeekUntil;
    if (target == null || until == null) return null;
    if (DateTime.now().isAfter(until) || widget.duration <= Duration.zero) {
      return null;
    }
    return target;
  }

  @override
  void didUpdateWidget(covariant _CachedProgressBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final target = _pendingSeekMs;
    final until = _pendingSeekUntil;
    if (target != null && until != null) {
      final posMs = widget.position.inMilliseconds.toDouble();
      if ((posMs - target).abs() <= 3500 ||
          DateTime.now().isAfter(until) ||
          widget.duration <= Duration.zero) {
        _pendingSeekMs = null;
        _pendingSeekUntil = null;
      }
    }
  }

  double _positionAt(double x, double width) =>
      (x / width).clamp(0.0, 1.0) * _durMs;

  void _commitTarget(double positionMs) {
    setState(() {
      _pendingSeekMs = positionMs;
      _pendingSeekUntil = DateTime.now().add(const Duration(milliseconds: 2800));
    });
    widget.onSeek?.call(Duration(milliseconds: positionMs.round()));
  }

  void _finishDrag({required bool commit}) {
    final position = _dragMs;
    final wasDragging = _dragging;
    setState(() {
      _dragMs = null;
      _dragging = false;
      _dragMoved = false;
      if (commit && position != null) {
        _pendingSeekMs = position;
        _pendingSeekUntil = DateTime.now().add(const Duration(milliseconds: 2800));
      }
    });
    if (commit && position != null) {
      widget.onSeek?.call(Duration(milliseconds: position.round()));
    }
    if (wasDragging) {
      widget.onDragEnd?.call();
    }
  }

  @override
  void dispose() {
    if (_dragging) {
      _dragging = false;
      widget.onDragEnd?.call();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final seek = widget.onSeek;
        final interactive = seek != null && width > 0;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: interactive
              ? (details) {
                  final target = _positionAt(details.localPosition.dx, width);
                  _commitTarget(target);
                }
              : null,
          onHorizontalDragStart: interactive
              ? (details) {
                  widget.onDragStart?.call();
                  setState(() {
                    _dragging = true;
                    _dragMoved = false;
                    _pendingSeekMs = null;
                    _pendingSeekUntil = null;
                    _dragMs = _positionAt(details.localPosition.dx, width);
                  });
                }
              : null,
          onHorizontalDragUpdate: interactive
              ? (details) {
                  setState(() {
                    _dragMoved = true;
                    _dragMs = _positionAt(details.localPosition.dx, width);
                  });
                }
              : null,
          onHorizontalDragEnd: interactive
              ? (_) => _finishDrag(commit: true)
              : null,
          onHorizontalDragCancel: interactive
              ? () => _finishDrag(commit: _dragMoved)
              : null,
          child: SizedBox(
            height: 40,
            width: width,
            child: CustomPaint(
              painter: _ProgressPainter(
                positionMs: _posMs,
                durationMs: _durMs,
                ranges: widget.ranges,
                accent: widget.accent,
                dragging: _dragging && interactive,
                showThumb: widget.duration > Duration.zero,
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ProgressPainter extends CustomPainter {
  _ProgressPainter({
    required this.positionMs,
    required this.durationMs,
    required this.ranges,
    required this.accent,
    required this.dragging,
    required this.showThumb,
  });

  final double positionMs;
  final double durationMs;
  final List<({int startMs, int endMs})> ranges;
  final Color accent;
  final bool dragging;
  final bool showThumb;

  static const double _barH = 3.0;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final cy = h / 2;
    final track = RRect.fromRectAndRadius(
      Rect.fromLTWH(0, cy - _barH / 2, w, _barH),
      const Radius.circular(2),
    );

    // ① 轨道
    canvas.drawRRect(
      track,
      Paint()..color = Colors.white.withValues(alpha: .12),
    );

    double x(double ms) => (ms / durationMs).clamp(0.0, 1.0) * w;

    // ② 已缓存区间（浅色）
    final cachePaint = Paint()..color = Colors.white.withValues(alpha: .42);
    for (final r in ranges) {
      final a = x(r.startMs.toDouble());
      final b = x(r.endMs.toDouble());
      if (b - a < 0.6) continue;
      canvas.save();
      canvas.clipRRect(track);
      canvas.drawRect(
        Rect.fromLTRB(a, cy - _barH / 2, b, cy + _barH / 2),
        cachePaint,
      );
      canvas.restore();
    }

    // ③ 已播放（accent）
    final playedW = (positionMs / durationMs).clamp(0.0, 1.0) * w;
    if (playedW > 0) {
      canvas.save();
      canvas.clipRRect(track);
      canvas.drawRect(
        Rect.fromLTRB(0, cy - _barH / 2, playedW, cy + _barH / 2),
        Paint()..color = accent,
      );
      canvas.restore();
    }

    if (!showThumb) return;

    // ④ 滑块
    final thumbR = dragging ? 7.5 : 5.5;
    canvas.drawCircle(Offset(playedW, cy), thumbR, Paint()..color = accent);
    canvas.drawCircle(
      Offset(playedW, cy),
      thumbR,
      Paint()
        ..color = Colors.white.withValues(alpha: .9)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.4,
    );

    // ⑤ 拖动时在滑块上方显示目标时间
    if (dragging) {
      final label = _fmtMs(positionMs);
      final tp = TextPainter(
        text: TextSpan(
          text: label,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 11,
            fontWeight: FontWeight.w600,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final lx = (playedW - tp.width / 2).clamp(
        0.0,
        (w - tp.width).clamp(0.0, w),
      );
      final ly = (cy - 12 - tp.height).clamp(0.0, h);
      final bg = RRect.fromRectAndRadius(
        Rect.fromLTWH(lx - 6, ly - 2, tp.width + 12, tp.height + 4),
        const Radius.circular(5),
      );
      canvas.drawRRect(
        bg,
        Paint()..color = Colors.black.withValues(alpha: .72),
      );
      tp.paint(canvas, Offset(lx, ly));
    }
  }

  static String _fmtMs(double ms) {
    final total = (ms / 1000).round();
    final h = total ~/ 3600;
    final m = (total % 3600) ~/ 60;
    final s = total % 60;
    String two(int v) => v.toString().padLeft(2, '0');
    return h > 0 ? '$h:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
  }

  @override
  bool shouldRepaint(covariant _ProgressPainter old) =>
      old.positionMs != positionMs ||
      old.durationMs != durationMs ||
      old.dragging != dragging ||
      old.showThumb != showThumb ||
      old.accent != accent ||
      !_sameRanges(old.ranges, ranges);

  static bool _sameRanges(
    List<({int startMs, int endMs})> a,
    List<({int startMs, int endMs})> b,
  ) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].startMs != b[i].startMs || a[i].endMs != b[i].endMs) {
        return false;
      }
    }
    return true;
  }
}
