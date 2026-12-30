import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/scheduler.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';

/// Only floating surfaces sample the backdrop. A list of settings shares
/// the panel's single blur, regardless of how many rows it contains.
enum GlassStyle {
  clear('Clear glass', 10),
  semi('Semi-transparent', 0),
  off('Off', 0);

  const GlassStyle(this.label, this.sigma);
  final String label;
  final double sigma;

  static GlassStyle parse(Object? value) =>
      values.where((item) => item.name == value).firstOrNull ?? semi;

  static GlassStyle of(BuildContext context) =>
      MediaQuery.maybeHighContrastOf(context) == true
      ? off
      : Theme.of(context).extension<GlassTheme>()?.style ?? off;

  Color tint(ColorScheme colors, {bool card = false}) {
    if (this == off) return colors.surface;
    final dark = colors.brightness == Brightness.dark;
    final base = dark ? const Color(0xff11151f) : Colors.white;
    // Semi uses the same tint as clear glass while the list is moving.
    final alpha = (card ? .42 : .57) + (dark ? .08 : 0);
    return Color.lerp(
      base,
      colors.surface,
      .24,
    )!.withValues(alpha: this == semi ? .73 + .24 * alpha : alpha);
  }
}

class GlassTheme extends ThemeExtension<GlassTheme> {
  const GlassTheme(this.style);
  final GlassStyle style;

  @override
  GlassTheme copyWith({GlassStyle? style}) => GlassTheme(style ?? this.style);

  @override
  GlassTheme lerp(GlassTheme? other, double t) =>
      other == null || t < .5 ? this : other;
}

Color workspaceColor(BuildContext context) {
  final scheme = Theme.of(context).colorScheme;
  if (MediaQuery.highContrastOf(context)) return scheme.surface;
  return scheme.brightness == Brightness.dark
      ? const Color(0xff1c1c1e)
      : const Color(0xfff2f2f7);
}

bool get usesWorkspaceStyle =>
    defaultTargetPlatform == TargetPlatform.windows ||
    defaultTargetPlatform == TargetPlatform.android ||
    defaultTargetPlatform == TargetPlatform.iOS;

bool useWorkspaceFrame(BuildContext context) =>
    usesWorkspaceStyle &&
    (defaultTargetPlatform == TargetPlatform.windows ||
        MediaQuery.sizeOf(context).shortestSide >= 600);

/// Every opaque page owns its background, including during route transitions.
/// Keep the artwork layer of the reader completely independent.
class GlassBackground extends StatelessWidget {
  const GlassBackground({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final style = GlassStyle.of(context);
    if (GlassPanel.inside(context)) return child;
    final dark = colors.brightness == Brightness.dark;
    final ios = useWorkspaceFrame(context);
    final tint = Color.lerp(colors.surface, colors.primary, dark ? .14 : .08)!;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: ios ? workspaceColor(context) : colors.surface,
        gradient: ios || style == GlassStyle.off
            ? null
            : LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color.lerp(tint, const Color(0xff68bcff), dark ? .08 : .17)!,
                  colors.surface,
                  Color.lerp(tint, const Color(0xffaaa0ff), dark ? .09 : .12)!,
                ],
                stops: const [0, .54, 1],
              ),
      ),
      child: Theme(
        data: style == GlassStyle.off
            ? theme
            : theme.copyWith(scaffoldBackgroundColor: Colors.transparent),
        child: Material(type: MaterialType.transparency, child: child),
      ),
    );
  }
}

/// A clipped backdrop still forces a render pass over a moving grid.
/// Only the floating controls subscribe, and only the two edges of an
/// interaction rebuild them. A quiet timer also handles disposed scrollables.
class GlassMotion extends StatefulWidget {
  const GlassMotion({required this.child, super.key});
  final Widget child;

  static bool moving(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<_GlassActivity>()
          ?.notifier
          ?.value ??
      false;

  @override
  State<GlassMotion> createState() => _GlassMotionState();
}

class _GlassActivity extends InheritedNotifier<ValueNotifier<bool>> {
  const _GlassActivity({required super.notifier, required super.child});
}

class _GlassMotionState extends State<GlassMotion> {
  final _moving = ValueNotifier(false);
  Timer? _timer;
  bool _updated = false;
  static const _interval = Duration(milliseconds: 110);

