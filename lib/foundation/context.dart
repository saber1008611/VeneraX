import 'package:flutter/material.dart';
import 'package:venera/components/components.dart';

import 'app_page_route.dart';

extension Navigation on BuildContext {
  void pop<T>([T? result]) {
    if (!mounted) return;
    final navigator = Navigator.of(this);
    final route = ModalRoute.of(this);
    // A dismissed route remains mounted through its exit animation. A second
    // tap must not pop the page below it, especially the shell's only route.
    if (route?.navigator == navigator && !route!.isCurrent) return;
    if (navigator.canPop()) navigator.pop(result);
  }

  bool canPop() {
    return Navigator.of(this).canPop();
  }

  Future<T?> to<T>(
    Widget Function() builder, {
    bool keepsShellBar = false,
    bool instant = false,
  }) {
    return Navigator.of(this).push<T>(AppPageRoute(
        builder: (context) => builder(),
        keepsShellBar: keepsShellBar,
        instantTransition: instant));
  }

  /// Push the reader without a page transition.
  ///
  /// The push animation transforms a full-screen page image for 240ms, which
  /// costs the raster thread a stutter right when a chapter opens — the window
  /// every reader complains about. Every entry point into the reader uses this.
  Future<T?> toReader<T>(Widget Function() builder) =>
      to<T>(builder, instant: true);

  Future<void> toReplacement<T>(Widget Function() builder) {
    return Navigator.of(this).pushReplacement(AppPageRoute(
        builder: (context) => builder()));
  }

  // Aspect-scoped MediaQuery reads: MediaQuery.of would subscribe the caller
  // to EVERY aspect, so all of these widgets rebuilt on each frame of the
  // keyboard inset animation — a large part of the Android IME jank (#107).
  double get width => MediaQuery.sizeOf(this).width;

  double get height => MediaQuery.sizeOf(this).height;

  EdgeInsets get padding => MediaQuery.paddingOf(this);

  EdgeInsets get viewInsets => MediaQuery.viewInsetsOf(this);

  ColorScheme get colorScheme => Theme.of(this).colorScheme;

  Brightness get brightness => Theme.of(this).brightness;

  bool get isDarkMode => brightness == Brightness.dark;

  void showMessage({required String message}) {
    showToast(message: message, context: this);
  }

  Color useBackgroundColor(MaterialColor color) {
    return color[brightness == Brightness.light ? 100 : 800]!;
  }

  Color useTextColor(MaterialColor color) {
    return color[brightness == Brightness.light ? 800 : 100]!;
  }
}
