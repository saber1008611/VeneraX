import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/cache_manager.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/favorites.dart';
import 'package:venera/foundation/history.dart';
import 'package:venera/foundation/image_provider/reader_image.dart';
import 'package:venera/foundation/js_engine.dart';
import 'package:venera/foundation/local.dart';
import 'package:venera/foundation/res.dart';
import 'package:venera/pages/reader/reader.dart';
import 'package:venera/pages/settings/settings_page.dart';
import 'package:venera/utils/translations.dart';

import 'package:venera/features/webdav_library/webdav_library_source.dart';
import 'package:venera/network/remote_storage/remote_storage.dart';
import 'fake_library_store.dart';

const _sourceKey = 'continuous_chapter_jump_test';
const _comicId = 'sample-comic';
const _chapters = ComicChapters({
  'ep1': 'Chapter 1',
  'ep2': 'Chapter 2',
  'ep3': 'Chapter 3',
});
const _pageCounts = {'ep1': 2, 'ep2': 3, 'ep3': 4};
const _colors = [Color(0xFFF44336), Color(0xFF4CAF50), Color(0xFF2196F3)];

class _PageFile implements File {
  _PageFile(this.path, this.bytes);

  @override
  final String path;
  final Uint8List bytes;

  @override
  Future<bool> exists() async => true;

  @override
  Future<Uint8List> readAsBytes() async => bytes;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _PlatformFiles extends IOOverrides {}

List<String> _images(String ep) => [
  for (var page = 1; page <= _pageCounts[ep]!; page++)
    'file://chapter-jump-$ep-$page.png',
];

ComicSource _source(Completer<void> pending, List<String?> requests) =>
    ComicSource(
      'Chapter jump test',
      _sourceKey,
      null,
      null,
      null,
      null,
      const [],
      null,
      null,
      null,
      null,
      (id, ep) async {
        requests.add(ep);
        if (ep == 'ep3') await pending.future;
        return Res(_images(ep!));
      },
      null,
      null,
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
  late Directory temp;

  setUpAll(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    temp = Directory.systemTemp.createTempSync('reader-chapter-jump-');
    App.dataPath = temp.path;
    App.cachePath = '${temp.path}/cache';
    await appdata.init();
    await AppTranslation.init();
    await CacheManager().ready;
    await JsEngine().init();
    await ComicSourceManager().init();
    await LocalManager().init();
    await HistoryManager().init();
    await LocalFavoritesManager().init();
    debugDefaultTargetPlatformOverride = null;
  });

  tearDownAll(() async {
    await appdata.saveData(false);
    LocalFavoritesManager().close();
    HistoryManager().close();
    LocalManager().close();
    JsEngine().dispose();
    debugDefaultTargetPlatformOverride = null;
    final parent = Directory.systemTemp.absolute.path;
    if (!temp.absolute.path.startsWith('$parent${Platform.pathSeparator}')) {
      throw StateError('Test directory must remain inside system temp');
    }
    await CacheManager.instance?.close();
    CacheManager.instance = null;
    temp.deleteSync(recursive: true);
  });

