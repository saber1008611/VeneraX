import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/pages/reader/reader.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    final temp = await Directory.systemTemp.createTemp('scroll-smoothing-');
    App.dataPath = temp.path;
    App.cachePath = (await Directory('${temp.path}/cache').create()).path;
    await appdata.init();
  });

  testWidgets('Android edge drag reversal leaves both edges immediately', (t) async {
    final prev = debugDefaultTargetPlatformOverride;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      final controller = ReaderScrollController(
        devicePixelRatio: () => 2.325,
        refreshRate: () => 144,
        touchSpeed: () => 1.0,
        enabled: () => true,
        redistribute: () => true,
        brakeOnHold: true,
      );
      addTearDown(controller.dispose);

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 400,
              child: ListView.builder(
                controller: controller,
                physics: const ClampingScrollPhysics(),
                itemExtent: 100,
                itemCount: 30,
                itemBuilder: (_, i) => Text('row $i'),
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();

      // Pull past the top edge repeatedly, then immediately reverse.
      final top = controller.position.minScrollExtent;
      final gestureTop = await t.startGesture(const Offset(200, 200));
      for (var i = 0; i < 8; i++) {
        await gestureTop.moveBy(const Offset(0, 20));
        await t.pump(const Duration(milliseconds: 7));
      }
      expect(controller.position.pixels, top);
      for (var i = 0; i < 3; i++) {
        await gestureTop.moveBy(const Offset(0, -16));
        await t.pump(const Duration(milliseconds: 7));
      }
      expect(controller.position.pixels, greaterThan(top));
      await gestureTop.up();
      await t.pumpAndSettle();

      // Jump to the bottom edge, pull past it repeatedly, then reverse.
      final bottom = controller.position.maxScrollExtent;
      controller.jumpTo(bottom);
      await t.pump();
      final gestureBottom = await t.startGesture(const Offset(200, 200));
      for (var i = 0; i < 8; i++) {
        await gestureBottom.moveBy(const Offset(0, -20));
        await t.pump(const Duration(milliseconds: 7));
      }
      expect(controller.position.pixels, bottom);
      for (var i = 0; i < 3; i++) {
        await gestureBottom.moveBy(const Offset(0, 16));
        await t.pump(const Duration(milliseconds: 7));
      }
      expect(controller.position.pixels, lessThan(bottom));
      await gestureBottom.up();
      await t.pumpAndSettle();
    } finally {
      debugDefaultTargetPlatformOverride = prev;
    }
  });

  testWidgets('Windows SmoothCustomScrollView uses unified wheel physics without blocking pointers', (t) async {
    final prev = debugDefaultTargetPlatformOverride;
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      appdata.settings['readerScrollSpeed'] = 1.0;
      addTearDown(() => appdata.settings['readerScrollSpeed'] = 1.0);

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 400,
              child: SmoothCustomScrollView(
                scrollbar: false,
                slivers: [
                  SliverFixedExtentList.builder(
                    itemExtent: 80,
                    itemCount: 40,
                    itemBuilder: (_, i) => Text('item $i'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();

      final scrollable = t.state<ScrollableState>(find.byType(Scrollable));
      final pos = scrollable.position;
      expect(pos.pixels, 0);

      Future<void> wheel(double dy) async {
        final event = PointerScrollEvent(
          position: const Offset(200, 200),
          scrollDelta: Offset(0, dy),
          kind: PointerDeviceKind.mouse,
        );
        t.binding.handlePointerEvent(event);
        await t.pump(const Duration(milliseconds: 16));
      }

      // Small precision trackpad delta applies immediately 1:1.
      await wheel(4);
      expect(pos.pixels, closeTo(4, 0.5));

      // Larger wheel delta launches non-blocking own wheel fling.
      await wheel(100);
      await t.pump(const Duration(milliseconds: 16));
      expect(pos.activity?.shouldIgnorePointer, isFalse);
      final afterFirst = pos.pixels;
      expect(afterFirst, greaterThan(4));

      // Co-directional wheel accumulates speed and travels further.
      await wheel(100);
      await t.pump(const Duration(milliseconds: 16));
      final afterSecond = pos.pixels;
      expect(afterSecond, greaterThan(afterFirst));

      // Reversing wheel turns around promptly.
      final beforeReverse = pos.pixels;
      await wheel(-120);
      await t.pump(const Duration(milliseconds: 16));
      await t.pump(const Duration(milliseconds: 16));
      await t.pump(const Duration(milliseconds: 16));
      expect(pos.pixels, lessThan(beforeReverse));

      // Settle completely.
      for (var i = 0; i < 60; i++) {
        await t.pump(const Duration(milliseconds: 16));
      }

      // Respects existing readerScrollSpeed setting.
      pos.jumpTo(0);
      await t.pump();
      await wheel(80);
      for (var i = 0; i < 60; i++) {
        await t.pump(const Duration(milliseconds: 16));
      }
      final dist1x = pos.pixels;

      appdata.settings['readerScrollSpeed'] = 2.0;
      pos.jumpTo(0);
      await t.pump();
      await wheel(80);
      for (var i = 0; i < 60; i++) {
        await t.pump(const Duration(milliseconds: 16));
      }
      final dist2x = pos.pixels;
      expect(dist1x, closeTo(80, 2));
      expect(dist2x, closeTo(160, 2));
    } finally {
      debugDefaultTargetPlatformOverride = prev;
    }
  });

  testWidgets('SliverGridViewWithFixedItemHeight does not rebuild items on scroll', (t) async {
    final builds = <int, int>{};
    final controller = ScrollController();
    addTearDown(controller.dispose);

    Widget buildApp(double width) => MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: width,
          height: 400,
          child: CustomScrollView(
            controller: controller,
            slivers: [
              SliverGridViewWithFixedItemHeight(
                maxCrossAxisExtent: 200,
                itemHeight: 80,
                delegate: SliverChildBuilderDelegate(
                  (context, index) {
                    builds[index] = (builds[index] ?? 0) + 1;
                    return Text('cell $index');
                  },
                  childCount: 40,
                ),
              ),
            ],
          ),
        ),
      ),
    );

    await t.pumpWidget(buildApp(600));
    await t.pumpAndSettle();
    expect(builds[0], 1);

    for (var i = 1; i <= 12; i++) {
      controller.jumpTo(i * 2.0);
      await t.pump();
    }
    expect(builds[0], 1);

    // Confirm probe works: changing parent width triggers a rebuild.
    await t.pumpWidget(buildApp(380));
    await t.pump();
    expect(builds[0], greaterThan(1));
  });

  testWidgets('60 Hz wheel spring settles crisply and adapts when refreshRate misreports', (t) async {
    Future<({List<double> steps, double finalPixels, int frames})> runWheel({
      required double reportedHz,
    }) async {
      final controller = ReaderScrollController(
        devicePixelRatio: () => 2.0,
        refreshRate: () => reportedHz,
        wheelSpeed: () => 3.0,
        enabled: () => true,
        redistribute: () => true,
      );
      addTearDown(controller.dispose);

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 400,
              child: ListView.builder(
                key: ValueKey(reportedHz),
                controller: controller,
                physics: const ClampingScrollPhysics(),
                itemExtent: 80,
                itemCount: 40,
                itemBuilder: (_, i) => Text('row $i'),
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();

      final pos = controller.position;
      expect(pos.pixels, 0);

      pos.pointerScroll(100);
      final steps = <double>[];
      var prev = pos.pixels;
      for (var i = 0; i < 40; i++) {
        await t.pump(const Duration(microseconds: 16667));
        final delta = pos.pixels - prev;
        prev = pos.pixels;
        if (delta != 0 || steps.isNotEmpty) {
          steps.add(delta);
        }
        if (pos.activity is IdleScrollActivity) {
          break;
        }
      }
      return (steps: steps, finalPixels: pos.pixels, frames: steps.length);
    }

    final native60 = await runWheel(reportedHz: 60.0);
    expect(native60.finalPixels, closeTo(300, 1.0));
    expect(native60.frames, lessThanOrEqualTo(22));
    expect(
      (native60.finalPixels * 2.0 - (native60.finalPixels * 2.0).round()).abs(),
      lessThan(1e-6),
    );

    var peakIndex = 0;
    for (var i = 1; i < native60.steps.length; i++) {
      if (native60.steps[i] > native60.steps[peakIndex]) {
        peakIndex = i;
      }
    }
    for (var i = peakIndex + 1; i < native60.steps.length - 1; i++) {
      expect(
        native60.steps[i],
        lessThanOrEqualTo(native60.steps[i - 1] + 1e-6),
        reason: 'non-monotonic wheel tail at frame $i: ${native60.steps}',
      );
    }

    final misreported144 = await runWheel(reportedHz: 144.0);
    expect(misreported144.finalPixels, closeTo(300, 1.0));
    expect(misreported144.frames, lessThanOrEqualTo(24));
  });
}
