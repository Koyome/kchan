import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme.dart';

final iosGlassRoutes = IosGlassRouteObserver();

typedef IosGlassMenuItem = ({
  int id,
  String title,
  String symbol,
  bool selected,
});

class IosGlassRouteObserver extends NavigatorObserver {
  final visible = ValueNotifier<Route<dynamic>?>(null);
  Route<dynamic>? _top;
  Animation<double>? _animation;
  int _closing = 0;

  @override
  void didChangeTop(Route<dynamic> topRoute, Route<dynamic>? previousTopRoute) {
    _animation?.removeStatusListener(_update);
    _top = topRoute;
    _animation = topRoute is TransitionRoute<dynamic>
        ? topRoute.animation
        : null;
    _animation?.addStatusListener(_update);
    _update();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is! TransitionRoute<dynamic>) return;
    // Navigator makes the underlying page current before the sheet slides off.
    _closing++;
    _update();
    route.completed.then((_) {
      _closing--;
      _update();
    });
  }

  void _update([AnimationStatus? _]) {
    visible.value = _closing == 0 && (_animation?.isCompleted ?? true)
        ? _top
        : null;
  }
}

class IosGlassIconButton extends StatefulWidget {
  const IosGlassIconButton({
    super.key,
    required this.symbol,
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.caption,
    this.menuItems = const [],
    this.onMenuSelected,
  });

  final String symbol;
  final String tooltip;
  final Widget icon;
  final VoidCallback onPressed;
  final String? caption;
  final List<IosGlassMenuItem> menuItems;
  final ValueChanged<int>? onMenuSelected;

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

    final route = ModalRoute.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    return FutureBuilder<bool>(
      future: _supportsGlass,
      builder: (_, snapshot) {
        if (snapshot.data != true) return fallback;
        return SizedBox(
          width: caption == null ? 48 : 96,
          height: 48,
          child: ValueListenableBuilder<Route<dynamic>?>(
            valueListenable: iosGlassRoutes.visible,
            builder: (_, top, button) => route != null && identical(top, route)
                ? button!
                : const SizedBox.shrink(),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(24),
              child: UiKitView(
                key: ValueKey((
                  widget.symbol,
                  widget.tooltip,
                  caption,
                  dark,
                  Object.hashAll(widget.menuItems),
                )),
                viewType: _view,
                creationParams: {
                  'symbol': widget.symbol,
                  'label': widget.tooltip,
                  if (caption != null) 'caption': caption,
                  if (widget.menuItems.isNotEmpty)
                    'menu': [
                      for (final item in widget.menuItems)
                        {
                          'id': item.id,
                          'title': item.title,
                          'symbol': item.symbol,
                          'selected': item.selected,
                        },
                    ],
                  'dark': dark,
                },
                creationParamsCodec: const StandardMessageCodec(),
                onPlatformViewCreated: (id) {
                  if (!mounted) return;
                  _channel?.setMethodCallHandler(null);
                  _channel = MethodChannel('$_view/$id')
                    ..setMethodCallHandler((call) async {
                      if (!mounted ||
                          !identical(iosGlassRoutes.visible.value, route)) {
                        return;
                      }
                      if (call.method == 'press') {
                        widget.onPressed();
                      } else if (call.method == 'selectMenu' &&
                          call.arguments is int) {
                        final id = call.arguments as int;
                        if (widget.menuItems.any((item) => item.id == id)) {
                          widget.onMenuSelected?.call(id);
                        }
                      }
                    });
                },
              ),
            ),
          ),
        );
      },
    );
  }
}
