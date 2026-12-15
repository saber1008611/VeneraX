import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/cache_manager.dart';
import 'package:venera/network/images.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a cached remote page completes without reopening its source', () async {
    final dir = await Directory.systemTemp.createTemp('reader-hit-');
    App.cachePath = App.dataPath = dir.path;
    final cache = CacheManager();
    addTearDown(() async {
      await cache.close();
      CacheManager.instance = null;
      await dir.delete(recursive: true);
    });
    const page = 'remote-zip:example';
    const source = 'unregistered-remote-source';
    final key = ImageDownloader.imageCacheKey(page, source, 'comic', 'chapter');
    final bytes = [0xff, 0xd8, 0xff, 0xd9];
    await cache.writeCache(key, bytes);
    // Drain the whole shared stream. Stopping after the first event masks
    // any unwanted second load performed by the underlying producer.
    final events = await ImageDownloader.loadComicImage(
      page,
      source,
      'comic',
      'chapter',
    ).toList();
    expect(events.single.imageBytes, bytes);
  });
}
