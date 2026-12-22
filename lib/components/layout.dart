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

class SliverGridDelegateWithComics extends SliverGridDelegate {
  SliverGridDelegateWithComics();

  final double scale = (appdata.settings['comicTileScale'] as num).toDouble();

  /// Cards per row on phones and tablets (from the setting, 2-10). Null on
  /// desktop: there the grid keeps the original behaviour and derives the
  /// count from the window width and the tile size slider.
  final int? columns = App.isDesktop
      ? null
      : ((appdata.settings['comicGridColumns'] as num?)?.toInt() ?? 3).clamp(
          2,
          10,
        );

  @override
  SliverGridLayout getLayout(SliverConstraints constraints) {
    return layoutForWidth(
      constraints.crossAxisExtent,
      reverse: axisDirectionIsReversed(constraints.crossAxisDirection),
    );
  }

  int columnsForWidth(double width) {
    // Mobile uses the configured count; a desktop window keeps the adaptive
    // layout (192dp base tile scaled by the slider).
    int crossAxisCount = columns ?? (width / (192.0 * scale)).ceil();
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
    // The tile size slider stretches the card instead of the column count:
    // smaller cards are shorter, bigger cards taller.
    final childAspectRatio = 0.64 / scale;
    const crossAxisSpacing = 0.0;
    final crossAxisCount = columnsForWidth(width);
    final double usableCrossAxisExtent = math.max(
      0.0,
      width - crossAxisSpacing * (crossAxisCount - 1),
    );
    final double childCrossAxisExtent = usableCrossAxisExtent / crossAxisCount;
    // Reserve the title and padding separately on narrow grids. Otherwise
    // reducing tile scale can turn a portrait cover into a landscape crop.
    final childMainAxisExtent = math.max(
      childCrossAxisExtent / childAspectRatio,
      42.0 + math.max(0.0, childCrossAxisExtent - 12) * 1.32,
    );
    return SliverGridRegularTileLayout(
      crossAxisCount: crossAxisCount,
      mainAxisStride: childMainAxisExtent,
      crossAxisStride: childCrossAxisExtent + crossAxisSpacing,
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
