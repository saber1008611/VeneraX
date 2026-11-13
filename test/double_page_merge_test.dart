import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/double_page_merge.dart';
import 'package:venera/foundation/gallery_layout.dart';
import 'package:venera/foundation/wide_page_split.dart';

void main() {
  group('DoublePageMerge.fromSetting', () {
    test('reads the two merge values', () {
      expect(
        DoublePageMerge.fromSetting('mergeLeftFirst'),
        DoublePageMerge.leftFirst,
      );
      expect(
        DoublePageMerge.fromSetting('mergeRightFirst'),
        DoublePageMerge.rightFirst,
      );
      expect(DoublePageMerge.fromSetting('mergeLeftFirst').isOn, isTrue);
      expect(DoublePageMerge.fromSetting('mergeRightFirst').rightToLeft, isTrue);
      expect(DoublePageMerge.fromSetting('mergeLeftFirst').rightToLeft, isFalse);
    });

    test('leaves merging off for every other value', () {
      for (final value in [null, 'off', 'rightFirst', 'leftFirst', 1, true]) {
        expect(DoublePageMerge.fromSetting(value), DoublePageMerge.off);
        expect(DoublePageMerge.fromSetting(value).isOn, isFalse);
      }
      expect(DoublePageMerge.off.rightToLeft, isFalse);
    });

    test('the split setting ignores a merge value', () {
      // Both live in `splitWidePages`; a merge means no cutting.
      expect(WidePageSplit.fromSetting('mergeLeftFirst'), WidePageSplit.off);
      expect(WidePageSplit.fromSetting('mergeRightFirst'), WidePageSplit.off);
    });
  });

  group('GalleryLayout pairing', () {
    test('pairs consecutive images when a screen holds two', () {
      final layout = GalleryLayout(imageCount: 5, imagesPerScreen: 2);
      expect(layout.screenCount, 3);
      expect(layout.imagesOf(1), (0, 2));
      expect(layout.imagesOf(2), (2, 4));
      expect(layout.imagesOf(3), (4, 5));
    });

    test('gives a landscape image a screen of its own', () {
      final layout = GalleryLayout(
        imageCount: 4,
        imagesPerScreen: 2,
        wide: {1},
      );
      expect(layout.screenCount, 3);
      expect(layout.imagesOf(1), (0, 1));
      expect(layout.imagesOf(2), (1, 2));
      expect(layout.imagesOf(3), (2, 4));
    });

    test('maps a page back to the screen that holds it', () {
      final layout = GalleryLayout(imageCount: 6, imagesPerScreen: 2);
      expect(layout.screenOf(0), 1);
      expect(layout.screenOf(1), 1);
      expect(layout.screenOf(3), 2);
      expect(layout.screenOf(5), 3);
    });

    test('a single first image keeps the pairs after it aligned', () {
      final layout = GalleryLayout(
        imageCount: 5,
        imagesPerScreen: 2,
        singleFirst: true,
      );
      expect(layout.imagesOf(1), (0, 1));
      expect(layout.imagesOf(2), (1, 3));
      expect(layout.imagesOf(3), (3, 5));
    });
  });
}
