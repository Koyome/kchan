import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme.dart';

class IosGlassIconButton extends StatefulWidget {
  const IosGlassIconButton({
    super.key,
    required this.symbol,
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.caption,
  });

  final String symbol;
  final String tooltip;
  final Widget icon;
  final VoidCallback onPressed;
  final String? caption;

  @override
  State<IosGlassIconButton> createState() => _IosGlassIconButtonState();
}

class _IosGlassIconButtonState extends State<IosGlassIconButton> {
  static const _view = 'me.koyome.kchan/ios_glass_button';
  static final _supportsGlass = _checkAvailability();
  MethodChannel? _channel;

  static Future<bool> _checkAvailability() async {
    try {
      return await const MethodChannel(
            'me.koyome.kchan/ios_tabs',
          ).invokeMethod<bool>('isAvailable') ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  void dispose() {
    _channel?.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final caption = widget.caption;
    final fallback = caption == null
        ? IconButton(
            tooltip: widget.tooltip,
            icon: widget.icon,
            onPressed: widget.onPressed,
          )
        : Tooltip(
            message: widget.tooltip,
            child: TextButton.icon(
              onPressed: widget.onPressed,
              icon: widget.icon,
              label: Text(caption),
            ),
          );
    if (!useIosPresentation) return fallback;

    final dark = Theme.of(context).brightness == Brightness.dark;
    return FutureBuilder<bool>(
      future: _supportsGlass,
      builder: (_, snapshot) {
        if (snapshot.data != true) return fallback;
        return SizedBox(
          width: caption == null ? 48 : 96,
          height: 48,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(24),
            child: UiKitView(
              key: ValueKey((widget.symbol, widget.tooltip, caption, dark)),
              viewType: _view,
              creationParams: {
                'symbol': widget.symbol,
                'label': widget.tooltip,
                if (caption != null) 'caption': caption,
                'dark': dark,
              },
              creationParamsCodec: const StandardMessageCodec(),
              onPlatformViewCreated: (id) {
                if (!mounted) return;
                _channel?.setMethodCallHandler(null);
                _channel = MethodChannel('$_view/$id')
                  ..setMethodCallHandler((call) async {
                    if (mounted && call.method == 'press') widget.onPressed();
                  });
              },
            ),
          ),
        );
      },
    );
  }
}
