part of 'components.dart';

class BlurEffect extends StatelessWidget {
  final Widget child;

  final double blur;

  final BorderRadius? borderRadius;

  const BlurEffect({
    required this.child,
    this.borderRadius,
    this.blur = 15,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    // A zero sigma blurs nothing, but BackdropFilter still snapshots the
    // backdrop and runs a filter pass every frame. Readers that sit on top of
    // a full-screen page image cannot afford that, so skip it entirely.
    if (blur <= 0) {
      return borderRadius == null ? child : ClipRRect(
        borderRadius: borderRadius!,
        child: child,
      );
    }
    return ClipRRect(
      borderRadius: borderRadius ?? BorderRadius.zero,
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(
          sigmaX: blur,
          sigmaY: blur,
          tileMode: TileMode.mirror,
        ),
        child: child,
      ),
    );
  }
}
