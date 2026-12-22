import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/cache_manager.dart';
import 'package:venera/foundation/history.dart';
import 'package:venera/foundation/image_provider/cached_image.dart';
import 'package:venera/foundation/image_provider/history_image_provider.dart';
import 'package:venera/foundation/home_layout.dart';
import 'package:venera/foundation/read_later.dart';
import 'package:venera/pages/home_page.dart';
import 'package:venera/utils/translations.dart';

void main() {
  late Directory directory;
  late String originalDataPath;
  late String originalCachePath;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await AppTranslation.init();
    directory = Directory.systemTemp.createTempSync('venera-home-hero-');
    originalDataPath = App.dataPath;
    App.dataPath = directory.path;
    originalCachePath = App.cachePath;
    App.cachePath = '${directory.path}/cache';
    await CacheManager().ready;
    await HistoryManager().init();
    await ReadLaterManager().init();
  });

  tearDownAll(() async {
    await CacheManager.instance?.close();
    CacheManager.instance = null;
    ReadLaterManager().close();
    HistoryManager().close();
    App.dataPath = originalDataPath;
    App.cachePath = originalCachePath;
    directory.deleteSync(recursive: true);
  });

  setUp(() async {
    appdata.settings['language'] = 'en-US';
    appdata.settings['homeSections'] = [
      for (final section in kHomeSections)
        {
          'id': section.id,
          'visible': ['history', 'readLater'].contains(section.id),
        },
    ];
    await ReadLaterManager().clearAll();
    for (final history in HistoryManager().getAll()) {
      HistoryManager().remove(history.id, history.type);
    }
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
  });

  testWidgets('history rows share the page scroll and discover tile geometry', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 900);
    addTearDown(tester.view.reset);
    final layout = SliverGridDelegateWithComics().layoutForWidth(800);
    expect(layout.crossAxisCount, 3);
    final pixels = await tester.runAsync(
      () => createTestImage(width: 20, height: 30),
    );
    for (var i = 0; i < 14; i++) {
      final entry = History.fromMap({
        'id': 'preview-$i',
        'type': 123,
        'title': 'Book $i',
        'cover': 'https://example.invalid/$i.png',
        'time': 1000 + i,
        'ep': 1,
        'page': 1,
      });
      HistoryManager().addHistory(entry);
      PaintingBinding.instance.imageCache.putIfAbsent(
        HistoryImageProvider(entry).forCover(255, 377),
        () => OneFrameImageStreamCompleter(
          SynchronousFuture(ImageInfo(image: pixels!.clone())),
        ),
      );
    }
    pixels!.dispose();
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: HomePage())),
    );
    await tester.pumpAndSettle();
    final tiles = find.byType(ComicTile, skipOffstage: false);
    expect(tiles, findsNWidgets(12));
    expect(
      find.ancestor(of: tiles.first, matching: find.byType(Scrollable)),
      findsOneWidget,
    );
    final first = tester.getTopLeft(tiles.first);
    for (var i = 0; i < 12; i++) {
      final tile = tiles.at(i);
      expect(
        tester.getSize(tile).width,
        closeTo(layout.childCrossAxisExtent, .01),
      );
      expect(
        tester.getTopLeft(tile).dy,
        closeTo(first.dy + (i ~/ 3) * layout.mainAxisStride, .01),
      );
    }
    await tester.drag(tiles.first, const Offset(0, -240));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(tiles.first).dy, lessThan(first.dy));
    expect(tester.takeException(), isNull);
  });

  for (final sourceTypes in [
    [123],
    [123, 456],
  ]) {
    testWidgets(
      'home covers survive navigation with ${sourceTypes.length} sources',
      (tester) async {
        // Both rows must be on screen after History adopts the full grid width.
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(800, 1100);
        addTearDown(tester.view.reset);
        final histories = [
          for (final type in sourceTypes)
            History.fromMap({
              'id': 'shared-comic-id',
              'type': type,
              'title': 'History cover $type',
              'cover': 'https://example.invalid/$type.png',
              'time': DateTime.now().millisecondsSinceEpoch,
              'ep': 1,
              'page': 2,
            }),
        ];
        final readLater = [
          for (final history in histories)
            ReadLaterItem(
              id: history.id,
              title: history.title,
              cover: history.cover,
              type: history.type,
              time: history.time,
            ),
        ];
        for (final history in histories) {
          HistoryManager().addHistory(history);
        }
        // Cache decoded images so the test exercises rendering without HTTP.
        for (final comic in <Comic>[...histories, ...readLater]) {
          final provider = findImageProvider(comic)!;
          final pixels = await tester.runAsync(
            () => createTestImage(width: 20, height: 30),
          );
          if (provider is CachedImageProvider ||
              provider is HistoryImageProvider) {
            PaintingBinding.instance.imageCache.putIfAbsent(
              provider is HistoryImageProvider
                  ? provider.forCover(255, 377)
                  : (provider as CachedImageProvider).forCover(98, 136),
              () => OneFrameImageStreamCompleter(
                SynchronousFuture(ImageInfo(image: pixels!.clone())),
              ),
            );
          }
          PaintingBinding.instance.imageCache.putIfAbsent(
            provider,
            () => OneFrameImageStreamCompleter(
              SynchronousFuture(ImageInfo(image: pixels!)),
            ),
          );
        }
        final navigatorKey = GlobalKey<NavigatorState>();
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: navigatorKey,
            home: const Scaffold(body: HomePage()),
          ),
        );
        await tester.pumpAndSettle();
        await ReadLaterManager().addMultiple(readLater);
        await tester.pumpAndSettle();
        final tiles = find.byWidgetPredicate(
          (w) => w is ComicTile || w is SimpleComicTile,
        );
        expect(tiles, findsNWidgets(histories.length * 2));

        for (final index in [0, histories.length]) {
          final tile = tiles.at(index);
          final hero = tester.widget<Hero>(
            find.descendant(of: tile, matching: find.byType(Hero)),
          );
          final widget = tester.widget(tile);
          final comic = widget is ComicTile
              ? widget.comic
              : (widget as SimpleComicTile).comic;
          navigatorKey.currentState!.push(
            MaterialPageRoute<void>(
              builder: (_) => Scaffold(
                body: Hero(
                  tag: hero.tag,
                  child: AnimatedImage(image: findImageProvider(comic)!),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          navigatorKey.currentState!.pop();
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(
            find.descendant(of: tiles, matching: find.bySubtype<RawImage>()),
            findsNWidgets(histories.length * 2),
          );
        }

        await ReadLaterManager().clearAll();
        await tester.pumpAndSettle();
        expect(find.byType(ComicTile), findsNWidgets(histories.length));
        expect(find.byType(SimpleComicTile), findsNothing);
        for (final history in histories) {
          final saved = HistoryManager().find(history.id, history.type)!;
          expect(saved.cover, history.cover);
          expect(saved.page, 2);
        }
        expect(tester.takeException(), isNull);
      },
    );
  }
}
