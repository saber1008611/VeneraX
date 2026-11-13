/// How the reader pairs two consecutive pages into one column, the way a
/// printed book shows a spread: one page beside the next.
///
/// The choice is stored in the `splitWidePages` reader setting, next to the two
/// split modes, so that cutting one wide page and merging two pages stay
/// mutually exclusive: a spread is either cut in half or shown whole.
enum DoublePageMerge {
  /// One page at a time.
  off,

  /// The pair reads left to right: the earlier page on the left.
  leftFirst,

  /// The pair reads right to left: the earlier page on the right.
  rightFirst;

  /// The stored value for [DoublePageMerge.leftFirst].
  static const leftFirstValue = 'mergeLeftFirst';

  /// The stored value for [DoublePageMerge.rightFirst].
  static const rightFirstValue = 'mergeRightFirst';

  /// Reads the stored setting value; anything else, including the split modes,
  /// leaves merging off.
  static DoublePageMerge fromSetting(Object? value) {
    return switch (value) {
      leftFirstValue => DoublePageMerge.leftFirst,
      rightFirstValue => DoublePageMerge.rightFirst,
      _ => DoublePageMerge.off,
    };
  }

  /// Whether two pages are shown as one column.
  bool get isOn => this != DoublePageMerge.off;

  /// Whether the pair reads right to left, i.e. the earlier page on the right.
  bool get rightToLeft => this == DoublePageMerge.rightFirst;
}
