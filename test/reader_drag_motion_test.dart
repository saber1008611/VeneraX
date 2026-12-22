import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show RenderSliverMultiBoxAdaptor, ScrollCacheExtent;
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/pages/reader/reader.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/pages/reader/reader_drag_motion.dart';

class _DelayedPage extends ImageProvider<_DelayedPage> {
  final bytesReady = Completer<ImageInfo>();

  @override
  Future<_DelayedPage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    _DelayedPage key,
    ImageDecoderCallback decode,
  ) => OneFrameImageStreamCompleter(bytesReady.future);
}

void main() {
  testWidgets('enhancement arrival and eviction preserve the moving scan', (
    tester,
  ) async {
    final moving = ValueNotifier(true);
    addTearDown(moving.dispose);
    final scan = StatefulBuilder(
      builder: (_, _) => const SizedBox(width: 300, height: 450),
    );
    late VoidCallback ready;
    Widget page(int? revision) => Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: ReaderPageLayers(
          page: 1,
          base: scan,
          sharpKind: revision == null ? null : ReaderSharpLayerKind.bitmap,
          initiallyReady: false,
          sharpIdentity: revision,
          sharpBuilder: (callback) {
            ready = callback;
            return const SizedBox.expand();
          },
          deferWhile: () => moving.value ? moving : null,
          snapWhen: () => true,
        ),
      ),
    );
    final raw = find.byWidget(scan);
    double opacity() =>
        tester.widget<AnimatedOpacity>(find.byType(AnimatedOpacity)).opacity;
    await tester.pumpWidget(page(null));
    final original = tester.state(raw);
    await tester.pumpWidget(page(1));
    expect(tester.state(raw), same(original));
    final obsolete = ready;
    ready();
    await tester.pump();
    expect(opacity(), 1);
    await tester.pumpWidget(page(null));
    expect(tester.state(raw), same(original));
    moving.value = false;
    await tester.pumpWidget(page(2));
    obsolete();
    await tester.pump();
    expect(opacity(), 1);
    ready();
    await tester.pump();
    expect(opacity(), 0);
    await tester.pumpWidget(page(null));
    expect(opacity(), 1);
    expect(tester.state(raw), same(original));
    expect(tester.getSize(raw), const Size(300, 450));
    moving.value = true;
    await tester.pumpWidget(page(3));
    ready();
    await tester.pump();
    expect(opacity(), 1);
    moving.value = false;
    await tester.pump();
    expect(opacity(), 0);
  });

  test('a five-frame pause cannot turn steady input into a double step', () {
    final motion = ReaderDragMotion();
    var travel = 0.0;
    for (var i = 0; i < 35; i++) {
      motion.add(i == 8 ? 50 : 10);
      final step = motion.advance(144, elapsedFrames: i == 8 ? 5 : 1);
      travel += step;
      if (i >= 4) expect(step, inInclusiveRange(9.99, 12.51));
    }
    expect(travel + motion.remaining, closeTo(390, 1e-8));
    motion.reset();
    expect(motion.pending, isFalse);
  });

  test('reversing after a stall cannot surge in the old direction', () {
    for (final hz in [60.0, 90.0, 120.0, 144.0]) {
      for (final sign in [-1.0, 1.0]) {
        final motion = ReaderDragMotion();
        var input = 0.0;
        var travel = 0.0;
        for (var i = 0; i < 28; i++) {
          final delta =
              sign *
              (i < 8
                  ? 10
                  : i == 8
                  ? 50
                  : i < 23
                  ? -10
                  : 0);
          motion.add(delta);
          input += delta;
          final step = motion.advance(hz, elapsedFrames: i == 8 ? 5 : 1);
          travel += step;
          expect(travel + motion.remaining, closeTo(input, 1e-8));
          expect(step.abs(), lessThanOrEqualTo(11));
          if (i >= 14 && i < 23) expect(step * sign, closeTo(-10, 1e-8));
        }
        expect(motion.pending, isFalse);
      }
    }
  });

  test('steady long tablet drag absorbs uneven pointer batches', () {
    // 210 ms swipe at 144 Hz. Two delayed pointer batches arrived on
    // normal display ticks. The old picture moved 53, 40, 41, 49, 55.
    const batches = [
      8.54,
      47.53,
      54.32,
      40.74,
      47.53,
      47.53,
      47.53,
      47.53,
      47.53,
      47.53,
      47.53,
      47.53,
      47.53,
      47.53,
      40.74,
      54.32,
      40.74,
      27.16,
      67.90,
      47.53,
      13.58,
      74.68,
      61.11,
      33.95,
      54.32,
      6.79,
      88.26,
      47.53,
      47.53,
      47.53,
    ];
    for (final sign in [-1.0, 1.0]) {
      final motion = ReaderDragMotion();
      var total = 0.0;
      var previous = 0.0;
      for (var i = 0; i < batches.length; i++) {
        motion.add(batches[i] * sign);
        final step = motion.advance(144);
        if (i >= 6) {
          expect((step - previous).abs(), lessThan(5));
          expect(step * sign, inInclusiveRange(41, 54));
        }
        total += step;
        previous = step;
      }
      for (var i = 0; i < 3; i++) {
        final step = motion.advance(144);
        expect(step * sign, greaterThanOrEqualTo(0));
        total += step;
      }
      expect(motion.pending, isFalse);
      expect(total, closeTo(sign * batches.reduce((a, b) => a + b), 1e-8));
    }
  });

  test('no late burst if a long batch is followed by an empty tick', () {
    final motion = ReaderDragMotion();
    var sum = 0.0;
    for (var i = 0; i < 24; i++) {
      motion.add(
        i == 8
            ? 50
            : i == 9
            ? 0
            : 10,
      );
      final step = motion.advance(144, elapsedFrames: i == 8 ? 5 : 1);
      sum += step;
      if (i >= 4) expect(step, inInclusiveRange(9.99, 11.51));
    }
    expect(sum + motion.remaining, closeTo(270, 1e-8));
  });

  test(
    '144 Hz tablet trace with successive late ticks stays even up to lift',
    () {
      // Measured 185 ms reverse swipe. The last 71.63 batch slipped below
      // the old 2 * queued displacement threshold and produced a 59.35 step.
      const batches = [
        39.74,
        33.06,
        27.55,
        49.59,
        33.06,
        44.08,
        38.57,
        38.57,
        38.57,
        33.06,
        38.57,
        33.06,
        44.08,
        38.57,
        71.63,
        82.65,
        38.57,
        38.57,
        38.57,
        71.63,
        44.08,
        38.57,
        38.57,
      ];
      for (final sign in [-1, 1]) {
        final motion = ReaderDragMotion();
        var input = 0.0;
        var travel = 0.0;
        for (var i = 0; i < batches.length; i++) {
          final delta = sign * batches[i];
          motion.add(delta);
          input += delta;
          final late = i == 14 || i == 15 || i == 19;
          final step = motion.advance(144, elapsedFrames: late ? 2 : 1);
          if (i >= 5) expect(step.abs(), inInclusiveRange(34, 45));
          travel += step;
          expect(travel + motion.remaining, closeTo(input, 1e-8));
        }
      }
    },
  );

  for (final hz in [60.0, 90.0, 120.0, 144.0]) {
    test('drag distance survives batching and reversals at $hz Hz', () {
      final motion = ReaderDragMotion();
      var distance = 0.0;
      var input = 0.0;
      for (final d in [-22.5, -12.0, 0.0, 5.0, 8.0, -6.2]) {
        motion.add(d / 2);
        motion.add(d / 2);
        input += d;
        distance += motion.advance(hz);
        expect(distance + motion.remaining, closeTo(input, 1e-8));
      }
      for (var i = 0; i < 3; i++) {
        distance += motion.advance(hz);
      }
      expect(motion.pending, isFalse);
      expect(distance, closeTo(input, 1e-8));
    });
  }
  for (final period in [2, 3]) {
    test('144 Hz steady drag batched every $period frames', () {
      final motion = ReaderDragMotion();
      for (var frame = 0; frame < 50; frame++) {
        if (frame % period == 0) motion.add(12.0 * period);
        final step = motion.advance(144);
        if (frame >= 3) expect(step, closeTo(12, 1e-8));
      }
    });
  }

  Future<ReaderScrollController> mount(
    WidgetTester tester, {
    double speed = 1,
  }) async {
    final controller = ReaderScrollController(
      devicePixelRatio: () => 2.3,
      refreshRate: () => 144,
      touchSpeed: () => speed,
      enabled: () => true,
      redistribute: () => true,
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        scrollBehavior: const MaterialScrollBehavior().copyWith(
          dragDevices: {PointerDeviceKind.mouse, PointerDeviceKind.touch},
        ),
        home: ListView.builder(
          controller: controller,
          physics: const BouncingScrollPhysics(),
          itemCount: 1000,
          itemExtent: 500,
          itemBuilder: (_, i) => Text('page $i'),
        ),
      ),
    );
    return controller;
  }

  const interval = Duration(microseconds: 6944);

  testWidgets(
    'dense short flicks retain distance, a held finger does not coast',
    (tester) async {
      for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.touch]) {
        for (final sign in [-1, 1]) {
          final tracker = ReaderVelocityTracker(kind);
          for (var ms = 0; ms <= 75; ms++) {
            for (var sample = 0; sample < 5; sample++) {
              tracker.addPosition(
                Duration(milliseconds: ms),
                Offset(0, sign * 2.9 * ms),
              );
            }
          }
          final estimate = tracker.getVelocityEstimate()!;
          expect(estimate.offset.dy.abs(), greaterThan(kTouchSlop));
          expect(estimate.pixelsPerSecond.dy, closeTo(sign * 2900, 5));
          await tester.pump(const Duration(milliseconds: 60));
          expect(tracker.getVelocityEstimate()!.pixelsPerSecond, Offset.zero);
        }
      }
    },
  );

  testWidgets('reading line and viewport range agree across the sliver pivot', (
    tester,
  ) async {
    final pivot = GlobalKey();
    final c = ScrollController();
    addTearDown(c.dispose);
    Widget row(BuildContext _, int i) => SizedBox(height: 100.0 + i * 10);
    await tester.pumpWidget(
      MaterialApp(
        home: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            height: 250,
            child: CustomScrollView(
              controller: c,
              center: pivot,
              slivers: [
                SliverList(
                  delegate: SliverChildBuilderDelegate(row, childCount: 8),
                ),
                SliverList(
                  key: pivot,
                  delegate: SliverChildBuilderDelegate(row, childCount: 8),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    for (final example in [
      (-350.0, 4, 6, 5),
      (-150.0, 6, 8, 7),
      (0.0, 8, 10, 9),
      (200.0, 9, 11, 10),
    ]) {
      c.jumpTo(example.$1);
      await tester.pump();
      final span = readerStripWindow(
        pivot.currentContext!.findRenderObject()!
            as RenderSliverMultiBoxAdaptor,
        anchor: 8,
        offset: c.offset,
        viewportExtent: 250,
        readingLine: 125,
      );
      expect(span, (first: example.$2, last: example.$3, focus: example.$4));
    }
  });

  for (final late in [false, true]) {
    testWidgets(
      'short flick decelerates all the way to rest (late ticks $late)',
      (tester) async {
        final c = await mount(tester);
        final drag = c.position.drag(
          DragStartDetails(kind: PointerDeviceKind.touch),
          () {},
        );
        for (var i = 0; i < 10; i++) {
          drag.update(
            DragUpdateDetails(
              globalPosition: Offset.zero,
              delta: const Offset(0, -20),
              primaryDelta: -20,
            ),
          );
          await tester.pump(interval);
        }
        drag.end(
          DragEndDetails(
            primaryVelocity: -2880,
            velocity: const Velocity(pixelsPerSecond: Offset(0, -2880)),
          ),
        );
        var previous = c.offset;
        final steps = <double>[];
        while (c.position.isScrollingNotifier.value && steps.length < 280) {
          final delayed = late && steps.length >= 138 && steps.length < 142;
          await tester.pump(delayed ? interval * 2 : interval);
          steps.add(c.offset - previous);
          previous = c.offset;
        }
        expect(c.position.isScrollingNotifier.value, isFalse);
        expect(c.offset, closeTo(200 + (2880 - 60) / 3.4, 1));
        expect(steps.last.abs(), lessThan(0.02));
        expect(steps.length, greaterThan(160));
        for (var i = steps.length - 55; i < steps.length; i++) {
          expect(steps[i], greaterThanOrEqualTo(-0.00001));
          expect(steps[i], lessThanOrEqualTo(steps[i - 1] + 0.005));
        }
        await tester.pump(const Duration(milliseconds: 400));
        expect(c.offset, previous);
      },
    );
  }

  for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
    testWidgets('touch speed scales drag and release only for touch ($kind)', (
      tester,
    ) async {
      final c = await mount(tester, speed: 2);
      final drag = c.position.drag(DragStartDetails(kind: kind), () {});
      final expected = kind == PointerDeviceKind.touch ? 20.0 : 10.0;
      for (var i = 0; i < 15; i++) {
        final before = c.offset;
        drag.update(
          DragUpdateDetails(
            globalPosition: Offset.zero,
            delta: const Offset(0, -10),
            primaryDelta: -10,
          ),
        );
        await tester.pump(interval);
        if (i > 4) expect(c.offset - before, closeTo(expected, 0.5));
      }
      final before = c.offset;
      drag.end(
        DragEndDetails(
          primaryVelocity: -1440,
          velocity: const Velocity(pixelsPerSecond: Offset(0, -1440)),
        ),
      );
      await tester.pump(interval);
      expect(c.offset - before, closeTo(expected, 0.5));
      await tester.pumpAndSettle(interval);
    });
  }

  testWidgets('partial final input does not brake and reaccelerate at lift', (
    tester,
  ) async {
    final c = await mount(tester);
    final drag = c.position.drag(
      DragStartDetails(kind: PointerDeviceKind.touch),
      () {},
    );
    for (var i = 0; i <= 20; i++) {
      final delta = i == 20 ? -0.5 : -10.0;
      drag.update(
        DragUpdateDetails(
          globalPosition: Offset.zero,
          delta: Offset(0, delta),
          primaryDelta: delta,
        ),
      );
      if (i < 20) await tester.pump(interval);
    }
    var prior = c.offset;
    drag.end(
      DragEndDetails(
        primaryVelocity: -1440,
        velocity: const Velocity(pixelsPerSecond: Offset(0, -1440)),
      ),
    );
    for (var i = 0; i < 5; i++) {
      await tester.pump(interval);
      expect(c.offset - prior, inInclusiveRange(8.8, 10.5));
      prior = c.offset;
    }
    await tester.pumpAndSettle(interval);
  });

  for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.touch]) {
    testWidgets('slow $kind drag retains fractional steps through lift', (
      tester,
    ) async {
      final c = await mount(tester);
      final drag = c.position.drag(DragStartDetails(kind: kind), () {});
      const dpr = 2.3;
      const distance = 2.5 / dpr;
      final marker = find.text('page 0');
      var y = tester.getTopLeft(marker).dy;
      for (var i = 0; i < 24; i++) {
        drag.update(
          DragUpdateDetails(
            globalPosition: Offset.zero,
            delta: const Offset(0, -distance),
            primaryDelta: -distance,
          ),
        );
        await tester.pump(interval);
        final nextY = tester.getTopLeft(marker).dy;
        if (i >= 4) expect((y - nextY) * dpr, closeTo(2.5, 0.01));
        y = nextY;
      }
      const velocity = -distance * 144;
      drag.end(
        DragEndDetails(
          primaryVelocity: velocity,
          velocity: const Velocity(pixelsPerSecond: Offset(0, velocity)),
        ),
      );
      await tester.pump(interval);
      expect((y - tester.getTopLeft(marker).dy) * dpr, closeTo(2.5, 0.01));
      await tester.pumpAndSettle(interval);
      expect(c.offset * dpr, closeTo((c.offset * dpr).round(), 0.001));
    });

    testWidgets('rendered page moves evenly during a $kind drag', (
      tester,
    ) async {
      final c = await mount(tester);
      final finger = await tester.startGesture(
        const Offset(400, 550),
        kind: kind,
      );
      await finger.moveBy(const Offset(0, -30));
      await tester.pump(interval);
      final page = find.text('page 0');
      var y = tester.getTopLeft(page).dy;
      for (var frame = 0; frame < 56; frame++) {
        if (frame.isEven) {
          await finger.moveBy(
            const Offset(0, -12),
            timeStamp: interval * (frame + 1),
          );
        }
        await tester.pump(interval);
        final nextY = tester.getTopLeft(page).dy;
        if (frame >= 5) expect(y - nextY, closeTo(6, 0.45));
        y = nextY;
      }
      expect(c.offset, greaterThan(300));
      await finger.up();
      await tester.pumpAndSettle(interval);
    });

    testWidgets('steady $kind drag keeps moving between batched updates', (
      tester,
    ) async {
      final c = await mount(tester);
      final drag = c.position.drag(DragStartDetails(kind: kind), () {});
      for (var i = 0; i < 90; i++) {
        final before = c.offset;
        if (i % 3 == 0) {
          for (var j = 0; j < 3; j++) {
            drag.update(
              DragUpdateDetails(
                globalPosition: Offset.zero,
                delta: const Offset(0, -10),
                primaryDelta: -10,
              ),
            );
          }
        }
        await tester.pump(interval);
        if (i > 3) expect(c.offset - before, closeTo(10, 0.45));
      }
      drag.end(
        DragEndDetails(
          primaryVelocity: -1440,
          velocity: const Velocity(pixelsPerSecond: Offset(0, -1440)),
        ),
      );
      await tester.pumpAndSettle(interval);
      expect(c.offset, greaterThan(900));
    });
  }

  testWidgets('a 69 ms drag gap cannot turn ten samples into one surge', (
    tester,
  ) async {
    final c = await mount(tester);
    final drag = c.position.drag(
      DragStartDetails(kind: PointerDeviceKind.touch),
      () {},
    );
    var total = 0.0;
    // Measured interval sequence on the 870. The previous code treated
    // 69385 us as 6944 us and accelerated from 12 to 42, then fell to 7.
    for (var i = 0; i < 42; i++) {
      final gap = i == 23;
      final doubled = const {13, 15, 16, 19, 20}.contains(i);
      final delta = gap
          ? 100.31
          : doubled
          ? 20.06
          : 10.03;
      total += delta;
      final before = c.offset;
      drag.update(
        DragUpdateDetails(
          globalPosition: Offset.zero,
          delta: Offset(0, -delta),
          primaryDelta: -delta,
        ),
      );
      await tester.pump(
        gap
            ? const Duration(microseconds: 69385)
            : doubled
            ? interval * 2
            : interval,
      );
      if (i >= 6) expect(c.offset - before, inInclusiveRange(8, 20));
    }
    drag.end(DragEndDetails(primaryVelocity: 0));
    await tester.pumpAndSettle(interval);
    expect(c.offset, closeTo(total, 0.25));
  });

  testWidgets('slower release estimate tapers without a one-frame brake', (
    tester,
  ) async {
    final c = await mount(tester);
    final drag = c.position.drag(
      DragStartDetails(kind: PointerDeviceKind.touch),
      () {},
    );
    // On the tablet under recording load a 950 ms drag was moving about
    // 39 physical pixels per presentation. Release immediately fell to 23.
    for (var i = 0; i < 18; i++) {
      drag.update(
        DragUpdateDetails(
          globalPosition: Offset.zero,
          delta: const Offset(0, -17),
          primaryDelta: -17,
        ),
      );
      await tester.pump(interval);
    }
    drag.end(
      DragEndDetails(
        primaryVelocity: -1440,
        velocity: const Velocity(pixelsPerSecond: Offset(0, -1440)),
      ),
    );
    var previous = 17.0;
    for (var i = 0; i < 15; i++) {
      final before = c.offset;
      await tester.pump(interval);
      final step = c.offset - before;
      expect(step, inInclusiveRange(previous * 0.86, previous + 0.5));
      previous = step;
    }
    await tester.pumpAndSettle(interval);
    // Initial cadence must not extend the release estimate's travel.
    expect(c.offset, closeTo(18 * 17 + (1440 - 60) / 3.4, 0.3));
  });

  testWidgets('touch lift consumes the last sample once without a fling', (
    tester,
  ) async {
    final c = await mount(tester);
    final drag = c.position.drag(
      DragStartDetails(kind: PointerDeviceKind.touch),
      () {},
    );
    for (var i = 0; i < 15; i++) {
      drag.update(
        DragUpdateDetails(
          globalPosition: Offset.zero,
          delta: const Offset(0, -11.3),
          primaryDelta: -11.3,
        ),
      );
      if (i < 14) await tester.pump(interval);
      if (i == 0) expect(c.offset, inInclusiveRange(1, 11.3));
    }
    drag.end(DragEndDetails(primaryVelocity: 0));
    await tester.pumpAndSettle(interval);
    expect(c.offset, closeTo(15 * 11.3, 0.25));
  });

  testWidgets('rendered page stays continuous on lift and a late fling tick', (
    tester,
  ) async {
    final c = await mount(tester);
    final drag = c.position.drag(
      DragStartDetails(kind: PointerDeviceKind.touch),
      () {},
    );
    for (var i = 0; i < 20; i++) {
      drag.update(
        DragUpdateDetails(
          globalPosition: Offset.zero,
          delta: const Offset(0, -10),
          primaryDelta: -10,
        ),
      );
      await tester.pump(interval);
    }
    final marker = find.text('page 1');
    var y = tester.getTopLeft(marker).dy;
    drag.end(
      DragEndDetails(
        primaryVelocity: -2600,
        velocity: const Velocity(pixelsPerSecond: Offset(0, -2600)),
      ),
    );
    for (var i = 0; i < 10; i++) {
      await tester.pump(i == 3 ? interval * 2 : interval);
      final next = tester.getTopLeft(marker).dy;
      expect(y - next, inInclusiveRange(8, 11.4));
      y = next;
    }
    await tester.pumpAndSettle(interval);
  });

  testWidgets(
    'a late landscape scan cannot push the next page during a fling',
    (tester) async {
      final provider = _DelayedPage();
      final c = ReaderScrollController(
        devicePixelRatio: () => 1,
        refreshRate: () => 144,
        enabled: () => true,
        redistribute: () => true,
      );
      addTearDown(c.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 200,
              child: ListView(
                controller: c,
                children: [
                  const SizedBox(height: 180),
                  ComicImage(
                    image: provider,
                    pageKey: 'late-spread',
                    width: double.infinity,
                    fit: BoxFit.contain,
                    loadingPlaceholder: const SizedBox.shrink(),
                  ),
                  const Text('following'),
                  const SizedBox(height: 3000),
                ],
              ),
            ),
          ),
        ),
      );
      final drag = c.position.drag(
        DragStartDetails(kind: PointerDeviceKind.touch),
        () {},
      );
      for (var i = 0; i < 10; i++) {
        drag.update(
          DragUpdateDetails(
            globalPosition: Offset.zero,
            delta: const Offset(0, -3),
            primaryDelta: -3,
          ),
        );
        await tester.pump(interval);
      }
      drag.end(
        DragEndDetails(
          primaryVelocity: -432,
          velocity: const Velocity(pixelsPerSecond: Offset(0, -432)),
        ),
      );
      await tester.pump(interval);
      final marker = find.text('following');
      final before = tester.getTopLeft(marker).dy + c.offset;
      final image = await tester.runAsync(
        () => createTestImage(width: 200, height: 100),
      );
      provider.bytesReady.complete(ImageInfo(image: image!));
      for (var i = 0; i < 8; i++) {
        await tester.pump(interval);
        expect(tester.getTopLeft(marker).dy + c.offset, closeTo(before, 0.01));
      }
      expect(find.byType(RawImage), findsOneWidget);
      // Touching a coasting strip starts HoldScrollActivity before the
      // recognizer has decided whether the next drag will reverse direction.
      final hold = c.position.hold(() {});
      for (var i = 0; i < 4; i++) {
        await tester.pump(interval);
        expect(tester.getTopLeft(marker).dy + c.offset, closeTo(before, 0.01));
      }
      hold.cancel();
      await tester.pumpAndSettle(interval);
      expect(tester.getSize(find.byType(ComicImage)).height, 100);
    },
  );

  testWidgets(
    'an offscreen spread is sized before entering a moving viewport',
    (tester) async {
      final provider = _DelayedPage();
      final c = ReaderScrollController(
        devicePixelRatio: () => 1,
        refreshRate: () => 144,
        enabled: () => true,
        redistribute: () => true,
      );
      addTearDown(c.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: 800,
            child: ListView(
              controller: c,
              scrollCacheExtent: const ScrollCacheExtent.pixels(1800),
              children: [
                const SizedBox(height: 80),
                const Text('visible'),
                const SizedBox(height: 860),
                ComicImage(
                  image: provider,
                  pageKey: 'offscreen-spread',
                  width: double.infinity,
                  fit: BoxFit.contain,
                  loadingPlaceholder: const SizedBox.shrink(),
                ),
                const SizedBox(height: 3000),
              ],
            ),
          ),
        ),
      );
      final drag = c.position.drag(DragStartDetails(), () {});
      drag.update(
        DragUpdateDetails(
          globalPosition: Offset.zero,
          delta: const Offset(0, -30),
          primaryDelta: -30,
        ),
      );
      for (var i = 0; i < 5; i++) {
        await tester.pump(interval);
      }
      final marker = find.text('visible');
      final before = tester.getTopLeft(marker);
      final image = await tester.runAsync(
        () => createTestImage(width: 200, height: 100),
      );
      provider.bytesReady.complete(ImageInfo(image: image!));
      await tester.pump(interval);
      await tester.pump(interval);
      expect(tester.getTopLeft(marker), before);
      final scan = find.byType(ComicImage, skipOffstage: false);
      expect(tester.getSize(scan).height, 400);
      drag.cancel();
      await tester.pumpAndSettle();
    },
  );

  for (final precise in [true, false]) {
    testWidgets('vertical drag reads the device speed once (precise=$precise)', (
      tester,
    ) async {
      final saved = appdata.settings['readerTouchSpeed'];
      addTearDown(() => appdata.settings['readerTouchSpeed'] = saved);
      final c = precise
          ? ReaderScrollController(
              devicePixelRatio: () => 2,
              refreshRate: () => 144,
              enabled: () => true,
              redistribute: () => true,
            )
          : ScrollController();
      addTearDown(c.dispose);
      await tester.pumpWidget(MaterialApp(
        scrollBehavior: const AppScrollBehavior(),
        home: ListView.builder(
          controller: c,
          itemExtent: 100,
          itemCount: 100,
          itemBuilder: (_, i) => Text('item $i'),
        ),
      ));
      Future<double> travel(double speed) async {
        c.jumpTo(500);
        appdata.settings['readerTouchSpeed'] = speed;
        final drag = await tester.startGesture(const Offset(220, 420));
        await drag.moveBy(const Offset(0, -40));
        for (var n = 0; n < 5; n++) {
          await tester.pump(interval);
        }
        final start = c.offset;
        for (var n = 0; n < 10; n++) {
          await drag.moveBy(const Offset(0, -10));
          await tester.pump(interval);
        }
        for (var n = 0; n < 5; n++) {
          await tester.pump(interval);
        }
        final distance = c.offset - start;
        await drag.up();
        await tester.pumpAndSettle();
        return distance;
      }
      expect(await travel(1), closeTo(100, .5));
      expect(await travel(1.5), closeTo(150, .5));
      expect(await travel(.5), closeTo(50, .5));
    });
  }

  testWidgets('list and reader glide the same distance after a touch release', (
    tester,
  ) async {
    final saved = appdata.settings['readerTouchSpeed'];
    addTearDown(() => appdata.settings['readerTouchSpeed'] = saved);
    Future<double> glide(ScrollController controller, double speed) async {
      appdata.settings['readerTouchSpeed'] = speed;
      await tester.pumpWidget(MaterialApp(
        scrollBehavior: const AppScrollBehavior(),
        home: ListView.builder(
          key: ObjectKey(controller),
          controller: controller,
          itemExtent: 100,
          itemCount: 100,
          itemBuilder: (_, i) => Text('item $i'),
        ),
      ));
      controller.jumpTo(500);
      final touch = await tester.startGesture(const Offset(200, 490));
      for (var n = 1; n <= 30; n++) {
        await tester.pump(interval);
        await touch.moveBy(const Offset(0, -10), timeStamp: interval * n);
      }
      await touch.up(timeStamp: interval * 30);
      await tester.pumpAndSettle(interval);
      return controller.offset - 500;
    }

    for (final speed in [.5, 1.0, 1.5]) {
      final list = ScrollController();
      final reader = ReaderScrollController(
        devicePixelRatio: () => 2,
        refreshRate: () => 144,
        enabled: () => true,
        redistribute: () => true,
      );
      addTearDown(list.dispose);
      addTearDown(reader.dispose);
      final distance = await glide(list, speed);
      expect(distance, closeTo(300 * speed + (1440 * speed - 60) / 3.4, 3));
      expect(await glide(reader, speed), closeTo(distance, 3));
    }
  });

  testWidgets('Android micro-drags respond after recognition and a hold', (
    tester,
  ) async {
    final c = await mount(tester);
    c.jumpTo(500);
    final drag = c.position.drag(
      DragStartDetails(
        kind: PointerDeviceKind.touch,
        sourceTimeStamp: Duration.zero,
      ),
      () {},
    );
    void move(double dy, int ms) {
      drag.update(
        DragUpdateDetails(
          sourceTimeStamp: Duration(milliseconds: ms),
          globalPosition: Offset.zero,
          delta: Offset(0, dy),
          primaryDelta: dy,
        ),
      );
    }
    move(-2, 10);
    await tester.pump(interval);
    expect(c.offset, greaterThan(500));
    for (var i = 0; i < 5; i++) {
      await tester.pump(interval);
    }
    expect(c.offset, closeTo(502, .01));
    move(0, 100);
    move(2, 110);
    await tester.pump(interval);
    expect(c.offset, lessThan(502));
    drag.cancel();
    await tester.pumpAndSettle();
  });

  testWidgets('fling is continuous on release and stops on a new hold', (
    tester,
  ) async {
    final c = await mount(tester);
    final drag = c.position.drag(
      DragStartDetails(kind: PointerDeviceKind.touch),
      () {},
    );
    for (var i = 0; i < 20; i++) {
      drag.update(
        DragUpdateDetails(
          globalPosition: Offset.zero,
          delta: const Offset(0, -10),
          primaryDelta: -10,
        ),
      );
      await tester.pump(interval);
    }
    var prior = c.offset;
    drag.end(
      DragEndDetails(
        primaryVelocity: -1440,
        velocity: const Velocity(pixelsPerSecond: Offset(0, -1440)),
      ),
    );
    for (var i = 0; i < 6; i++) {
      await tester.pump(interval);
      expect(c.offset - prior, inInclusiveRange(8, 11));
      prior = c.offset;
    }
    final hold = c.position.hold(() {});
    await tester.pump(interval);
    expect(c.offset, prior);
    hold.cancel();
    await tester.pumpAndSettle();
  });
}
