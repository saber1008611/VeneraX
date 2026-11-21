import 'dart:ui';

/// Number of configurable tap areas in the reader grid.
const readerTapZoneCount = 9;

const readerTapZonePrevious = 'prev';
const readerTapZoneNext = 'next';
const readerTapZonePreviousChapter = 'prevChapter';
const readerTapZoneNextChapter = 'nextChapter';
const readerTapZoneNone = 'none';

const readerTapZoneActions = <String>[
  readerTapZonePrevious,
  readerTapZoneNext,
  readerTapZonePreviousChapter,
  readerTapZoneNextChapter,
  readerTapZoneNone,
];

/// Universal default that works for both vertical and horizontal reading:
/// page turns fill the bands, the corners jump chapters, and the center opens
/// the toolbar.
const defaultReaderTapZoneGrid = <String>[
  readerTapZonePreviousChapter,
  readerTapZonePrevious,
  readerTapZoneNextChapter,
  readerTapZonePrevious,
  readerTapZoneNone,
  readerTapZoneNext,
  readerTapZoneNext,
  readerTapZoneNext,
  readerTapZoneNext,
];

String normalizeReaderTapZoneAction(Object? value) {
  return readerTapZoneActions.contains(value)
      ? value as String
      : readerTapZoneNone;
}

/// Returns the row-major index (0..8) of [position] in a 3x3 grid.
///
/// Points on or outside an edge are clamped to the nearest cell. The center
/// cell deliberately has no implicit action; it is the area that opens or
/// closes the reader toolbar unless the user assigns something else.
int readerTapZoneIndexAt(Offset position, Size size) {
  if (size.width <= 0 || size.height <= 0) return 4;
  final column = (position.dx / size.width * 3).floor().clamp(0, 2);
  final row = (position.dy / size.height * 3).floor().clamp(0, 2);
  return row * 3 + column;
}

/// Resolves the nine-cell layout, or the universal default when unset.
List<String> resolveReaderTapZoneGrid(Object? stored) {
  List<Object?>? values;
  if (stored is Iterable<Object?> && stored.length == readerTapZoneCount) {
    values = stored.toList(growable: false);
  } else if (stored is String) {
    final parts = stored.split(',');
    if (parts.length == readerTapZoneCount) values = parts;
  }
  if (values != null) {
    return [for (final value in values) normalizeReaderTapZoneAction(value)];
  }

  return List<String>.of(defaultReaderTapZoneGrid);
}
