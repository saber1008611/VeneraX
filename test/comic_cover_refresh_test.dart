import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:venera/features/webdav_library/folder_covers.dart';
import 'package:venera/features/webdav_library/webdav_library_source.dart';
import 'package:venera/features/webdav_library/remote_library_settings_page.dart';
import 'package:venera/network/remote_storage/remote_storage.dart';
import 'package:venera/foundation/image_provider/cloud_grid_cover.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderSliverGrid;
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/cache_manager.dart';
import 'package:venera/foundation/comic_details_cache.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/favorites.dart';
import 'package:venera/foundation/history.dart';
import 'package:venera/foundation/image_provider/cached_image.dart';
import 'package:venera/foundation/image_provider/history_image_provider.dart';
import 'package:venera/foundation/js_engine.dart';
import 'package:venera/foundation/local.dart';
import 'package:venera/foundation/res.dart';
import 'package:venera/foundation/sqlite_connection.dart';
import 'package:venera/network/images.dart';
import 'package:venera/pages/comic_details_page/comic_page.dart';
import 'package:venera/utils/translations.dart';

const _sourceKey = 'cover_refresh_test';
const _comicId = 'cached-comic';
const _coverUrl = 'https://example.invalid/unchanged-cover.jpg';
const _provider = CachedImageProvider(
  _coverUrl,
  sourceKey: _sourceKey,
  cid: _comicId,
);

// Widget tests install a mock HttpClient. Use dart:io only for the local
// connection reuse test, never for the rest of the suite.
class _LocalClient extends HttpOverrides {}

class _GridDecoder extends CachedImageProvider {
  const _GridDecoder() : super(_coverUrl, coverPixels: (300, 450));

  (int?, int?) size(int width, int height) {
    final target = decodeTargetSize(width, height);
    return (target.width, target.height);
  }
}

class _GridFileProbe extends CachedImageProvider {
  _GridFileProbe(super.url, this.fallback, {super.sourceKey = _sourceKey})
      : super(coverPixels: (24, 36));

  final Uint8List fallback;
  final loads = <String>[];

  @override
  Future<Uint8List> load(chunkEvents, checkStop) async {
    loads.add(url);
    return fallback;
  }

  // Bypass the in-memory image cache so each call exercises disk lookup.
  Future<(int, int)> decodeFrame() async {
    final stream = loadImage(this, ui.instantiateImageCodecWithSize);
    final frame = Completer<(int, int)>();
    final listener = ImageStreamListener((info, _) {
      frame.complete((info.image.width, info.image.height));
      info.dispose();
    }, onError: frame.completeError);
    stream.addListener(listener);
    try {
      return await frame.future.timeout(const Duration(seconds: 5));
    } finally {
      stream.removeListener(listener);
    }
  }
}

ComicDetails _details() => ComicDetails.fromJson({
  'title': 'Cached comic',
  'cover': _coverUrl,
  'comicId': _comicId,
  'sourceKey': _sourceKey,
  'tags': <String, List<String>>{},
  'chapters': <String, String>{'1': 'Chapter 1'},
});

