import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/foundation/tray.dart';
import 'package:venera/utils/io.dart';
import 'package:window_manager/window_manager.dart';

import 'glass.dart';
import 'package:venera/utils/translations.dart';

const _kTitleBarHeight = 46.0;

class WindowFrameController extends InheritedWidget {
  /// Whether the window frame is hidden.
  final bool isWindowFrameHidden;

  /// Sets the visibility of the window frame.
  final void Function(bool) setWindowFrame;

  /// Adds a listener that will be called when close button is clicked.
  /// The listener should return `true` to allow the window to be closed.
  final void Function(WindowCloseListener listener) addCloseListener;

  /// Removes a close listener.
  final void Function(WindowCloseListener listener) removeCloseListener;

  const WindowFrameController._create({
    required this.isWindowFrameHidden,
    required this.setWindowFrame,
    required this.addCloseListener,
    required this.removeCloseListener,
    required super.child,
  });

  @override
  bool updateShouldNotify(covariant WindowFrameController oldWidget) {
    return oldWidget.isWindowFrameHidden != isWindowFrameHidden;
  }
}

/// The title bar overlays normal routes. Edge-to-edge readers instead need
/// both layout constraints and MediaQuery to describe the drawable viewport.
class WindowReaderViewport extends StatelessWidget {
  const WindowReaderViewport({super.key, required this.child});
  final Widget child;

  static double inset(BuildContext context) {
    if (!App.isWindows) return 0;
    final frame = context
        .dependOnInheritedWidgetOfExactType<WindowFrameController>();
    return frame != null && !frame.isWindowFrameHidden ? _kTitleBarHeight : 0;
  }

  @override
  Widget build(BuildContext context) {
    if (!App.isWindows) return child;
    final media = MediaQuery.of(context);
    final top = inset(context).clamp(0.0, media.size.height).toDouble();
    return Padding(
      padding: EdgeInsets.only(top: top),
      child: MediaQuery(
        data: media
            .removePadding(removeTop: top > 0)
            .copyWith(size: Size(media.size.width, media.size.height - top)),
        child: ClipRect(child: child),
      ),
    );
  }
}

class WindowFrame extends StatefulWidget {
  const WindowFrame(this.child, {super.key});

  final Widget child;

  @override
  State<WindowFrame> createState() => _WindowFrameState();

  static WindowFrameController of(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<WindowFrameController>()!;
  }
}

typedef WindowCloseListener = bool Function();

/// The window's fullscreen state, shared by the fullscreen shortcut and the
/// reader. Requests run one at a time so a quick double toggle can't
/// interleave the hide / switch / show steps.
abstract final class WindowFullscreen {
  static Future<void> _queue = Future.value();

  static Future<void> toggle() => _enqueue(() async {
    await _apply(!await windowManager.isFullScreen());
  });

  static Future<void> set(bool fullscreen) =>
      _enqueue(() => _apply(fullscreen));

  static Future<void> _enqueue(Future<void> Function() task) {
    if (!App.isDesktop) return Future.value();
    return _queue = _queue.then((_) => task()).catchError((Object e) {
      Log.error("Window", "Failed to switch fullscreen: $e");
    });
  }

  static Future<void> _apply(bool fullscreen) async {
    if (await windowManager.isFullScreen() != fullscreen) {
      await windowManager.hide();
      try {
        await windowManager.setFullScreen(fullscreen);
      } finally {
        await windowManager.show();
      }
    }
    // The title bar is drawn by the app; fullscreen hides it.
    final context = App.rootNavigatorKey.currentContext;
    if (context != null && context.mounted) {
      WindowFrame.of(context).setWindowFrame(!fullscreen);
    }
  }
}

class _WindowFrameState extends State<WindowFrame> {
  bool isWindowFrameHidden = false;
  bool _closing = false;
  var closeListeners = <WindowCloseListener>[];

  /// Sets the visibility of the window frame.
  void setWindowFrame(bool show) {
    setState(() {
      isWindowFrameHidden = !show;
    });
  }

  /// Adds a listener that will be called when close button is clicked.
  /// The listener should return `true` to allow the window to be closed.
  void addCloseListener(WindowCloseListener listener) {
    closeListeners.add(listener);
  }

  /// Removes a close listener.
  void removeCloseListener(WindowCloseListener listener) {
    closeListeners.remove(listener);
  }

