import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/pages/reader/reader.dart';
import 'package:venera/pages/reader/reader_drag_motion.dart';

void main() {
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
