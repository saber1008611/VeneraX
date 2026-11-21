import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/reader_tap_zones.dart';

void main() {
  const size = Size(300, 600);

  test('maps points to row-major 3x3 cells', () {
    expect(readerTapZoneIndexAt(const Offset(0, 0), size), 0);
    expect(readerTapZoneIndexAt(const Offset(150, 0), size), 1);
    expect(readerTapZoneIndexAt(const Offset(299, 0), size), 2);
    expect(readerTapZoneIndexAt(const Offset(0, 300), size), 3);
    expect(readerTapZoneIndexAt(const Offset(150, 300), size), 4);
    expect(readerTapZoneIndexAt(const Offset(299, 300), size), 5);
    expect(readerTapZoneIndexAt(const Offset(0, 599), size), 6);
    expect(readerTapZoneIndexAt(const Offset(150, 599), size), 7);
    expect(readerTapZoneIndexAt(const Offset(299, 599), size), 8);
  });

  test('clamps points outside the screen to an edge cell', () {
    expect(readerTapZoneIndexAt(const Offset(-20, -20), size), 0);
    expect(readerTapZoneIndexAt(const Offset(500, 900), size), 8);
    expect(readerTapZoneIndexAt(Offset.zero, Size.zero), 4);
  });

  test('uses the default grid when none is stored', () {
    expect(resolveReaderTapZoneGrid(null), defaultReaderTapZoneGrid);
    expect(resolveReaderTapZoneGrid(null)[0], readerTapZonePreviousChapter);
    expect(resolveReaderTapZoneGrid(null)[2], readerTapZoneNextChapter);
    expect(resolveReaderTapZoneGrid(null)[4], readerTapZoneNone);
  });

  test('stored grid wins and invalid actions become no action', () {
    expect(
      resolveReaderTapZoneGrid([
        'next',
        'bad',
        'prev',
        'none',
        'next',
        'prev',
        'prev',
        'none',
        'next',
      ]),
      ['next', 'none', 'prev', 'none', 'next', 'prev', 'prev', 'none', 'next'],
    );
    expect(
      resolveReaderTapZoneGrid('next,prev,none,next,prev,none,next,prev,none'),
      ['next', 'prev', 'none', 'next', 'prev', 'none', 'next', 'prev', 'none'],
    );
    expect(
      resolveReaderTapZoneGrid([
        'prevChapter',
        'nextChapter',
        'prev',
        'next',
        'none',
        'prev',
        'next',
        'none',
        'prevChapter',
      ]),
      [
        'prevChapter',
        'nextChapter',
        'prev',
        'next',
        'none',
        'prev',
        'next',
        'none',
        'prevChapter',
      ],
    );
  });

  test('short stored grids fall back to the default grid', () {
    expect(
      resolveReaderTapZoneGrid(['next', 'next']),
      defaultReaderTapZoneGrid,
    );
  });
}