  void _onClose() {
    if (_closing) return;
    _closing = true;
    WidgetsBinding.instance.addPostFrameCallback((_) => _closing = false);
    WidgetsBinding.instance.ensureVisualUpdate();
    // LIFO: later-registered listeners sit on top of the UI stack (e.g. the
    // reader) and must get the first chance to veto by popping their route.
    // Early-registered app-level listeners (e.g. DataSync's settle-on-exit)
    // then only run when nothing above vetoed — a genuine exit. Iterate a
    // copy so a veto that tears down its owner can't mutate the list mid-loop.
    for (var listener in closeListeners.reversed.toList()) {
      if (!listener()) {
        return;
      }
    }
    if (App.isWindows && appdata.settings['minimizeToTray'] == true) {
      TrayController.instance.hideToTray();
    } else {
      exit(0);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (App.isMobile) return widget.child;

    Widget body = Stack(
      children: [
        Positioned.fill(
          child: MediaQuery(
            data: MediaQuery.of(context).copyWith(
              padding: isWindowFrameHidden
                  ? null
                  : const EdgeInsets.only(top: _kTitleBarHeight),
            ),
            child: widget.child,
          ),
        ),
        if (!isWindowFrameHidden)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: Material(
              color: workspaceColor(context),
              child: SizedBox(
                height: _kTitleBarHeight,
                child: Row(
                  children: [
                    Expanded(
                      child: SizedBox.expand(
                        child: DragToMoveArea(
                          child: Padding(
                            padding: EdgeInsets.only(
                              left: App.isMacOS ? 84 : 17,
                            ),
                            child: Align(
                              alignment: Alignment.centerLeft,
                              child: Text(
                                'VeneraX',
                                style: Theme.of(context).textTheme.titleSmall,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (!App.isMacOS)
                      Padding(
                        padding: const EdgeInsets.only(right: 10),
                        child: _WindowButtons(onClose: _onClose),
                      ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
    if (App.isLinux) {
      body = VirtualWindowFrame(child: body);
    }

    return WindowFrameController._create(
      isWindowFrameHidden: isWindowFrameHidden,
      setWindowFrame: setWindowFrame,
      addCloseListener: addCloseListener,
      removeCloseListener: removeCloseListener,
      child: body,
    );
  }
}

class _WindowButtons extends StatefulWidget {
  const _WindowButtons({required this.onClose});

  final void Function() onClose;

  @override
  State<_WindowButtons> createState() => _WindowButtonsState();
}

class _WindowButtonsState extends State<_WindowButtons> with WindowListener {
  bool isMaximized = false;

  @override
  void initState() {
    windowManager.addListener(this);
    windowManager.isMaximized().then((value) {
      if (mounted && value) {
        setState(() {
          isMaximized = true;
        });
      }
    });
    super.initState();
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    super.dispose();
  }

  @override
  void onWindowMaximize() {
    setState(() {
      isMaximized = true;
    });
    super.onWindowMaximize();
  }

  @override
  void onWindowUnmaximize() {
    setState(() {
      isMaximized = false;
    });
    super.onWindowUnmaximize();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    Widget button(
      String label,
      IconData icon,
      VoidCallback run, {
      bool close = false,
    }) {
      return IconButton(
        // The title bar sits above the Navigator and has no tooltip Overlay.
        icon: Icon(icon, semanticLabel: label.tl, size: close ? 18 : 16),
        style: ButtonStyle(
          minimumSize: const WidgetStatePropertyAll(Size(40, 32)),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          padding: const WidgetStatePropertyAll(EdgeInsets.zero),
          foregroundColor: WidgetStateProperty.resolveWith(
            (states) => close && states.contains(WidgetState.hovered)
                ? Colors.white
                : colors.onSurface,
          ),
          overlayColor: WidgetStateProperty.resolveWith(
            (states) => close && states.contains(WidgetState.hovered)
                ? const Color(0xffe44748)
                : null,
          ),
        ),
        onPressed: run,
      );
    }

    return ToolbarCapsule(
      key: const ValueKey('window-controls'),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            button('Minimize', Icons.remove_rounded, windowManager.minimize),
            if (isMaximized)
              button(
                'Restore window',
                Icons.filter_none_rounded,
                windowManager.unmaximize,
              )
            else
              button(
                'Maximize',
                Icons.crop_square_rounded,
                windowManager.maximize,
              ),
            button('Close', Icons.close_rounded, widget.onClose, close: true),
          ],
        ),
      ),
    );
  }
}

class WindowPlacement {
  final Rect rect;

  final bool isMaximized;

  const WindowPlacement(this.rect, this.isMaximized);

  Future<void> applyToWindow() async {
    await windowManager.setBounds(rect);

    if (!validate(rect)) {
      await windowManager.center();
    }

    if (isMaximized) {
      await windowManager.maximize();
    }
  }

  Future<void> writeToFile() async {
    // Atomic replace: this is rewritten on every geometry change from a
    // 100ms poll loop, so a kill mid-write (typically at app close) would
    // corrupt the file and reset the window placement.
    await writeStringAtomic(
      "${App.dataPath}/window_placement",
      jsonEncode({
        'width': rect.width,
        'height': rect.height,
        'x': rect.topLeft.dx,
        'y': rect.topLeft.dy,
        'isMaximized': isMaximized,
      }),
    );
  }

  static Future<WindowPlacement> loadFromFile() async {
    try {
      var file = File("${App.dataPath}/window_placement");
      if (!file.existsSync()) {
        return defaultPlacement;
      }
      var json = jsonDecode(await file.readAsString());
      var rect = Rect.fromLTWH(
        json['x'],
        json['y'],
        json['width'],
        json['height'],
      );
      return WindowPlacement(rect, json['isMaximized']);
    } catch (e) {
      return defaultPlacement;
    }
  }

  static Rect? lastValidRect;

  static Future<WindowPlacement> get current async {
    var rect = await windowManager.getBounds();
    if (validate(rect)) {
      lastValidRect = rect;
    } else {
      rect = lastValidRect ?? defaultPlacement.rect;
    }
    var isMaximized = await windowManager.isMaximized();
    return WindowPlacement(rect, isMaximized);
  }

  static const defaultPlacement = WindowPlacement(
    Rect.fromLTWH(10, 10, 900, 600),
    false,
  );

  static WindowPlacement cache = defaultPlacement;

  static Timer? timer;

  static void loop() async {
    timer ??= Timer.periodic(const Duration(milliseconds: 100), (timer) async {
      var placement = await WindowPlacement.current;
      if (placement.rect != cache.rect ||
          placement.isMaximized != cache.isMaximized) {
        cache = placement;
        await placement.writeToFile();
      }
    });
  }

  static bool validate(Rect rect) {
    return rect.topLeft.dx >= 0 && rect.topLeft.dy >= 0;
  }
}

class VirtualWindowFrame extends StatefulWidget {
  const VirtualWindowFrame({super.key, required this.child});

  /// The [child] contained by the VirtualWindowFrame.
  final Widget child;

  @override
  State<StatefulWidget> createState() => _VirtualWindowFrameState();
}

class _VirtualWindowFrameState extends State<VirtualWindowFrame>
    with WindowListener {
  bool _isFocused = true;
  bool _isMaximized = false;
  bool _isFullScreen = false;

  @override
  void initState() {
    windowManager.addListener(this);
    super.initState();
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    super.dispose();
  }

  Widget _buildVirtualWindowFrame(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(_isMaximized ? 0 : 8),
        color: Colors.transparent,
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: Colors.black.toOpacity(_isFocused ? 0.4 : 0.2),
            blurRadius: 4,
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: widget.child,
    );
  }

  @override
  Widget build(BuildContext context) {
    return DragToResizeArea(
      enableResizeEdges: (_isMaximized || _isFullScreen) ? [] : null,
      child: Padding(
        padding: EdgeInsets.all(_isMaximized ? 0 : 4),
        child: _buildVirtualWindowFrame(context),
      ),
    );
  }

  @override
  void onWindowFocus() {
    setState(() {
      _isFocused = true;
    });
  }

  @override
  void onWindowBlur() {
    setState(() {
      _isFocused = false;
    });
  }

  @override
  void onWindowMaximize() {
    setState(() {
      _isMaximized = true;
    });
  }

  @override
  void onWindowUnmaximize() {
    setState(() {
      _isMaximized = false;
    });
  }

  @override
  void onWindowEnterFullScreen() {
    setState(() {
      _isFullScreen = true;
    });
  }

  @override
  void onWindowLeaveFullScreen() {
    setState(() {
      _isFullScreen = false;
    });
  }
}

// ignore: non_constant_identifier_names
TransitionBuilder VirtualWindowFrameInit() {
  return (_, Widget? child) {
    return VirtualWindowFrame(child: child!);
  };
}
