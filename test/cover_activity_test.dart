import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/image_provider/cached_image.dart';
import 'package:venera/foundation/image_provider/cover_activity.dart';

class _SourceCover extends CachedImageProvider {
  _SourceCover(super.url, this.starts, {super.coverPixels})
    : super(sourceKey: 'new_unregistered_source');

  final List<String> starts;

  @override
  CachedImageProvider withCoverSize((int, int)? size) =>
      _SourceCover(url, starts, coverPixels: size);

  @override
  ImageStreamCompleter loadImage(
    CachedImageProvider key,
    ImageDecoderCallback decode,
  ) {
    starts.add(url);
    return OneFrameImageStreamCompleter(Completer<ImageInfo>().future);
  }
}

void main() {
  const platforms = TargetPlatformVariant({
    TargetPlatform.android,
    TargetPlatform.windows,
  });
  testWidgets(
    'uncached cells are paced, obsolete requests leave the queue, cache hits bypass it',
    (tester) async {
      final starts = <String>[];
      final controller = ScrollController();
      final row = ValueNotifier(<String>['cached']);
      final cache = PaintingBinding.instance.imageCache;
      addTearDown(() {
        controller.dispose();
        row.dispose();
        cache.clear();
        cache.clearLiveImages();
      });
      await tester.pumpWidget(
        CoverActivity(
          child: MaterialApp(
            home: Column(
              children: [
                Expanded(
                  child: ListView(
                    controller: controller,
                    children: const [SizedBox(height: 3000)],
                  ),
                ),
                ValueListenableBuilder<List<String>>(
                  valueListenable: row,
                  builder: (_, items, _) => Row(
                    children: [
                      for (final id in items)
                        SizedBox(
                          key: ValueKey(id),
                          width: 48,
                          height: 60,
                          child: comicCoverImage(_SourceCover(id, starts)),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      expect(starts, ['cached']);
      controller.jumpTo(120);
      expect(CoverActivity.moving, isTrue);
      var finished = false;
      CoverActivity.idle.then((_) => finished = true);
      row.value = ['new1', 'new2', 'stale', 'cached'];
      await tester.pump();
      expect(starts, ['cached']);
      expect(find.byType(Image), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 8));
      expect(starts, ['cached', 'new1']);
      expect(finished, isFalse);
      row.value = ['new1', 'new2', 'last'];
      await tester.pump(const Duration(milliseconds: 8));
      expect(starts, ['cached', 'new1', 'new2']);
      await tester.pump(const Duration(milliseconds: 180));
      expect(CoverActivity.moving, isFalse);
      expect(finished, isTrue);
      expect(starts, ['cached', 'new1', 'new2', 'last']);
      await tester.pumpWidget(const SizedBox());
    },
    variant: platforms,
  );

  testWidgets('cold grids share the frame limit and skip disposed rows', (
    tester,
  ) async {
    final starts = <String>[];
    final cache = PaintingBinding.instance.imageCache;
    addTearDown(() {
      cache.clear();
      cache.clearLiveImages();
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Column(
          children: [
            for (var row = 0; row < 2; row++)
              Row(
                children: [
                  for (var i = 0; i < 7; i++)
                    SizedBox(
                      width: 48,
                      height: 60,
                      child: comicCoverImage(
                        _SourceCover('cold-$row-$i', starts),
                      ),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
    expect(starts, hasLength(4));
    await tester.pump(const Duration(milliseconds: 7));
    expect(starts, hasLength(8));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
    expect(starts, hasLength(8));
  }, variant: platforms);

  testWidgets('the thumb follows a jump and still receives a drag', (
    tester,
  ) async {
    final controller = ScrollController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SmoothCustomScrollView(
            controller: controller,
            slivers: const [SliverToBoxAdapter(child: SizedBox(height: 3600))],
          ),
        ),
      ),
    );
    controller.jumpTo(700);
    await tester.pumpAndSettle();
    final thumb = find.byIcon(Icons.arrow_drop_down);
    final first = tester.getCenter(thumb);
    controller.jumpTo(1200);
    await tester.pump();
    final second = tester.getCenter(thumb);
    expect(second.dy, greaterThan(first.dy));
    await tester.dragFrom(second, const Offset(0, 80));
    expect(controller.offset, greaterThan(1200));
    await tester.pumpWidget(const SizedBox());
  }, variant: platforms);
}
