import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/image_provider/reader_image.dart';
import 'package:venera/foundation/reader_raw_texture.dart';
import 'package:venera/foundation/cache_manager.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/sqlite_connection.dart';
import 'package:venera/network/image_load_queue.dart';
import 'package:venera/network/images.dart';
import 'package:venera/network/remote_storage/remote_read_scheduler.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  const sourceKey = 'stream_diagnostic_source';

  ComicImageBytesLoader? loader;

  ComicSource buildSource() {
    return ComicSource(
      'Stream diagnostic',
      sourceKey,
      null,
      null,
      null,
      null,
      const [],
      null,
      null,
      null,
      null,
      null,
      (image, cid, eid) => loader != null
          ? Future.value(<String, dynamic>{'loadBytes': loader})
          : Future<Map<String, dynamic>>.delayed(
              const Duration(days: 1),
              () => <String, dynamic>{},
            ),
      null,
      'stream_diagnostic.js',
      '',
      '1.0.0',
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      null,
      false,
      false,
      null,
      null,
    );
  }

  setUp(() async {
    loader = null;
    root = await Directory.systemTemp.createTemp('venera_image_stream_test');
    App.dataPath = root.path;
    App.cachePath = root.path;
    await CacheManager.instance?.close();
    CacheManager.instance = null;
    ComicSourceManager().add(buildSource());
  });

  tearDown(() async {
    ImageDownloader.cancelAllLoadingImages();
    ComicSourceManager().remove(sourceKey);
    await CacheManager().clear();
    DatabaseGateway.instance.closeManaged('${App.dataPath}/cache.db');
    await CacheManager.instance?.close();
    CacheManager.instance = null;
    await root.delete(recursive: true);
  });

  test('cold raw page completes without waiting for a progress subscriber', () async {
    var reads = 0;
    loader = (token) async {
      reads++;
      return Uint8List.fromList([1, 2, 3, 4]);
    };
    const provider = ReaderImageProvider(
      'remote-zip:uncached', sourceKey, 'cid', 'eid', 1, preferRaw: true,
    );
    expect(await resolveReaderRawFile(provider), isNull);
    final path = await resolveReaderRawFile(
      provider, download: true,
    ).timeout(const Duration(seconds: 2));
    expect(await File(path!).readAsBytes(), [1, 2, 3, 4]);
    expect(await resolveReaderRawFile(provider), path);
    expect(reads, 1);
  });

  test(
    'visible archive page promotes the in-flight range without fetching twice',
    () async {
      final started = Completer<RemoteReadContext>();
      final complete = Completer<Uint8List>();
      var calls = 0;
      loader = (token) {
        calls++;
        started.complete(RemoteReadContext.current);
        return complete.future;
      };
      const key = 'remote-zip:page';
      final prefetch = ImageDownloader.loadComicImage(
        key,
        sourceKey,
        'cid',
        'eid',
        priority: ImageLoadQueue.preload,
      ).firstWhere((p) => p.imageBytes != null);
      final request = await started.future.timeout(const Duration(seconds: 3));
      expect(request.priority, RemoteReadPriority.preload);
      final page = ImageDownloader.loadComicImage(
        key,
        sourceKey,
        'cid',
        'eid',
      ).firstWhere((p) => p.imageBytes != null);
      expect(request.priority, RemoteReadPriority.foreground);
      expect(ImageLoadQueue.runningPage, 1);
      complete.complete(Uint8List.fromList([4, 5, 6]));
      for (final result in await Future.wait([prefetch, page])) {
        expect(result.imageBytes, [4, 5, 6]);
      }
      expect(calls, 1);
    },
  );

  test('immediate subscriber receives a cached image', () async {
    const imageKey = 'immediate-image';
    await CacheManager().writeCache('$imageKey@$sourceKey@cid@eid', [1, 2, 3]);

    final progress =
        await ImageDownloader.loadComicImage(imageKey, sourceKey, 'cid', 'eid')
            .firstWhere((event) => event.imageBytes != null)
            .timeout(const Duration(seconds: 1));

    expect(progress.imageBytes, [1, 2, 3]);
  });

  test('late subscriber receives the cached image event', () async {
    const imageKey = 'prefetched-image';
    await CacheManager().writeCache('$imageKey@$sourceKey@cid@eid', [9, 8, 7]);

    // Mirrors _preDownloadImage: the shared stream is started and discarded.
    ImageDownloader.loadComicImage(imageKey, sourceKey, 'cid', 'eid');
    await Future<void>.delayed(const Duration(milliseconds: 100));

    final progress =
        await ImageDownloader.loadComicImage(imageKey, sourceKey, 'cid', 'eid')
            .firstWhere((event) => event.imageBytes != null)
            .timeout(const Duration(seconds: 1));

    expect(progress.imageBytes, [9, 8, 7]);
  });

  test('download drops a poisoned cache entry instead of reusing it', () async {
    const imageKey = 'poisoned-image';
    const cacheKey = '$imageKey@$sourceKey@cid@eid';
    await CacheManager().writeCache(
      cacheKey,
      utf8.encode(
        '<html><body>Too many requests, slow down</body></html>'
        '${' ' * 64}',
      ),
    );

    final events = <ImageDownloadProgress>[];
    final sub = ImageDownloader.loadComicImageUnwrapped(
      imageKey,
      sourceKey,
      'cid',
      'eid',
      forDownload: true,
    ).listen(events.add);

    // The source's image config never resolves, so the stream parks after the
    // cache check; only the eviction is observable.
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (await CacheManager().findCache(cacheKey) != null &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    expect(await CacheManager().findCache(cacheKey), isNull);
    expect(events.where((e) => e.imageBytes != null), isEmpty);
    unawaited(sub.cancel());
  });

  test('download reuses a valid cached image', () async {
    const imageKey = 'valid-image';
    final png = [
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
      ...List.filled(120, 0),
    ];
    await CacheManager().writeCache('$imageKey@$sourceKey@cid@eid', png);

    final events = await ImageDownloader.loadComicImageUnwrapped(
      imageKey,
      sourceKey,
      'cid',
      'eid',
      forDownload: true,
    ).toList().timeout(const Duration(seconds: 1));

    expect(events.single.imageBytes, png);
  });
}
