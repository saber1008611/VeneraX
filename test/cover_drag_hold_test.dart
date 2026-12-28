import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/pages/reader/reader.dart';
import 'package:venera/pages/reader/reader_drag_motion.dart';

void main() {
  for (final periods in [
    [1],
    [2],
    [3],
    [2, 3, 2, 2],
  ]) {
    test('moving batches at $periods ticks retain reader smoothing', () {
      final original = ReaderDragMotion();
      final held = ReaderDragMotion();
      for (var i = 0; i < 24; i++) {
        final period = periods[i % periods.length];
        original.add(6.0 * period);
        held.add(6.0 * period);
        for (var tick = 0; tick < period; tick++) {
          final step = held.advanceHeld(144);
          expect(step, original.advance(144));
          expect(step, greaterThan(0));
        }
      }
    });
  }

  test('an isolated missing touch batch keeps moving without extra travel', () {
    final held = ReaderDragMotion();
    var travel = 0.0;
    for (var i = 0; i < 60; i++) {
      if (i % 16 != 14) held.add(i % 16 == 15 ? 12 : 6);
      final step = held.advanceHeld(144);
      expect(step, greaterThan(0));
      travel += step;
    }
    expect(travel + held.remaining, closeTo(360, .001));
  });

  test('a long frame cannot leave a backlog after a held stop', () {
    final original = ReaderDragMotion();
    final held = ReaderDragMotion();
    for (var i = 0; i < 12; i++) {
      final frames = i == 11 ? 8.0 : 1.0;
      original.add(frames * 8);
      held.add(frames * 8);
      expect(
        held.advanceHeld(144, elapsedFrames: frames),
        original.advance(144, elapsedFrames: frames),
      );
    }
    expect(original.remaining, greaterThan(40));
    expect(held.advanceHeld(144), inInclusiveRange(0, 3));
    for (var i = 0; i < 12; i++) {
      expect(held.advanceHeld(144), 0);
    }
    expect(held.pending, isFalse);
    held.add(-6);
    expect(held.advanceHeld(144), -1);
  });

  test('one late row during a dense drag does not teach a sparse cadence', () {
    final motion = ReaderDragMotion();
    for (var i = 0; i < 12; i++) {
      motion.add(14);
      motion.advanceHeld(144);
    }
    // A lost frame, then a delayed batch. A finger still down must not
    // drain the queued travel after the last movement.
    expect(motion.advanceHeld(144, elapsedFrames: 3), 0);
    expect(motion.pending, isTrue);
    motion.add(56);
    expect(motion.advanceHeld(144, elapsedFrames: 4), greaterThan(0));
    expect(motion.remaining, greaterThan(30));
    for (var i = 0; i < 6; i++) {
      expect(motion.advanceHeld(144), 0);
    }
    expect(motion.pending, isFalse);
    motion.add(-6);
    expect(motion.advanceHeld(144), -1);
  });

  test('an isolated gap and a large first batch cannot coast on hold', () {
    final motion = ReaderDragMotion();
    for (final count in [1, 3, 10]) {
      for (var i = 0; i < count; i++) {
        motion.add(36);
        motion.advanceHeld(144);
      }
      motion.advanceHeld(144);
      motion.add(30);
      motion.advanceHeld(144);
      var tail = 0.0;
      for (var i = 0; i < 4; i++) {
        tail += motion.advanceHeld(144).abs();
      }
      expect(tail, lessThanOrEqualTo(2.5));
      expect(motion.pending, isFalse);
    }
  });

  test('reversing while stopped and slow individual adjustments', () {
    final held = ReaderDragMotion();
    for (var i = 0; i < 10; i++) {
      held.add(12);
      held.advanceHeld(144);
    }
    expect(held.advanceHeld(144), inInclusiveRange(0, 3));
    held.add(-3);
    expect(held.advanceHeld(144), lessThan(0));
    held.reset();
    held.add(.3);
    var distance = 0.0;
    for (var i = 0; i < 4; i++) {
      distance += held.advanceHeld(144);
    }
    expect(distance, closeTo(.3, .0001));
  });

  for (final hz in [60, 90, 120, 144]) {
    testWidgets('Android held list at $hz Hz brakes before release', (
      tester,
    ) async {
      // Make the physical-pixel threshold used by Android scroll physics
      // explicit, independent of the test binding's default device ratio.
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(400, 800);
      addTearDown(tester.view.reset);
      final c = ReaderScrollController(
        devicePixelRatio: () => 2,
        refreshRate: () => hz.toDouble(),
        touchSpeed: () => 1.8,
        enabled: () => true,
        redistribute: () => true,
        brakeOnHold: true,
      );
      addTearDown(c.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: ListView.builder(
            controller: c,
            itemCount: 100,
            itemExtent: 180,
            itemBuilder: (_, i) => Text('cover $i'),
          ),
        ),
      );
      final interval = Duration(microseconds: (1000000 / hz).round());
      final drag = c.position.drag(
        DragStartDetails(kind: PointerDeviceKind.touch),
        () {},
      );
      for (var i = 0; i < 15; i++) {
        drag.update(
          DragUpdateDetails(
            globalPosition: Offset.zero,
            delta: const Offset(0, -14),
            primaryDelta: -14,
          ),
        );
        await tester.pump(interval);
        if (i == 0) expect(c.offset, inExclusiveRange(0, 25.2));
      }
      final context = tester.element(find.byType(ListView));
      expect(c.position.recommendDeferredLoading(context), isTrue);
      final lastInput = c.offset;
      await tester.pump(interval);
      final atStop = c.offset;
      expect(atStop - lastInput, inInclusiveRange(0, hz >= 110 ? 3.0 : 0.0));
      for (var i = 0; i < 12; i++) {
        await tester.pump(interval);
        expect(c.offset, atStop);
        expect(c.position.recommendDeferredLoading(context), isFalse);
      }
      drag.end(DragEndDetails(primaryVelocity: 0));
      await tester.pumpAndSettle(interval);
      expect(c.offset, closeTo(atStop, .26));

      // End a second stroke inside the grace period, before the ticker
      // would have cleared its backlog. No pending travel on zero-speed up.
      final second = c.position.drag(
        DragStartDetails(kind: PointerDeviceKind.touch),
        () {},
      );
      for (var i = 0; i < 7; i++) {
        second.update(
          DragUpdateDetails(
            globalPosition: Offset.zero,
            delta: const Offset(0, -17),
            primaryDelta: -17,
          ),
        );
        await tester.pump(interval);
      }
      await tester.pump(interval);
      final atLift = c.offset;
      second.end(DragEndDetails(primaryVelocity: 0));
      await tester.pumpAndSettle(interval);
      expect(c.offset, closeTo(atLift, .26));
    });
  }
}
