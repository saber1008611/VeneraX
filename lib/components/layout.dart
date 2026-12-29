part of 'components.dart';

class SliverGridViewWithFixedItemHeight extends StatelessWidget {
  const SliverGridViewWithFixedItemHeight({
    required this.delegate,
    required this.maxCrossAxisExtent,
    required this.itemHeight,
    super.key,
  });

  final SliverChildDelegate delegate;

  final double maxCrossAxisExtent;

  final double itemHeight;

  @override
  Widget build(BuildContext context) {
    return SliverLayoutBuilder(
      builder: (context, constraints) => SliverGrid(
        delegate: delegate,
        gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: maxCrossAxisExtent,
          childAspectRatio: calcChildAspectRatio(constraints.crossAxisExtent),
        ),
      ),
    );
  }

  double calcChildAspectRatio(double width) {
    var crossItems = width ~/ maxCrossAxisExtent;
    if (width % maxCrossAxisExtent != 0) {
      crossItems += 1;
    }
    final itemWidth = width / crossItems;
    return itemWidth / itemHeight;
  }
}

class SliverGridDelegateWithFixedHeight extends SliverGridDelegate {
  const SliverGridDelegateWithFixedHeight({
    required this.maxCrossAxisExtent,
    required this.itemHeight,
  });

  final double maxCrossAxisExtent;

  final double itemHeight;

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) {
    final width = constraints.crossAxisExtent;
    var crossItems = width ~/ maxCrossAxisExtent;
    if (width % maxCrossAxisExtent != 0) {
      crossItems += 1;
    }
    return SliverGridRegularTileLayout(
      crossAxisCount: crossItems,
      mainAxisStride: itemHeight,
      crossAxisStride: width / crossItems,
      childMainAxisExtent: itemHeight,
      childCrossAxisExtent: width / crossItems,
      reverseCrossAxis: false,
    );
  }

  @override
  bool shouldRelayout(covariant SliverGridDelegate oldDelegate) {
    if (oldDelegate is! SliverGridDelegateWithFixedHeight) return true;
    if (oldDelegate.maxCrossAxisExtent != maxCrossAxisExtent ||
        oldDelegate.itemHeight != itemHeight) {
      return true;
    }
    return false;
  }
}

/// Mounted above navigation so kept-alive tabs and horizontal shelves see
/// both settings change together, without subscribing every book to settings.
class ComicLayoutScope extends StatelessWidget {
  const ComicLayoutScope({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: appdata.settings,
    child: child,
    builder: (_, child) => _ComicLayout(SliverGridDelegateWithComics(), child!),
  );
}

class _ComicLayout extends InheritedWidget {
  const _ComicLayout(this.delegate, Widget child) : super(child: child);
  final SliverGridDelegateWithComics delegate;

  @override
  bool updateShouldNotify(_ComicLayout oldWidget) =>
      delegate.shouldRelayout(oldWidget.delegate);
}

class SliverGridDelegateWithComics extends SliverGridDelegate {
  SliverGridDelegateWithComics();

  static SliverGridDelegateWithComics of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_ComicLayout>()?.delegate ??
      SliverGridDelegateWithComics();

  final double scale = (appdata.settings['comicTileScale'] as num)
      .toDouble()
      .clamp(0.5, 1.5);
  final int columns =
      ((appdata.settings['comicGridColumns'] as num?)?.toInt() ?? 3).clamp(
        2,
        10,
      );

  static const padding = EdgeInsets.symmetric(horizontal: 6, vertical: 8);
  static const titleHeight = 24.0;

  Size coverSize(double width) {
    final w = math.max(
      0.0,
      width / columnsForWidth(width) - padding.horizontal,
    );
    // Preserve a portrait crop at the minimum while keeping every slider
    // step effective. The column count alone owns the available width.
    return Size(w, w * (1.48 + (scale - 1) * 0.6));
  }

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) {
    return layoutForWidth(
      constraints.crossAxisExtent,
      reverse: axisDirectionIsReversed(constraints.crossAxisDirection),
    );
  }

  int columnsForWidth(double width) {
    int crossAxisCount = columns;
    // Never ask for more columns than the window can give a pixel each; a
    // zero-width viewport would otherwise produce an infinite extent below.
    if (width > 0) {
      crossAxisCount = math.min(crossAxisCount, math.max(1, width ~/ 24));
    }
    crossAxisCount = math.max(1, crossAxisCount);
    return crossAxisCount;
  }

  SliverGridRegularTileLayout layoutForWidth(
    double width, {
    bool reverse = false,
  }) {
    final crossAxisCount = columnsForWidth(width);
    final childCrossAxisExtent = width / crossAxisCount;
    final childMainAxisExtent =
        coverSize(width).height + padding.vertical + titleHeight;
    return SliverGridRegularTileLayout(
      crossAxisCount: crossAxisCount,
      mainAxisStride: childMainAxisExtent,
      crossAxisStride: childCrossAxisExtent,
      childMainAxisExtent: childMainAxisExtent,
      childCrossAxisExtent: childCrossAxisExtent,
      reverseCrossAxis: reverse,
    );
  }

  @override
  bool shouldRelayout(covariant SliverGridDelegate oldDelegate) {
    if (oldDelegate is! SliverGridDelegateWithComics) return true;
    if (oldDelegate.scale != scale || oldDelegate.columns != columns) {
      return true;
    }
    return false;
  }
}

class SliverLazyToBoxAdapter extends StatelessWidget {
  /// Creates a sliver that contains a single box widget which can be lazy loaded.
  const SliverLazyToBoxAdapter({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return SliverList.list(children: [SizedBox(), child]);
  }
}

class SliverAnimatedVisibility extends StatelessWidget {
  const SliverAnimatedVisibility({
    super.key,
    required this.visible,
    required this.child,
  });

  final bool visible;

  final Widget child;

  @override
  Widget build(BuildContext context) {
    var child = visible ? this.child : const SizedBox.shrink();

    return SliverToBoxAdapter(
      child: AnimatedSize(
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeInOut,
        alignment: Alignment.topCenter,
        child: child,
      ),
    );
  }
}