  void _checkIdle() {
    if (_updated) {
      _updated = false;
      _timer = Timer(_interval, _checkIdle);
    } else {
      _timer = null;
      _moving.value = false;
    }
  }

  bool _observe(ScrollNotification notification) {
    if (notification is ScrollStartNotification ||
        notification is ScrollUpdateNotification) {
      _markMoving();
    }
    return false;
  }

  void _markMoving() {
    if (_timer != null) {
      _updated = true;
      return;
    }
    _timer = Timer(_interval, _checkIdle);
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _timer != null) _moving.value = true;
      });
    } else {
      _moving.value = true;
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _moving.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Keep the subtree in place on a style switch, but skip scroll timers
    // and pointer tracking when there is no live backdrop to suspend.
    final track = GlassStyle.of(context) == GlassStyle.clear;
    return NotificationListener<ScrollNotification>(
      onNotification: track ? _observe : (_) => false,
      child: Listener(
        // The first drag samples precede ScrollStart by the touch slop.
        // Release the backdrop then, without flashing on simple taps.
        onPointerMove: !track
            ? null
            : (event) {
                if (_timer == null && event.delta.distanceSquared > 1) {
                  _markMoving();
                }
              },
        child: _GlassActivity(notifier: _moving, child: widget.child),
      ),
    );
  }
}

/// A stationary surface with a fine light edge. Cards use only the tint
/// because the background underneath is already diffuse.
class GlassSurface extends StatelessWidget {
  const GlassSurface({
    super.key,
    required this.child,
    this.radius = const BorderRadius.all(Radius.circular(22)),
    this.blur = true,
    this.elevated = false,
    this.style,
    this.fallback,
    this.edge = true,
    this.floating = false,
    this.suspendBlur = false,
  });

  final Widget child;
  final BorderRadius radius;
  final bool blur, elevated, edge, floating;
  final bool suspendBlur;
  final GlassStyle? style;
  final Color? fallback;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final effect = style ?? GlassStyle.of(context);
    final dark = colors.brightness == Brightness.dark;
    final active = effect != GlassStyle.off;
    final moving =
        effect == GlassStyle.clear &&
        (suspendBlur || (floating && GlassMotion.moving(context)));
    final surface = moving ? GlassStyle.semi : effect;
    final tint = surface.tint(colors, card: !blur);
    final edgeColor = Colors.white.withValues(alpha: dark ? .17 : .77);
    Widget body = DecoratedBox(
      decoration: BoxDecoration(
        // A shader also applies the paint alpha. Setting both would square
        // the opacity and wash out text on high-contrast artwork.
        color: active ? null : fallback ?? colors.surfaceContainerHigh,
        gradient: active
            ? LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color.alphaBlend(
                    Colors.white.withValues(alpha: dark ? .07 : .18),
                    tint,
                  ),
                  tint,
                  Color.alphaBlend(
                    colors.primary.withValues(alpha: .045),
                    tint,
                  ),
                ],
              )
            : null,
      ),
      child: Material(
        type: MaterialType.transparency,
        shape: RoundedRectangleBorder(borderRadius: radius),
        child: child,
      ),
    );
    if (blur && effect != GlassStyle.semi) {
      body = BackdropFilter(
        enabled: active && !moving,
        filter: ui.ImageFilter.blur(
          sigmaX: effect.sigma,
          sigmaY: effect.sigma,
          tileMode: TileMode.clamp,
        ),
        child: body,
      );
    }
    final panel = Container(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: elevated && surface != GlassStyle.semi
            ? [
                BoxShadow(
                  color: colors.shadow.withValues(alpha: dark ? .25 : .12),
                  blurRadius: 16,
                  offset: const Offset(0, 5),
                ),
              ]
            : null,
      ),
      foregroundDecoration: !edge
          ? null
          : BoxDecoration(
              borderRadius: radius,
              border: Border.all(
                width: .85,
                color: active ? edgeColor : colors.outlineVariant,
              ),
            ),
      clipBehavior: Clip.antiAlias,
      child: body,
    );
    // The semi-transparent floating bar never samples the grid underneath.
    // Keep its paint commands separate from the scrolling content.
    return effect == GlassStyle.semi && floating && elevated
        ? RepaintBoundary(child: panel)
        : panel;
  }
}

