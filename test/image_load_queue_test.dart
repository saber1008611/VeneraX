import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/network/image_load_queue.dart';

void main() {
  final held = <Slot>[];

  tearDown(() {
    // Drain whatever the test left behind so every test starts from zero.
    for (final slot in held) {
      ImageLoadQueue.cancel(slot);
    }
    held.clear();
  });

  Future<Slot> take([int priority = ImageLoadQueue.page]) async {
    final slot = ImageLoadQueue.request(priority);
    await slot.ready;
    held.add(slot);
    return slot;
  }

  test('foreground bypasses blocked preloads using reserved slot', () async {
    for (
      var i = 0;
      i < ImageLoadQueue.maxConcurrent - ImageLoadQueue.pageReserved;
      i++
    ) {
      await take(ImageLoadQueue.preload);
    }
    final waiting = ImageLoadQueue.request(ImageLoadQueue.preload);
    held.add(waiting);
    expect(ImageLoadQueue.pending, 1);
    final visible = ImageLoadQueue.request();
    held.add(visible);
    expect(ImageLoadQueue.runningPage, 1);
    expect(ImageLoadQueue.pendingPage, 0);
    ImageLoadQueue.promote(held.first);
    expect(ImageLoadQueue.runningPage, 2);
    ImageLoadQueue.cancel(visible);
    await waiting.ready;
    expect(ImageLoadQueue.pending, 0);
  });

  test(
    'promoting the page already in the queue does not need another slot',
    () async {
      for (
        var i = 0;
        i < ImageLoadQueue.maxConcurrent - ImageLoadQueue.pageReserved;
        i++
      ) {
        await take(ImageLoadQueue.preload);
      }
      final slot = ImageLoadQueue.request(ImageLoadQueue.preload);
      held.add(slot);
      ImageLoadQueue.promote(slot);
      ImageLoadQueue.promote(slot);
      expect(ImageLoadQueue.pending, 0);
      expect(ImageLoadQueue.runningPage, 1);
      ImageLoadQueue.cancel(slot);
      ImageLoadQueue.promote(slot);
      expect(ImageLoadQueue.runningPage, 0);
    },
  );

  test('caps how many page downloads run at once', () async {
    for (var i = 0; i < ImageLoadQueue.maxConcurrent; i++) {
      await take();
    }
    expect(ImageLoadQueue.running, ImageLoadQueue.maxConcurrent);

    var started = false;
    final pending = ImageLoadQueue.request();
    unawaited(pending.ready.then((_) => started = true));
    await Future<void>.delayed(Duration.zero);
    expect(started, isFalse);
    expect(ImageLoadQueue.pending, 1);

    ImageLoadQueue.cancel(held.removeLast());
    await pending.ready;
    expect(started, isTrue);
    // The slot was handed over, not freed and taken again.
    expect(ImageLoadQueue.running, ImageLoadQueue.maxConcurrent);
    expect(ImageLoadQueue.pending, 0);
    held.add(pending);
  });

  test('a page on screen goes before a preload', () async {
    for (var i = 0; i < ImageLoadQueue.maxConcurrent; i++) {
      await take();
    }

    final order = <String>[];
    final preload = ImageLoadQueue.request(ImageLoadQueue.preload);
    unawaited(preload.ready.then((_) => order.add('preload')));
    final page = ImageLoadQueue.request(ImageLoadQueue.page);
    unawaited(page.ready.then((_) => order.add('page')));
    expect(ImageLoadQueue.pending, 2);

    ImageLoadQueue.cancel(held.removeLast());
    await page.ready;
    ImageLoadQueue.cancel(held.removeLast());
    await preload.ready;
    expect(order, ['page', 'preload']);
    held
      ..add(page)
      ..add(preload);
  });

  test('releasing without waiters frees a slot', () async {
    await take();
    expect(ImageLoadQueue.running, 1);
    ImageLoadQueue.cancel(held.removeLast());
    expect(ImageLoadQueue.running, 0);
    expect(ImageLoadQueue.pending, 0);
  });

  test('an abandoned request does not hold a slot forever', () async {
    for (var i = 0; i < ImageLoadQueue.maxConcurrent; i++) {
      await take();
    }
    expect(ImageLoadQueue.running, ImageLoadQueue.maxConcurrent);

    // A load abandoned while it waits for a slot. This used to leave a waiter
    // behind that was later granted a slot nobody released, which is how every
    // page ended up spinning forever.
    final abandoned = ImageLoadQueue.request();
    expect(ImageLoadQueue.pending, 1);
    ImageLoadQueue.cancel(abandoned);
    expect(ImageLoadQueue.pending, 0);
    await expectLater(abandoned.ready, throwsA(isA<ImageLoadCancelled>()));

    for (final slot in List<Slot>.from(held)) {
      ImageLoadQueue.cancel(slot);
    }
    held.clear();
    expect(ImageLoadQueue.running, 0);

    // The queue still works afterwards.
    await take();
    expect(ImageLoadQueue.running, 1);
  });
}