  Future<History> openReader(
    WidgetTester tester,
    String mode,
    Completer<void> pending,
    List<String?> requests, {
    bool adaptive = false,
    int initialChapter = 2,
    int initialPage = 1,
    Size imageSize = const Size(430, 900),
    Map<String, Uint8List>? encodedPages,
  }) async {
    appdata.settings['language'] = 'en-US';
    appdata.settings['readerMode'] = mode;
    appdata.settings['adaptiveReading'] = adaptive;
    appdata.settings['adaptivePagedMode'] = 'galleryRightToLeft';
    appdata.settings['showChapterComments'] = false;
    appdata.settings['showPageNumberInReader'] = true;
    appdata.settings['enableContinuousChapterReading'] = true;
    appdata.settings['enableClockAndBatteryInfoInReader'] = false;
    appdata.settings['enableTurnPageByVolumeKey'] = false;
    appdata.settings['autoRemoveFromReadLater'] = false;
    appdata.settings['enablePageAnimation'] = false;
    appdata.settings['limitImageWidth'] = false;
    appdata.settings['readerCenterPageOnTurn'] = false;
    appdata.settings['readerPageSpacing'] = 0.0;
    tester.view.physicalSize = const Size(430, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final source = _source(pending, requests);
    ComicSourceManager().add(source);
    for (var chapter = 1; chapter <= 3; chapter++) {
      final images = _images('ep$chapter');
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(_colors[chapter - 1], ui.BlendMode.src);
      final picture = recorder.endRecording();
      final pixels = await tester.runAsync(
        () =>
            picture.toImage(imageSize.width.toInt(), imageSize.height.toInt()),
      );
      picture.dispose();
      if (encodedPages != null) {
        final bytes = await tester.runAsync(
          () => pixels!.toByteData(format: ui.ImageByteFormat.png),
        );
        for (final image in images) {
          encodedPages[image] = bytes!.buffer.asUint8List();
        }
      }
      for (var page = 1; page <= images.length; page++) {
        // A URL keeps its own artwork even if the caller uses a wrong chapter.
        for (var callerChapter = 1; callerChapter <= 3; callerChapter++) {
          for (final resize in [false, true]) {
            final provider = ReaderImageProvider(
              images[page - 1],
              _sourceKey,
              _comicId,
              'ep$callerChapter',
              page,
              enableResize: resize,
              preferRaw: resize,
              decodeMaxWidth: 430,
            );
            PaintingBinding.instance.imageCache.putIfAbsent(
              provider,
              () => OneFrameImageStreamCompleter(
                SynchronousFuture(ImageInfo(image: pixels!.clone())),
              ),
            );
          }
        }
      }
      pixels!.dispose();
    }
    final history = History.fromMap({
      'id': _comicId,
      'type': source.intKey,
      'title': 'Chapter jump test',
      'ep': initialChapter,
      'page': initialPage,
    });
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        home: Scaffold(
          body: RepaintBoundary(
            key: const ValueKey('chapter-jump-paint'),
            child: Reader(
              type: ComicType(source.intKey),
              cid: _comicId,
              name: 'Chapter jump test',
              chapters: _chapters,
              history: history,
              initialChapter: initialChapter,
              initialPage: initialPage,
              author: '',
              tags: const [],
            ),
          ),
        ),
      ),
    );
    // The pending next-chapter loader keeps its progress indicator animating.
    for (var frame = 0; frame < (adaptive ? 20 : 5); frame++) {
      if (adaptive) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
      await tester.pump(const Duration(milliseconds: 100));
    }
    return history;
  }

  Future<void> closeReader(WidgetTester tester, History history) async {
    await tester.pumpWidget(const SizedBox());
    // Drain native history writes and their fake-clock polling.
    var saved = false;
    unawaited(
      HistoryManager().addHistoryAsync(history).then((_) => saved = true),
    );
    for (var i = 0; i < 500 && !saved; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 25));
    }
    expect(saved, isTrue, reason: 'Reader history writes did not settle');
    await tester.pump(const Duration(minutes: 2));
    ComicSourceManager().remove(_sourceKey);
  }

  Future<Color> centerPixel(WidgetTester tester) async {
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(const ValueKey('chapter-jump-paint')),
    );
    return (await tester.runAsync(() async {
      final image = await boundary.toImage();
      final pixels = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final offset = ((image.height ~/ 2) * image.width + image.width ~/ 2) * 4;
      final color = Color.fromARGB(
        pixels!.getUint8(offset + 3),
        pixels.getUint8(offset),
        pixels.getUint8(offset + 1),
        pixels.getUint8(offset + 2),
      );
      image.dispose();
      return color;
    }))!;
  }

  Future<void> checkFirstHoldAfterFling(WidgetTester tester) async {
    final pending = Completer<void>();
    final history = await openReader(tester, 'continuousTopToBottom', pending, []);
    try {
      appdata.settings['enableLongPressToZoom'] = true;
      final dynamic strip = tester.state(find.byWidgetPredicate(
        (w) => w.runtimeType.toString() == '_ContinuousMode',
      ));
      await tester.flingFrom(
        const Offset(215, 680), const Offset(0, -220), 1200,
      );
      await tester.pump(const Duration(milliseconds: 320));
      const center = Offset(215, 450);
      final hold = await tester.startGesture(center);
      await tester.pump(const Duration(milliseconds: 255));
      expect(strip.isLongPressing, isTrue);
      await tester.pump(const Duration(milliseconds: 400));
      expect(strip.photoViewController.scale, closeTo(1.75, .02));
      await hold.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(strip.isLongPressing, isFalse);
      expect(strip.photoViewController.scale, closeTo(1, .02));
    } finally {
      pending.complete();
      await closeReader(tester, history);
    }
  }

  testWidgets('reader modes and chapter jumps preserve artwork and position', (
    tester,
  ) async {
    // Keep the native history worker in one widget-test clock.
    await checkFirstHoldAfterFling(tester);
    {
      final pending = Completer<void>();
      appdata.settings['autoPageTurningMode'] = 'page';
      final history = await openReader(
        tester,
        'continuousTopToBottom',
        pending,
        [],
      );
      try {
        final dynamic reader = tester.state(find.byType(Reader));
        final dynamic scaffold = tester.state(
          find.byWidgetPredicate(
            (w) => w.runtimeType.toString() == '_ReaderScaffold',
          ),
        );
        final position = tester
            .widget<CustomScrollView>(
              find.byWidgetPredicate(
                (w) =>
                    w is CustomScrollView &&
                    w.controller is ReaderScrollController,
              ),
            )
            .controller!
            .position;
        final start = position.pixels;
        scaffold.openOrClose();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.longPress(find.byIcon(Icons.timer_outlined));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.runAsync(() async {
          await tester.tap(find.text('Scroll'));
          await tester.pump();
          await appdata.saveData(false);
        });
        for (int i = 0; i < 80; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(reader.autoScrollRunning, isTrue);
        expect(position.pixels, greaterThan(start + 10));
        scaffold.openOrClose();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        final paused = position.pixels;
        await tester.tap(find.byIcon(Icons.timer));
        await tester.pump(const Duration(seconds: 1));
        expect(reader.autoScrollRunning, isFalse);
        expect(position.pixels, closeTo(paused, 1));
      } finally {
        appdata.settings['autoPageTurningMode'] = 'page';
        pending.complete();
        await closeReader(tester, history);
      }
    }
    for (final mode in [
      'continuousLeftToRight',
      'continuousRightToLeft',
      'continuousTopToBottom',
    ]) {
      final pending = Completer<void>();
      final requests = <String?>[];
      final history = await openReader(tester, mode, pending, requests);
      try {
        final dynamic reader = tester.state(find.byType(Reader));
        final dynamic scaffold = tester.state(
          find.byWidgetPredicate(
            (widget) => widget.runtimeType.toString() == '_ReaderScaffold',
          ),
        );
        expect(reader.chapter, 2, reason: mode);
        expect(requests, containsAll(['ep1', 'ep2', 'ep3']), reason: mode);
        expect(await centerPixel(tester), _colors[1], reason: mode);
        if (mode == 'continuousTopToBottom') {
          final view = tester.widget<CustomScrollView>(
            find.byWidgetPredicate(
              (w) =>
                  w is CustomScrollView &&
                  w.controller is ReaderScrollController,
            ),
          );
          final position = view.controller!.position;
          Future<double> wheel(double speed) async {
            appdata.settings['readerScrollSpeed'] = speed;
            final before = position.pixels;
            await tester.sendEventToBinding(
              const PointerScrollEvent(
                position: Offset(215, 450),
                scrollDelta: Offset(0, 80),
              ),
            );
            await tester.pump();
            for (var i = 0; i < 60; i++) {
              await tester.pump(const Duration(milliseconds: 16));
            }
            return position.pixels - before;
          }

          expect(await wheel(.5), closeTo(40, 1));
          expect(await wheel(2), closeTo(160, 1));
          appdata.settings['readerScrollSpeed'] = 1.0;
          position.jumpTo(0);
          await tester.pump();
        }
        scaffold.openOrClose();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(
          find.byIcon(scaffold.isReversed ? Icons.last_page : Icons.first_page),
        );
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump();
        expect(reader.chapter, 1, reason: mode);
        expect(await centerPixel(tester), _colors[0], reason: mode);

        pending.complete();
        await tester.pumpAndSettle();
        expect(find.text('Chapter 1'), findsOneWidget, reason: mode);
        expect(await centerPixel(tester), _colors[0], reason: mode);
        expect(reader.images, _images('ep1'), reason: mode);
        expect(reader.maxPage, 2, reason: mode);
        expect(history.ep, 1, reason: mode);
        expect(history.maxPage, 2, reason: mode);

        await tester.tap(
          find.byIcon(scaffold.isReversed ? Icons.first_page : Icons.last_page),
        );
        await tester.pumpAndSettle();
        expect(find.text('Chapter 2'), findsOneWidget, reason: mode);
        expect(await centerPixel(tester), _colors[1], reason: mode);
        expect(reader.images, _images('ep2'), reason: mode);
        expect(reader.maxPage, 3, reason: mode);
        expect(history.ep, 2, reason: mode);
        expect(history.maxPage, 3, reason: mode);

        expect(reader.toPrevChapter(toLastPage: true), isTrue, reason: mode);
        await tester.pumpAndSettle();
        expect(await centerPixel(tester), _colors[0], reason: mode);
        expect(reader.images, _images('ep1'), reason: mode);
        expect(reader.page, 2, reason: mode);
        expect(history.ep, 1, reason: mode);
        expect(history.page, 2, reason: mode);
        expect(history.maxPage, 2, reason: mode);
        // The status pill paints the page number once, without a second outline.
        final row = find.byKey(const ValueKey('reader-status-row'));
        expect(row, findsOneWidget);
        expect(
          find.descendant(of: row, matching: find.textContaining(' : 2/2')),
          findsOneWidget,
          reason: mode,
        );
        expect(reader.toNextChapter(), isTrue, reason: mode);
        await tester.pumpAndSettle();
        expect(reader.page, 1, reason: mode);
        expect(
          find.descendant(of: row, matching: find.textContaining(' : 1/3')),
          findsOneWidget,
          reason: mode,
        );
        expect(requests, hasLength(3), reason: 'Loaded chapters stay cached');
        expect(tester.takeException(), isNull, reason: mode);
      } finally {
        if (!pending.isCompleted) pending.complete();
        await closeReader(tester, history);
      }
    }
    // Keep the native history worker in this same widget-test clock.
    final files = <String, Uint8List>{};
    final platformFiles = IOOverrides.current ?? _PlatformFiles();
    await IOOverrides.runZoned(
      () async {
        for (final (size, expectedMode) in [
          (const Size(300, 900), ReaderMode.continuousTopToBottom),
          (const Size(600, 900), ReaderMode.galleryRightToLeft),
        ]) {
          final pending = Completer<void>()..complete();
          final requests = <String?>[];
          final history = await openReader(
            tester,
            'galleryLeftToRight',
            pending,
            requests,
            adaptive: true,
            initialChapter: 3,
            initialPage: 3,
            imageSize: size,
            encodedPages: files,
          );
          try {
            final dynamic reader = tester.state(find.byType(Reader));
            expect(reader.isLoading, isFalse);
            expect(reader.mode, expectedMode);
            expect(reader.pageImageRange.$1, 2);
            final dynamic scaffold = tester.state(
              find.byWidgetPredicate(
                (widget) => widget.runtimeType.toString() == '_ReaderScaffold',
              ),
            );
            scaffold.openOrClose();
            scaffold.openSetting();
            await tester.pump();
            await tester.pumpAndSettle();
            final settings = tester.widget<ReaderSettings>(
              find.byType(ReaderSettings),
            );
            if (expectedMode == ReaderMode.continuousTopToBottom) {
              await tester.enterText(
                find.byType(TextField),
                'Spacing between pages',
              );
              await tester.pumpAndSettle();
              await tester.tap(
                find.byKey(
                  const ValueKey('settings-result-Spacing between pages'),
                ),
              );
              await tester.pumpAndSettle();
              expect(
                find
                    .widgetWithText(ListTile, 'Spacing between pages')
                    .hitTestable(),
                findsOneWidget,
              );
              appdata.settings['enableContinuousChapterReading'] = false;
              settings.onChanged!('enableContinuousChapterReading');
              await tester.pumpAndSettle();
              await tester.tap(find.byTooltip('Back').hitTestable().last);
              await tester.pumpAndSettle();
              expect(find.byType(ReaderSettings), findsNothing);
              scaffold.openOrClose();
              await tester.pumpAndSettle();
              final scroll = tester.state<ScrollableState>(
                find
                    .descendant(
                      of: find.byType(CustomScrollView).hitTestable().first,
                      matching: find.byType(Scrollable),
                    )
                    .first,
              );
              scroll.position.jumpTo(scroll.position.minScrollExtent);
              await tester.pumpAndSettle();
              expect(await centerPixel(tester), _colors[2]);
              expect(reader.chapter, 3);
              expect(reader.page, 1);
              reader.toPage(3);
              await tester.pumpAndSettle();
            }
            appdata.settings['adaptiveReading'] = false;
            appdata.settings['readerMode'] = 'galleryLeftToRight';
            settings.onChanged!('readerMode');
            await tester.pumpAndSettle();
            expect(reader.mode, ReaderMode.galleryLeftToRight);
            expect(requests.where((chapter) => chapter == 'ep3'), hasLength(1));
            expect(reader.pageImageRange.$1, 2);
            expect(history.page, 3);
            expect(reader.toChapter(2), isTrue);
            await tester.pumpAndSettle();
            expect(reader.images, _images('ep2'));
            expect(reader.mode, ReaderMode.galleryLeftToRight);
            expect(history.ep, 2);
            expect(tester.takeException(), isNull);
          } finally {
            await closeReader(tester, history);
          }
        }
      },
      createFile: (path) => files.containsKey(path)
          ? _PageFile(path, files[path]!)
          : platformFiles.createFile(path),
    );
    // Exercise a real cloud directory listing and the reader handoff, with
    // different pixel colours for the two works and no external network.
    const key = 'remote_library_transition_test';
    final engine = WebDavLibraryEngine(
      library: const RemoteLibrary(
        id: 'fixture',
        sourceKey: key,
        accountId: 'fake-account',
        directories: ['/root/'],
        name: 'Test',
        autoRefresh: false,
      ),
      store: FakeLibraryStore({
        '/root/': [
          for (final title in ['A', 'B'])
            RemoteEntry(name: title, path: '/root/$title/', isDirectory: true),
        ],
        for (final title in ['A', 'B'])
          '/root/$title/': [
            RemoteEntry(
              name: '1.png',
              path: '/root/$title/1.png',
              isDirectory: false,
              size: 50,
            ),
          ],
      }),
    );
    WebDavLibrarySource.coverPrefetchEnabled = false;
    WebDavLibraryEngines.replace(engine);
    final source = engine.create();
    ComicSourceManager().add(source);
    final works = (await engine.loadComicsInRoot('/root/', 1)).data;
    appdata.settings['adaptiveReading'] = false;
    appdata.settings['readerMode'] = 'continuousTopToBottom';
    for (var i = 0; i < 2; i++) {
      final work = works[i];
      final images = (await source.loadComicPages!(work.id, null)).data;
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(_colors[i], ui.BlendMode.src);
      final picture = recorder.endRecording();
      final pixels = await tester.runAsync(() => picture.toImage(430, 900));
      picture.dispose();
      final provider = ReaderImageProvider(
        images.first,
        key,
        work.id,
        '0',
        1,
        enableResize: true,
        preferRaw: true,
        decodeMaxWidth: 430,
      );
      PaintingBinding.instance.imageCache.putIfAbsent(
        provider,
        () => OneFrameImageStreamCompleter(
          SynchronousFuture(ImageInfo(image: pixels!)),
        ),
      );
    }
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        home: Scaffold(
          body: RepaintBoundary(
            key: const ValueKey('chapter-jump-paint'),
            child: ReaderWithLoading(
              id: works.first.id,
              sourceKey: key,
              detailsIfMultiple: true,
            ),
          ),
        ),
      ),
    );
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    final dynamic cloud = tester.state(find.byType(Reader));
    expect(cloud.cid, works.first.id);
    expect(await centerPixel(tester), _colors[0]);
    final oldHistory = cloud.history as History;
    final strip = tester.widget<CustomScrollView>(
      find.byWidgetPredicate(
        (w) => w is CustomScrollView && w.controller is ReaderScrollController,
      ),
    );
    strip.controller!.jumpTo(strip.controller!.position.maxScrollExtent);
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(cloud.cid, works.last.id);
    expect(cloud.history.id, works.last.id);
    expect(oldHistory.id, works.first.id);
    expect(await centerPixel(tester), _colors[1]);
    await closeReader(tester, cloud.history as History);
    ComicSourceManager().remove(key);
    WebDavLibraryEngines.remove(key);
    WebDavLibrarySource.resetCacheForTesting();
    WebDavLibrarySource.coverPrefetchEnabled = true;

    final pending = Completer<void>();
    final history = await openReader(
      tester,
      'galleryLeftToRight',
      pending,
      [],
      initialChapter: 3,
      initialPage: 3,
    );
    try {
      final dynamic reader = tester.state(find.byType(Reader));
      expect(reader.isLoading, isTrue);
      final dynamic scaffold = tester.state(
        find.byWidgetPredicate(
          (widget) => widget.runtimeType.toString() == '_ReaderScaffold',
        ),
      );
      scaffold.openOrClose();
      scaffold.openSetting();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final settings = tester.widget<ReaderSettings>(
        find.byType(ReaderSettings),
      );
      appdata.settings['readerMode'] = 'galleryRightToLeft';
      settings.onChanged!('readerMode');
      await tester.pump();
      pending.complete();
      await tester.pumpAndSettle();
      expect(reader.mode, ReaderMode.galleryRightToLeft);
      expect(reader.page, 3);
      expect(history.page, 3);
      expect(tester.takeException(), isNull);
    } finally {
      if (!pending.isCompleted) pending.complete();
      await closeReader(tester, history);
    }
  });
}