class GlassPanel extends StatelessWidget {
  const GlassPanel({super.key, required this.child, required this.radius});
  final Widget child;
  final BorderRadius radius;

  static bool inside(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_PanelScope>() != null;

  @override
  Widget build(BuildContext context) => GlassSurface(
    radius: radius,
    fallback: Theme.of(context).colorScheme.surface,
    floating: true,
    child: _PanelScope(
      child: Theme(
        data: Theme.of(
          context,
        ).copyWith(scaffoldBackgroundColor: Colors.transparent),
        child: child,
      ),
    ),
  );
}

class _PanelScope extends InheritedWidget {
  const _PanelScope({required super.child});
  @override
  bool updateShouldNotify(_PanelScope oldWidget) => false;
}

Future<T?> showGlassBottomSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool useRootNavigator = false,
  bool isScrollControlled = false,
  bool useSafeArea = false,
  bool showDragHandle = false,
  Color? barrierColor,
  BoxConstraints? constraints,
}) => showModalBottomSheet<T>(
  context: context,
  useRootNavigator: useRootNavigator,
  isScrollControlled: isScrollControlled,
  useSafeArea: useSafeArea,
  constraints: constraints,
  barrierColor: barrierColor ?? const Color(0x40071022),
  backgroundColor: Colors.transparent,
  elevation: 0,
  showDragHandle: false,
  builder: (context) => GlassPanel(
    radius: const BorderRadius.vertical(top: Radius.circular(28)),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (showDragHandle)
          ExcludeSemantics(
            child: Container(
              width: 36,
              height: 5,
              margin: const EdgeInsets.symmetric(vertical: 14),
              decoration: BoxDecoration(
                color: Theme.of(
                  context,
                ).colorScheme.onSurface.withValues(alpha: .25),
                borderRadius: BorderRadius.circular(4),
              ),
            ),
          ),
        Flexible(child: Builder(builder: builder)),
      ],
    ),
  ),
);

/// A continuous corner and a hairline around the whole workspace. No backdrop
/// sampling or saveLayer over the scrolling page. Keep the subtree in place
/// through resize, rotation and fullscreen transitions.
class WorkspaceFrame extends StatelessWidget {
  const WorkspaceFrame({super.key, required this.enabled, required this.child});
  final bool enabled;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final radius = BorderRadius.circular(enabled ? 27 : 0);
    return ColoredBox(
      color: enabled ? Colors.black : Colors.transparent,
      child: Padding(
        padding: EdgeInsets.all(enabled ? 4 : 0),
        child: ClipRSuperellipse(
          borderRadius: radius,
          clipBehavior: enabled ? Clip.antiAlias : Clip.none,
          child: DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: ShapeDecoration(
              shape: RoundedSuperellipseBorder(
                borderRadius: radius,
                side: enabled
                    ? BorderSide(
                        color: Colors.white.withValues(alpha: dark ? .14 : .65),
                        width: .75,
                      )
                    : BorderSide.none,
              ),
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

/// Shared treatment for the window controls and page toolbars.
class ToolbarCapsule extends StatelessWidget {
  const ToolbarCapsule({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final dark = scheme.brightness == Brightness.dark;
    final opaque = GlassStyle.of(context) == GlassStyle.off;
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: opaque
            ? scheme.surfaceContainerHigh
            : dark
            ? const Color(0xDB35353A)
            : const Color(0xD9FFFFFF),
        shape: StadiumBorder(
          side: BorderSide(
            width: .7,
            color: dark ? const Color(0x42FFFFFF) : const Color(0x21000000),
          ),
        ),
        shadows: [
          BoxShadow(
            color: Colors.black.withValues(alpha: dark ? .18 : .065),
            blurRadius: 9,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Material(
        type: MaterialType.transparency,
        shape: const StadiumBorder(),
        child: IconTheme.merge(
          data: IconThemeData(color: scheme.onSurface, size: 21),
          child: child,
        ),
      ),
    );
  }
}
