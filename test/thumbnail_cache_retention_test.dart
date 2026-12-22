import 'dart:async';
import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/cache_manager.dart';
import 'package:venera/foundation/image_provider/cloud_grid_cover.dart';
import 'package:venera/foundation/image_provider/avif_fallback.dart';
import 'package:venera/foundation/image_provider/cached_image.dart';
import 'package:venera/foundation/sqlite_connection.dart';
import 'package:venera/network/images.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late CacheManager manager;
  const url = 'https://example.invalid/cover.jpg';
  final key = ImageDownloader.thumbnailCacheKey(url, null, 'comic');

  int expires(String cacheKey) {
    final db = sqlite3.open('${root.path}/cache.db');
    try {
      return db.select('SELECT expires FROM cache WHERE key = ?', [
            cacheKey,
          ]).single['expires']
          as int;
    } finally {
      db.dispose();
    }
  }

  setUp(() async {
    root = Directory.systemTemp.createTempSync('thumbnail-retention-');
    App.dataPath = root.path;
    App.cachePath = root.path;
    appdata.settings[CacheManager.directorySetting] = '';
    await CacheManager.instance?.close();
    CacheManager.instance = null;
    manager = CacheManager();
    await manager.ready;
  });

  tearDown(() async {
    await manager.ready;
    PaintingBinding.instance.imageCache.clear();
    AvifFallbackRegistry.instance.clear();
    DatabaseGateway.instance.closeManaged('${root.path}/cache.db');
    await CacheManager.instance?.close();
    CacheManager.instance = null;
    root.deleteSync(recursive: true);
  });

  Future<void> restart() async {
    await manager.close();
    CacheManager.instance = null;
    manager = CacheManager();
    await manager.ready;
  }

  test(
    'covers survive restart without an expiration date or network',
    () async {
      await manager.writeCache(key, [1, 2, 3], -1);
      await restart();
      final events = await ImageDownloader.loadThumbnail(
        url,
        null,
        'comic',
      ).toList().timeout(const Duration(seconds: 5));
      expect(events.single.imageBytes, [1, 2, 3]);
      expect(manager.currentSize, 0);
      expect(await manager.coverSize(), 3);
      await manager.writeCache('page', [4]);
      final now = DateTime.now();
      expect(
        expires('page'),
        greaterThan(now.add(const Duration(days: 6)).millisecondsSinceEpoch),
      );
      expect(
        expires('page'),
        lessThan(now.add(const Duration(days: 8)).millisecondsSinceEpoch),
      );
    },
  );

  test(
    'page expiry, limit and clear cannot evict originals or prepared thumbnails',
    () async {
      final small = CloudGridCover.smallKey(key);
      await manager.writeCache('expired', [1], -1);
      expect(await manager.findCache('expired'), isNull);
      await manager.writeCache(key, [1, 2, 3]);
      await manager.writeCache(small, [8, 9]);
      await manager.writeCache('page', [4]);
      expect(manager.currentSize, 1);
      manager.setLimitSize(0);
      await manager.checkCache();
      expect(await manager.findCache('page'), isNull);
      await manager.clear();
      await restart();
      expect(await manager.coverSize(), 5);
      expect((await manager.findCache(key))!.readAsBytesSync(), [1, 2, 3]);
      expect(await CloudGridCover.load(url, null, 'comic'), [8, 9]);
      expect(manager.currentSize, 0);
      await manager.writeCache('page', [5, 6]);
      await manager.clearCovers();
      await restart();
      expect(await manager.findCache(key), isNull);
      expect(await manager.findCache(small), isNull);
      expect(await manager.coverSize(), 0);
      expect(manager.currentSize, 2);
      expect((await manager.findCache('page'))!.readAsBytesSync(), [5, 6]);
    },
  );

  test('a cached cloud original bypasses a blocked remote queue', () async {
    const source = 'remote_library_test';
    const cover = 'webdav-cover:YWJj';
    final original = ImageDownloader.thumbnailCacheKey(cover, source, 'book');
    await manager.writeCache(original, [5, 6, 7]);
    await restart();
    final release = Completer<void>();
    final queue = CloudGridCover.queue;
    final remote = Future.wait([
      for (var i = 0; i < CoverQueue.parallelism; i++)
        queue.run(() => release.future),
    ]);
    try {
      expect(
        await CloudGridCover.load(
          cover,
          source,
          'book',
        ).timeout(const Duration(seconds: 2)),
        [5, 6, 7],
      );
    } finally {
      release.complete();
      await remote;
    }
  });

  test(
    'migration before cleanup preserves legacy grid and original, never pages',
    () async {
      const cloud = 'webdav-cover:YWJj';
      const src = 'remote_library_test';
      const id = '目录/漫画';
      final cloudKey = ImageDownloader.thumbnailCacheKey(cloud, src, id);
      final pageKey = ImageDownloader.imageCacheKey(cloud, src, id, '1');
      await manager.close();
      final db = sqlite3.open('${root.path}/cache.db');
      final values = {
        '$url@null@comic': [1, 2],
        'grid256-v1:$cloud@$src@$id': [5, 6, 7],
        pageKey: [8],
        'page.jpg@$src@$id@2': [9],
      };
      final shard = Directory('${root.path}/cache/aa')..createSync();
      var index = 0;
      for (final entry in values.entries) {
        final name = 'image${index++}';
        File('${shard.path}/$name').writeAsBytesSync(entry.value);
        db.execute('INSERT INTO cache VALUES (?, ?, ?, ?, NULL)', [
          entry.key,
          'aa',
          name,
          DateTime.now().millisecondsSinceEpoch + 60000,
        ]);
      }
      db.dispose();
      await restart();
      expect(manager.currentSize, 2);
      expect(await manager.coverSize(), 5);
      expect((await manager.findCache(pageKey))!.readAsBytesSync(), [8]);
      await manager.clear();
      expect(await CloudGridCover.load(cloud, src, id), [5, 6, 7]);
      expect(await CloudGridCover.prepare(cloud, src, id), isFalse);
      expect((await manager.findCache(key))!.readAsBytesSync(), [1, 2]);
      await manager.clearCovers();
      await restart();
      expect(
        await manager.findCache(CloudGridCover.smallKey(cloudKey)),
        isNull,
      );
      expect(await manager.coverSize(), 0);
    },
  );

  test(
    'cover cleanup clears preview copies and preserves local comics',
    () async {
      for (final dir in ['favorite_cover', 'reading_widget_covers', 'comics']) {
        final file = File('${root.path}/$dir/cover.png');
        await file.create(recursive: true);
        await file.writeAsBytes([1, 2]);
      }
      await manager.writeCache(key, [3, 4, 5]);
      appdata.settings[CacheManager.directorySetting] = '${root.path}/custom';
      await restart();
      expect(await manager.coverSize(), 7);
      expect((await manager.findCache(key))!.readAsBytesSync(), [3, 4, 5]);
      await manager.clear();
      expect(await manager.coverSize(), 7);
      await manager.clearCovers();
      expect(await manager.coverSize(), 0);
      expect(File('${root.path}/comics/cover.png').readAsBytesSync(), [1, 2]);
    },
  );

  test('clear waits for earlier writes and preserves later ones', () async {
    final writing = manager.writeCache(key, [1, 2]);
    final clearing = manager.clearCovers();
    final after = manager.writeCache(key, [3]);
    await Future.wait([
      writing,
      clearing,
      after,
    ]).timeout(const Duration(seconds: 5));
    expect((await manager.findCache(key))!.readAsBytesSync(), [3]);
    expect(await manager.coverSize(), 1);
  });

  test(
    'explicit refresh discards original and fallback bytes, preserving other covers',
    () async {
      const avif = 'https://example.invalid/cover.avif';
      const webp = 'https://example.invalid/cover.webp';
      final originalKey = ImageDownloader.thumbnailCacheKey(
        avif,
        null,
        'comic',
      );
      final fallbackKey = ImageDownloader.thumbnailCacheKey(
        webp,
        null,
        'comic',
      );
      await manager.writeCache(originalKey, [1]);
      await manager.writeCache(fallbackKey, [2]);
      await manager.writeCache(key, [3]);
      AvifFallbackRegistry.instance.markFailed(avif);

      await const CachedImageProvider(avif, cid: 'comic').refresh();

      expect(await manager.findCache(originalKey), isNull);
      expect(await manager.findCache(fallbackKey), isNull);
      expect((await manager.findCache(key))!.readAsBytesSync(), [3]);
    },
  );
}
