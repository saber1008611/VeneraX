import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/network/image_load_queue.dart';

void main() {
  tearDown(() {
    // Drain whatever the test left behind so every test starts from zero.
    while (ImageLoadQueue.running > 0) {
      ImageLoadQueue.release();
    }
  });

  test('caps how many page downloads run at once', () async {
    for (var i = 0; i < ImageLoadQueue.maxConcurrent; i++) {
      await ImageLoadQueue.acquire();
    }
    expect(ImageLoadQueue.running, ImageLoadQueue.maxConcurrent);

    var started = false;
    final pending = ImageLoadQueue.acquire().then((_) => started = true);
    await Future<void>.delayed(Duration.zero);
    expect(started, isFalse);
    expect(ImageLoadQueue.pending, 1);

    ImageLoadQueue.release();
    await pending;
    expect(started, isTrue);
    // The slot was handed over, not freed and taken again.
    expect(ImageLoadQueue.running, ImageLoadQueue.maxConcurrent);
    expect(ImageLoadQueue.pending, 0);
  });

  test('a page on screen goes before a preload', () async {
    for (var i = 0; i < ImageLoadQueue.maxConcurrent; i++) {
      await ImageLoadQueue.acquire();
    }

    final order = <String>[];
    final preload = ImageLoadQueue.acquire(
      ImageLoadQueue.preload,
    ).then((_) => order.add('preload'));
    final page = ImageLoadQueue.acquire(ImageLoadQueue.page).then(
      (_) => order.add('page'),
    );
    expect(ImageLoadQueue.pending, 2);

    ImageLoadQueue.release();
    await page;
    expect(order, ['page']);

    ImageLoadQueue.release();
    await preload;
    expect(order, ['page', 'preload']);
  });

  test('releasing without waiters frees a slot', () async {
    await ImageLoadQueue.acquire();
    expect(ImageLoadQueue.running, 1);
    ImageLoadQueue.release();
    expect(ImageLoadQueue.running, 0);
    expect(ImageLoadQueue.pending, 0);
  });
}
