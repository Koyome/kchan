import 'package:flutter/material.dart';

import '../api/screen_brightness.dart';
import '../store/local_store.dart';

/// Sliders preview locally. Persist once on release, never on every drag frame.
class PlaybackLevels extends StatefulWidget {
  const PlaybackLevels({
    super.key,
    this.onBrightness,
    this.onVolume,
    this.currentBrightness,
  });
  final ValueChanged<double?>? onBrightness;
  final ValueChanged<double?>? onVolume;
  final double? currentBrightness;

  @override
  State<PlaybackLevels> createState() => _PlaybackLevelsState();
}

class _PlaybackLevelsState extends State<PlaybackLevels> {
  double? _brightness = Store.settings.playerBrightness;
  double? _volume = Store.settings.playerVolume;
  double _system = 50;

  @override
  void initState() {
    super.initState();
    _system = (widget.currentBrightness ?? _system).clamp(1.0, 100.0);
    _sample();
  }

  Future<void> _sample() async {
    final value = await ScreenBrightness.current();
    if (mounted && value != null && _brightness == null) {
      setState(() => _system = value.toDouble().clamp(1.0, 100.0));
    }
  }

  void _change(bool light, double? value, {bool commit = false}) {
    if (light) {
      setState(() => _brightness = value);
      widget.onBrightness?.call(value);
      if (commit) Store.settings.setPlayerBrightness(value);
      if (value == null) _sample();
    } else {
      final gain = value == null ? null : value / 100;
      setState(() => _volume = gain);
      widget.onVolume?.call(gain);
      if (commit) Store.settings.setPlayerVolume(gain);
    }
  }

  Widget _control(bool light) {
    final level = light
        ? _brightness
        : _volume == null
        ? null
        : _volume! * 100;
    final raw = level ?? (light ? _system : 100.0);
    final minVal = light ? 1.0 : 0.0;
    final value = raw.clamp(minVal, 100.0).toDouble();
    final title = light ? '播放亮度' : '播放音量';
    final colors = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Icon(
              light ? Icons.brightness_6_outlined : Icons.volume_up_outlined,
              size: 19,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                title,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (level != null)
              Text(
                '${value.round()}%',
                style: Theme.of(context).textTheme.labelLarge,
              ),
            const SizedBox(width: 8),
            TextButton.icon(
              onPressed: level == null
                  ? null
                  : () => _change(light, null, commit: true),
              icon: Icon(
                level == null ? Icons.check : Icons.restart_alt,
                size: 15,
              ),
              label: const Text('跟随系统', style: TextStyle(fontSize: 12)),
              style: TextButton.styleFrom(
                disabledForegroundColor: colors.primary,
              ),
            ),
          ],
        ),
        Slider(
          min: light ? 1 : 0,
          max: 100,
          value: value,
          label: '${value.round()}%',
          semanticFormatterCallback: (v) => '$title ${v.round()}%',
          onChanged: (v) => _change(light, v),
          onChangeEnd: (v) => _change(light, v, commit: true),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _control(true),
        _control(false),
        Text(
          '拖动后记住设置。亮度仅在播放页生效，音量按系统媒体音量的比例调节。',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    ),
  );
}