ComicSource _source(
  LoadComicFunc loadDetails, {
  GetThumbnailLoadingConfigFunc thumbnail,
}) => ComicSource(
  'Cover refresh test',
  _sourceKey,
  null,
  null,
  null,
  null,
  const [],
  null,
  null,
  loadDetails,
  null,
  null,
  null,
  thumbnail,
  '',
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late CacheManager cache;

  setUpAll(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    root = Directory.systemTemp.createTempSync('comic-cover-refresh-');
    App.dataPath = root.path;
    App.cachePath = '${root.path}/cache';
    await appdata.init();
    await AppTranslation.init();
    await JsEngine().init();
    await ComicSourceManager().init();
    await LocalManager().init();
    await HistoryManager().init();
    await LocalFavoritesManager().init();
    appdata.settings['language'] = 'en-US';
    appdata.settings[CacheManager.directorySetting] = '';
    await CacheManager.instance?.close();
    CacheManager.instance = null;
    cache = CacheManager();
    await cache.ready;
    debugDefaultTargetPlatformOverride = null;
  });

  tearDownAll(() async {
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    ComicSourceManager().remove(_sourceKey);
    ComicDetailsCache().close();
    DatabaseGateway.instance.closeManaged('${App.dataPath}/cache.db');
    await CacheManager.instance?.close();
    CacheManager.instance = null;
    await appdata.saveData(false);
    LocalFavoritesManager().close();
    HistoryManager().close();
    LocalManager().close();
    JsEngine().dispose();
    debugDefaultTargetPlatformOverride = null;
    root.deleteSync(recursive: true);
  });

  test(
    'folder removal preserves siblings and only removes a library at its last root',
    () async {
      const library = RemoteLibrary(
        id: 'test',
        sourceKey: 'remote_library_test',
        accountId: 'test-account',
        directories: ['/alpha/', '/beta/'],
        name: 'test library',
      );
      final storage = RemoteStorageAccounts.instance;
      final saved = await storage.saveLibrary(library);
      await removeLibraryRoot(saved, saved.directories.first);
      expect(storage.libraries.single.directories, [saved.directories.last]);
      expect(storage.libraries.single.accountId, library.accountId);
      await removeLibraryRoot(saved, saved.directories.first);
      expect(storage.libraries, hasLength(1));
      await removeLibraryRoot(saved, saved.directories.last);
      expect(storage.libraries, isEmpty);
    },
  );

  test('opted-in grid covers reuse one connection without leaking the transport header', () async {
    final oldProxy = appdata.settings['proxy'];
    appdata.settings['proxy'] = 'direct';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final connections = <int>{};
    final labels = <String?>[];
    final markers = <String?>[];
    server.listen((request) async {
      connections.add(request.connectionInfo!.remotePort);
      labels.add(request.headers.value('x-cover'));
      markers.add(request.headers.value('http_client'));
      request.response.contentLength = 6;
      request.response.add([1, 2, 3]);
      await request.response.flush();
      request.response.add([4, 5, 6]);
      await request.response.close();
    });
    ComicSourceManager().add(_source(
      (_) async => Res(_details()),
      thumbnail: (url, id) async => {
        'headers': {'http_client': 'dart:io', 'x-cover': id},
      },
    ));
    addTearDown(() async {
      ComicSourceManager().remove(_sourceKey);
      appdata.settings['proxy'] = oldProxy;
      await server.close(force: true);
    });
    await HttpOverrides.runWithHttpOverrides(() async {
      for (final id in ['a', 'b', 'c']) {
        final events = await ImageDownloader.loadThumbnail(
          'http://127.0.0.1:${server.port}/$id',
          _sourceKey,
          id,
          true,
          false,
        ).toList();
        expect(events.single.imageBytes, [1, 2, 3, 4, 5, 6]);
      }
    }, _LocalClient());
    expect(connections, hasLength(1));
    expect(labels, ['a', 'b', 'c']);
    expect(markers, everyElement(isNull));
  });

  test('grid decodes for the cover crop without enlarging the original', () {
    const decoder = _GridDecoder();
    expect(decoder.size(1200, 1800), (300, 450));
    expect(decoder.size(2400, 1200), (900, 450));
    expect(decoder.size(150, 225), (150, 225));
    final strip = decoder.size(2000, 30000);
    expect(strip.$1! * strip.$2!, lessThanOrEqualTo(541500));
    final small = _provider.forCover(300, 450);
    expect(small, isNot(_provider));
    expect(small, isNot(_provider.forCover(600, 900)));
    expect(small.diskCacheKey, _provider.diskCacheKey);
  });

  testWidgets(
    'grid files decode directly, prefer cloud previews and fall back on a miss',
    (tester) async {
      Future<Uint8List> png(int width, int height) async {
        final image = await createTestImage(width: width, height: height);
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        image.dispose();
        return bytes!.buffer.asUint8List();
      }

      final local = File('${root.path}/grid-${defaultTargetPlatform.name}.png');
      late _GridFileProbe disk, cloud, file;
      await tester.runAsync(() async {
        final original = await png(48, 72);
        final fallback = await png(8, 10);
        disk = _GridFileProbe('https://example.invalid/grid.png', fallback);
        cloud = _GridFileProbe(
          'webdav-cover:grid',
          fallback,
          sourceKey: 'remote_library_test',
        );
        file = _GridFileProbe('file://${local.path}', fallback);
        await local.writeAsBytes(original);
        await cache.writeCache(disk.diskCacheKey, original);
        await cache.writeCache(cloud.diskCacheKey, original);
        await cache.writeCache(
          CloudGridCover.smallKey(cloud.diskCacheKey),
          await png(12, 18),
        );
      });

      Future<void> check(_GridFileProbe probe, (int, int) size, int loads) async {
        await tester.pump(); // Give each decode a fresh frame budget.
        expect(await tester.runAsync(probe.decodeFrame), size);
        expect(probe.loads, hasLength(loads), reason: probe.url);
      }

      await check(disk, (24, 36), 0);
      await check(file, (24, 36), 0);
      await check(cloud, (12, 18), 0);
      await tester.runAsync(() async {
        await cache.delete(CloudGridCover.smallKey(cloud.diskCacheKey));
        await cache.delete(disk.diskCacheKey);
      });
      await check(cloud, (24, 36), 0);
      await check(disk, (8, 10), 1);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.windows,
    }),
  );

  testWidgets('history refresh evicts grid variants', (tester) async {
    final image = HistoryImageProvider(
      History.fromMap({
        'id': _comicId,
        'type': 123,
        'time': 0,
        'cover': 'cover',
        'ep': 1,
        'page': 1,
      }),
    );
    final thumb = image.forCover(255, 377);
    final pixels = await tester.runAsync(
      () => createTestImage(width: 20, height: 30),
    );
    final images = PaintingBinding.instance.imageCache;
    images.putIfAbsent(
      thumb,
      () => OneFrameImageStreamCompleter(
        SynchronousFuture(ImageInfo(image: pixels!)),
      ),
    );
    expect(images.containsKey(thumb), isTrue);
    expect(await image.evict(), isTrue);
    expect(images.containsKey(thumb), isFalse);
  });

  for (final cursor in [false, true]) {
    testWidgets(
      'continuous grids fill rows across small batches (cursor=$cursor)',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(800, 1700);
        addTearDown(tester.view.reset);
        final calls = <int>[];
        final oldWords = appdata.settings['blockedWords'];
        appdata.settings['blockedWords'] = ['hidden'];
        addTearDown(() => appdata.settings['blockedWords'] = oldWords);
        final batches = [
          [0, 1, 2, 3, 4, 5, 6],
          [-1],
          [7],
          [8, 9, 10, 11, 12, 13, 14],
        ];
        Future<Res<List<Comic>>> fetch(int page) async {
          calls.add(page);
          return Res(
            [
              for (final n in batches[page - 1])
                Comic(
                  n < 0 ? 'hidden' : 'Book $n',
                  '',
                  '$n',
                  null,
                  const [],
                  '',
                  'online_test',
                  null,
                  null,
                ),
            ],
            subData: cursor
                ? (page == batches.length ? null : '${page + 1}')
                : batches.length,
          );
        }

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ComicList(
                forceContinuous: true,
                showPageSelector: false,
                loadPage: cursor ? null : fetch,
                loadNext: cursor
                    ? (next) => fetch(int.parse(next ?? '1'))
                    : null,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(calls, [1, 2, 3, 4]);
        void verify(int columns) {
          final tiles = find.byType(ComicTile);
          expect(tiles, findsNWidgets(15));
          for (var i = 0; i < 15; i++) {
            expect(tester.widget<ComicTile>(tiles.at(i)).comic.id, '$i');
            final pos = tester.getTopLeft(tiles.at(i));
            expect(
              pos.dx,
              closeTo(
                (i % columns) * tester.view.physicalSize.width / columns,
                .01,
              ),
            );
            expect(
              pos.dy,
              closeTo(
                tester.getTopLeft(tiles.first).dy +
                    (i ~/ columns) * tester.getSize(tiles.first).height,
                .01,
              ),
            );
          }
        }

        verify(5);
        tester.view.physicalSize = const Size(540, 1700);
        await tester.pumpAndSettle();
        verify(3);
        expect(calls, [1, 2, 3, 4]);
        await tester.pumpWidget(const SizedBox.shrink());
      },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
    );
  }

  test(
    'slow preparation walks pages serially, tolerates failed covers and stops on cancel',
    () async {
      var active = 0, peak = 0;
      final calls = <int>[];
      Future<Res<List<Comic>>> page(int page) async {
        calls.add(page);
        return LibraryComicPage(
          List.generate(
            page == 3 ? 4 : 6,
            (i) => Comic(
              'Book $i',
              'cover',
              '$i',
              null,
              const [],
              '',
              'remote_library_test',
              null,
              null,
            ),
          ),
          3,
          16,
        );
      }

      Future<bool> prepare(Comic comic) => CloudGridCover.queue.run(() async {
        active++;
        if (active > peak) peak = active;
        await Future<void>.delayed(Duration.zero);
        active--;
        if (comic.id == '2') throw StateError('expected');
        return comic.id != '0';
      });
      final slow = FolderCoverJob(load: page, prepare: prepare);
      final progress = <int>{};
      await slow.run(() {
        expect(slow.total, 16);
        progress.add(slow.processed);
      });
      expect(progress, orderedEquals(List.generate(17, (i) => i)));
      expect(calls, [1, 2, 3]);
      expect(peak, 1);
      expect(slow.fetched, 10);
      expect(slow.skipped, 3);
      expect(slow.failed, 3);
      calls.clear();
      final cancel = FolderCoverJob(load: page, prepare: prepare);
      await cancel.run(() => cancel.cancelled = cancel.processed == 1);
      expect(calls, [1]);
      expect(cancel.processed, 1);
      expect(active, 0);
    },
  );

  testWidgets('batch overlay allows taps and survives leaving home', (tester) async {
    final queue = FolderCoverQueue.instance;
    addTearDown(queue.cancelAll);
    final hold = Completer<bool>();
    final comic = Comic('Book', 'cover', 'a', null, const [], '',
        'remote_library_test', null, null);
    final calls = <String>[];
    FolderCoverJob job(String name) => FolderCoverJob(
      load: (_) async => LibraryComicPage([comic], 1, 1),
      prepare: (_) async {
        calls.add(name);
        return hold.future;
      },
    );
    var taps = 0;
    var menu = 0;
    final tile = MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 110, height: 158,
          child: ComicTile(
            comic: Comic('Book', '', 'a', null, const [], '',
                'remote_library_test', null, null),
            coverOverlay: const FolderCoverOverlay(folderKey: 'first'),
            onTap: () => taps++,
            onLongPressed: () => menu++,
          ),
        ),
      ),
    );
    await tester.pumpWidget(tile);
    queue.enqueue('first', job('a'));
    queue.enqueue('first', job('duplicate'));
    queue.enqueue('second', job('b'));
    queue.enqueue('third', job('c'));
    queue.cancel('second');
    await tester.pump();
    expect(calls, ['a']);
    expect(find.byType(Dialog), findsNothing);
    expect(find.text('Fetching covers'), findsOneWidget);
    await tester.tap(find.byType(ComicTile));
    await tester.longPress(find.byType(ComicTile));
    expect((taps, menu), (1, 1));
    await tester.pumpWidget(const SizedBox());
    expect(queue['first']!.cancelled, isFalse);
    await tester.pumpWidget(tile);
    expect(find.text('Fetching covers'), findsOneWidget);
    hold.complete(true);
    await tester.pumpAndSettle();
    expect(calls, ['a', 'c']);
    expect(find.text('Fetching covers'), findsNothing);
    expect(queue['first'], isNull);
  });

  test('details reuse list originals and prepared covers under network load', () async {
    final chunks = StreamController<ImageChunkEvent>()..stream.listen((_) {});
    addTearDown(chunks.close);
    final before = CachedImageProvider.loadingCount;
    CachedImageProvider.loadingCount = 8;
    addTearDown(() => CachedImageProvider.loadingCount = before);
    for (final cloud in [false, true]) {
      final source = cloud ? 'remote_library_test' : _sourceKey;
      final list = cloud ? 'webdav-cover:encoded' : 'https://example.invalid/list.jpg';
      final url = cloud ? 'remote-zip:entry' : 'https://example.invalid/details.jpg';
      final key = ImageDownloader.thumbnailCacheKey(list, source, _comicId);
      final provider = comicDetailCoverProvider(
        sourceKey: source, id: _comicId, cover: url,
        localComic: null, listCover: list,
      ) as CachedImageProvider;
      Future<Uint8List> read() =>
          provider.load(chunks, () {}).timeout(const Duration(seconds: 2));
      await cache.writeCache(cloud ? CloudGridCover.smallKey(key) : key, [1, 2]);
      expect(await read(), [1, 2]);
      await cache.writeCache(provider.diskCacheKey, [3, 4]);
      expect(await read(), [3, 4]);
      await provider.evictCorruptedCache();
      expect(await read(), [1, 2]);
    }
  });

  test('foreground grid work can pass a pending batch', () async {
    final queue = CoverQueue();
    final release = Completer<void>();
    final active = List.generate(CoverQueue.parallelism, (_) => queue.run(() => release.future));
    final order = <int>[];
    final slow = queue.run(() async => order.add(2), background: true);
    final visible = queue.run(() async => order.add(1));
    release.complete();
    await Future.wait([...active, slow, visible]);
    expect(order, [1, 2]);
  });

  testWidgets(
    'prepared cloud thumbnail survives loss of original and refresh evicts it',
    (tester) async {
      await tester.runAsync(() async {
        final original = File('${root.path}/seed.png');
        final provider = CachedImageProvider(
          'file://${original.path}',
          sourceKey: 'remote_library_test',
          cid: 'seed',
        );
        final pixels = await createTestImage(width: 1024, height: 1536);
        final png = await pixels.toByteData(format: ui.ImageByteFormat.png);
        pixels.dispose();
        await cache.writeCache(
          provider.diskCacheKey,
          png!.buffer.asUint8List(),
        );
        Future<bool> prepare() => CloudGridCover.prepare(
          provider.url, provider.sourceKey!, provider.cid!,
        );
        expect(await prepare(), isFalse);
        final key = CloudGridCover.smallKey(provider.diskCacheKey);
        expect(await cache.findCache(key), isNull);
        await cache.delete(provider.diskCacheKey);
        await original.writeAsBytes(png.buffer.asUint8List());
        expect(await prepare(), isTrue);
        await original.delete();
        expect(await prepare(), isFalse);
        final data = await CloudGridCover.load(
          provider.url,
          provider.sourceKey,
          provider.cid,
        );
        final codec = await ui.instantiateImageCodec(data);
        final frame = await codec.getNextFrame();
        expect((frame.image.width, frame.image.height), (256, 384));
        frame.image.dispose();
        codec.dispose();
        await provider.refresh();
        expect(
          await cache.findCache(CloudGridCover.smallKey(provider.diskCacheKey)),
          isNull,
        );
      });
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('download stays single-flight through permission check and chapter picker', (tester) async {
    ComicSourceManager().add(_source((_) async => Res(_details())));
    final pixels = await tester.runAsync(() => createTestImage(width: 20, height: 30));
    PaintingBinding.instance.imageCache.putIfAbsent(_provider, () =>
      OneFrameImageStreamCompleter(SynchronousFuture(ImageInfo(image: pixels!))));
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.rootNavigatorKey,
      home: ComicPage(id: _comicId, sourceKey: _sourceKey, initialDetails: _details()),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    final button = tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.download_outlined).first);
    for (var i = 0; i < 10; i++) {
      button.onPressed!();
    }
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Download All'), findsOneWidget);
    button.onPressed!();
    await tester.pump();
    expect(find.text('Download All'), findsOneWidget);
    App.rootNavigatorKey.currentState!.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Download All'), findsNothing);
    expect(find.byType(ComicPage), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    ComicSourceManager().remove(_sourceKey);
  });

  testWidgets('empty cloud folder offers retry and displays recovered comics',
      (tester) async {
    final calls = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ComicList(
            showPageSelector: false,
            forceContinuous: true,
            singleGrid: true,
            loadPage: (page) async {
              calls.add(page);
              return Res(<Comic>[
                if (calls.length > 1)
                  Comic('Book', '', 'a', null, const [], '',
                      'remote_library_test', null, null),
              ], subData: 1);
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(calls, [1]);
    await tester.tap(find.byIcon(Icons.refresh));
    await tester.pumpAndSettle();
    expect(calls, [1, 1]);
    expect(find.byType(ComicTile), findsOneWidget);
    expect(find.byIcon(Icons.refresh), findsNothing);
  });

  for (final folder in [true, false]) {
    testWidgets(
      'large list (folder=$folder) keeps one lazy grid across appends and reverse scroll',
      (tester) async {
        final controller = ScrollController();
        final pagination = ComicListPagination();
        final calls = <int>[];
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ComicList(
                controller: controller,
                pagination: pagination,
                showPageSelector: false,
                forceContinuous: true,
                singleGrid: folder,
                loadPage: (page) async {
                  calls.add(page);
                  return Res(
                    List.generate(
                      20,
                      (i) => Comic(
                        'Book $page-$i',
                        '',
                        '$page-$i',
                        null,
                        const [],
                        '',
                        folder ? 'remote_library_test' : _sourceKey,
                        null,
                        null,
                      ),
                    ),
                    subData: 12,
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        for (var i = 0; i < 12; i++) {
          controller.jumpTo(controller.position.maxScrollExtent);
          await tester.pumpAndSettle();
          expect(find.byType(SliverGrid, skipOffstage: false), findsOneWidget);
        }
        expect(calls, List.generate(12, (i) => i + 1));
        expect(pagination.page, 12);
        expect(
          find.byType(ComicTile, skipOffstage: false).evaluate().length,
          lessThan(40),
        );
        controller.jumpTo(0);
        await tester.pumpAndSettle();
        expect(pagination.page, 1);
        expect(
          tester.widget<ComicTile>(find.byType(ComicTile).first).titleOnCover,
          folder,
        );
        expect(
          tester.widget<ComicTile>(find.byType(ComicTile).first).comic.id,
          '1-0',
        );
        await tester.pumpWidget(const SizedBox.shrink());
        controller.dispose();
        pagination.dispose();
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.android,
        TargetPlatform.windows,
      }),
    );
  }

  testWidgets('prefetch starts before the last tile and drops stale responses', (
    tester,
  ) async {
    final controller = ScrollController();
    final key = GlobalKey<ComicListState>();
    final calls = <int>[];
    final slow = Completer<Res<List<Comic>>>();
    List<Comic> page(int n) => List.generate(
      60,
      (i) => Comic('Book', '', '$n-$i', null, const [], '', _sourceKey, null, null),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ComicList(
            key: key,
            controller: controller,
            showPageSelector: false,
            forceContinuous: true,
            loadPage: (n) async {
              calls.add(n);
              if (n == 2) return slow.future;
              return Res(page(n), subData: 3);
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final metrics = controller.position;
    expect(calls, [1]);
    controller.jumpTo(metrics.maxScrollExtent - metrics.viewportDimension * 1.85);
    await tester.pump();
    expect(calls, [1, 2]);
    expect(
      tester.widgetList<ComicTile>(find.byType(ComicTile, skipOffstage: false))
          .any((tile) => tile.comic.id == '1-59'),
      isFalse,
    );
    controller.jumpTo(metrics.maxScrollExtent);
    await tester.pump();
    expect(calls, [1, 2]);
    key.currentState!.jumpToPage(3);
    await tester.pump();
    slow.complete(Res(page(2), subData: 3));
    await tester.pumpAndSettle();
    expect(calls, [1, 2, 3]);
    expect((key.currentState!.state['data'] as Map).keys, [3]);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  });

  testWidgets('empty batches advance once and errors wait for manual retry', (
    tester,
  ) async {
    final calls = <int>[];
    final controller = ScrollController();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ComicList(
            controller: controller,
            showPageSelector: false,
            forceContinuous: true,
            loadPage: (page) async {
              calls.add(page);
              if (page == 1) return const Res(<Comic>[], subData: 3);
              if (page == 2 && calls.length == 2) return const Res.error('retry');
              return Res([
                Comic('Book', '', '$page', null, const [], '', _sourceKey, null, null),
              ], subData: 3);
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(calls, [1, 2]);
    await tester.tap(find.byType(OutlinedButton).last);
    await tester.pumpAndSettle();
    expect(calls, [1, 2, 2, 3]);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  });

  testWidgets('an empty repeated cursor ends continuous loading', (tester) async {
    final calls = <String?>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ComicList(
            showPageSelector: false,
            forceContinuous: true,
            loadNext: (token) async {
              calls.add(token);
              return Res(<Comic>[], subData: calls.length < 3 ? 'same' : null);
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(calls, [null, 'same']);
    expect(find.byType(SliverListLoadingIndicator), findsNothing);
  });

  testWidgets(
    'custom menus preserve grid state and track both directions',
    (tester) async {
      final controller = ScrollController();
      final pagination = ComicListPagination();
      final calls = <int>[];
      final key = GlobalKey<ComicListState>();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ComicList(
              key: key,
              controller: controller,
              pagination: pagination,
              showPageSelector: false,
              forceContinuous: true,
              enablePageStorage: true,
              menuBuilder: (_) => const [],
              loadPage: (page) async {
                calls.add(page);
                return Res(
                  // Leave more than two screens of data after entering page
                  // two, including when the desktop grid has five columns.
                  List.generate(
                    45,
                    (index) => Comic(
                      'Book $page-$index',
                      '',
                      '$page-$index',
                      null,
                      const [],
                      '',
                      'remote_library_test',
                      null,
                      null,
                    ),
                  ),
                  subData: 3,
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final firstGrid = find.byType(SliverGridComics);
      final firstState = tester.state(firstGrid);
      final grid = tester.renderObject<RenderSliverGrid>(find.byType(SliverGrid));
      controller.jumpTo(controller.position.maxScrollExtent - 100);
      await tester.pumpAndSettle();
      expect(calls, [1, 2]);
      expect(tester.state(firstGrid), same(firstState));
      expect(tester.renderObject(find.byType(SliverGrid)), same(grid));
      expect(tester.widget<SliverGridComics>(firstGrid).comics, hasLength(90));
      final layout = grid.gridDelegate.getLayout(grid.constraints);
      controller.jumpTo(layout.getGeometryForChildIndex(45).scrollOffset + 10);
      await tester.pumpAndSettle();
      expect(pagination.page, 2);
      controller.jumpTo(0);
      await tester.pumpAndSettle();
      expect(pagination.page, 1);
      key.currentState!.restoreState(key.currentState!.state);
      expect(key.currentState!.state['data'], hasLength(2));
      pagination.jumpToPage(3);
      await tester.pumpAndSettle();
      expect(calls, [1, 2, 3]);
      expect(pagination.page, 3);
      expect(find.byType(SliverListLoadingIndicator), findsNothing);
      key.currentState!.refresh();
      await tester.pumpAndSettle();
      expect(calls, [1, 2, 3, 1]);
      expect(pagination.page, 1);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(Duration.zero);
      controller.dispose();
      pagination.dispose();
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.windows,
    }),
  );

  test(
    'encoded history covers reach the thumbnail cache without resolving details',
    () async {
      var requests = 0;
      final source = _source((_) async {
        requests++;
        return Res(_details());
      });
      ComicSourceManager().add(source);
      addTearDown(() => ComicSourceManager().remove(_sourceKey));
      final chunks = StreamController<ImageChunkEvent>()..stream.listen((_) {});
      addTearDown(chunks.close);
      for (final prefix in [
        'remote-zip:',
        'remote-work-image:',
        'webdav-cover:',
      ]) {
        final history = History.fromMap({
          'id': _comicId,
          'type': source.intKey,
          'time': 0,
          'cover': '${prefix}encoded',
          'ep': 1,
          'page': 8,
        });
        final image = HistoryImageProvider(history);
        await cache.writeCache(image.diskCacheKey, [1, 2, 3]);
        expect(await image.load(chunks, () {}), [1, 2, 3]);
        expect(history.cover, '${prefix}encoded');
      }
      expect(requests, 0);
    },
  );

  testWidgets(
    'pull-to-refresh during background loading refreshes an unchanged cover URL',
    (tester) async {
      final background = Completer<Res<ComicDetails>>();
      var detailRequests = 0;
      ComicSourceManager().add(
        _source((id) async {
          expect(id, _comicId);
          detailRequests++;
          return detailRequests == 1 ? background.future : Res(_details());
        }),
      );
      ComicDetailsCache().update(_sourceKey, _comicId, _details());
      final diskKey = ImageDownloader.thumbnailCacheKey(
        _coverUrl,
        _sourceKey,
        _comicId,
      );
      await tester.runAsync(() => cache.writeCache(diskKey, [1, 2, 3]));
      final oldPixels = await tester.runAsync(
        () => createTestImage(width: 20, height: 30),
      );
      final images = PaintingBinding.instance.imageCache;
      final resized = _provider.forCover(200, 300);
      images.putIfAbsent(
        resized,
        () => OneFrameImageStreamCompleter(
          SynchronousFuture(ImageInfo(image: oldPixels!.clone())),
        ),
      );
      images.putIfAbsent(
        _provider,
        () => OneFrameImageStreamCompleter(
          SynchronousFuture(ImageInfo(image: oldPixels!)),
        ),
      );

      await tester.pumpWidget(
        const MaterialApp(
          home: ComicPage(id: _comicId, sourceKey: _sourceKey),
        ),
      );
      await tester.pump();
      expect(detailRequests, 1);
      expect(find.byType(RefreshIndicator), findsOneWidget);
      final cover = find.byWidgetPredicate(
        (widget) => widget is AnimatedImage && widget.image == _provider,
      );
      expect(cover, findsOneWidget);
      final oldCoverState = tester.state(cover);
      expect(
        tester
            .widget<RawImage>(
              find.descendant(of: cover, matching: find.byType(RawImage)),
            )
            .image!
            .width,
        20,
      );

      late Future<void> refresh;
      await tester.runAsync(() async {
        refresh = tester
            .widget<RefreshIndicator>(find.byType(RefreshIndicator))
            .onRefresh();
      });
      await tester.pump();
      expect(detailRequests, 1);

      background.complete(Res(_details()));
      await tester.pump();
      await tester.runAsync(() => refresh.timeout(const Duration(seconds: 5)));
      expect(detailRequests, 2);
      expect(await tester.runAsync(() => cache.findCache(diskKey)), isNull);
      expect(images.containsKey(_provider), isFalse);
      expect(images.containsKey(resized), isFalse);

      // Supply the new decoded frame before the next build, avoiding HTTP.
      final newPixels = await tester.runAsync(
        () => createTestImage(width: 40, height: 60),
      );
      images.putIfAbsent(
        _provider,
        () => OneFrameImageStreamCompleter(
          SynchronousFuture(ImageInfo(image: newPixels!)),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.state(cover), isNot(same(oldCoverState)));
      expect(
        tester
            .widget<RawImage>(
              find.descendant(of: cover, matching: find.byType(RawImage)),
            )
            .image!
            .width,
        40,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final grouped in [false, true]) {
    testWidgets(
      'chapter selection respects cleared history, grouped=$grouped',
      (tester) async {
        final wasInitialized = App.isInitialized;
        App.isInitialized = true;
        addTearDown(() {
          App.domain.close();
          App.isInitialized = wasInitialized;
        });
        tester.view.physicalSize = const Size(1200, 1400);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final details = ComicDetails.fromJson({
          'title': 'Cached comic',
          'cover': _coverUrl,
          'comicId': _comicId,
          'sourceKey': _sourceKey,
          'tags': <String, List<String>>{},
          'chapters': grouped
              ? const ComicChapters.grouped({
                  'Group A': {'a': 'Old chapter', 'b': 'New chapter'},
                  'Group B': {'c': 'Other chapter'},
                })
              : const ComicChapters({'a': 'Old chapter', 'b': 'New chapter'}),
        });
        expect(details.chapters!.isGrouped, grouped);
        ComicSourceManager().remove(_sourceKey);
        ComicSourceManager().add(_source((_) async => Res(details)));
        ComicDetailsCache().update(_sourceKey, _comicId, details);
        final history = History.fromModel(
          model: details,
          ep: 1,
          page: 7,
          group: grouped ? 1 : null,
          readChapters: {grouped ? '1-1' : '1'},
        );
        HistoryManager().addHistory(history);
        final pixels = await tester.runAsync(
          () => createTestImage(width: 20, height: 30),
        );
        PaintingBinding.instance.imageCache.putIfAbsent(
          _provider,
          () => OneFrameImageStreamCompleter(
            SynchronousFuture(ImageInfo(image: pixels!)),
          ),
        );
        await tester.pumpWidget(
          const MaterialApp(
            home: ComicPage(id: _comicId, sourceKey: _sourceKey),
          ),
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.byTooltip('Batch manage'));
        await tester.tap(find.byTooltip('Batch manage'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('New chapter'));
        await tester.pumpAndSettle();

        await tester.runAsync(
          () => HistoryManager().clearReadingProgress(history.id, history.type),
        );
        await tester.pumpAndSettle();
        expect(HistoryManager().find(history.id, history.type), isNull);
        await tester.tap(find.byTooltip('Mark as read'));
        await tester.pumpAndSettle();

        expect(HistoryManager().find(history.id, history.type)!.readEpisode, {
          grouped ? '1-2' : '2',
        });
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}
