import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/cache_manager.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/js_engine.dart';
import 'package:venera/foundation/local.dart';
import 'package:flutter/services.dart';
import 'package:venera/pages/local_comics_page.dart';
import 'package:venera/features/webdav_library/local_folders.dart';
import 'package:venera/features/webdav_library/remote_library_runtime.dart';
import 'package:venera/features/webdav_library/webdav_library_source.dart';
import 'package:venera/pages/library_folder_tile.dart';
import 'package:venera/pages/remote_library_folder_page.dart';
import 'package:venera/pages/settings/settings_page.dart';
import 'package:venera/utils/translations.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  setUpAll(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    temp = Directory.systemTemp.createTempSync('library-empty-state-');
    App.dataPath = temp.path;
    App.cachePath = '${temp.path}/cache';
    await appdata.init();
    await AppTranslation.init();
    await CacheManager().ready;
    await JsEngine().init();
    await ComicSourceManager().init();
    await LocalManager().init();
    debugDefaultTargetPlatformOverride = null;
  });
  tearDownAll(() async {
    await appdata.saveData(false);
    WebDavLibrarySource.resetCacheForTesting();
    LocalManager().close();
    JsEngine().dispose();
    debugDefaultTargetPlatformOverride = null;
    await CacheManager.instance?.close();
    CacheManager.instance = null;
    temp.deleteSync(recursive: true);
  });
  setUp(() => appdata.settings['language'] = 'en-US');

  testWidgets(
    'Import opens just the directory picker and cancellation keeps the library empty',
    (tester) async {
      await tester.pumpWidget(const MaterialApp(home: LocalComicsPage()));
      await tester.pumpAndSettle();
      expect(find.text('Your library is empty'), findsOneWidget);
      const channel = MethodChannel('plugins.flutter.io/file_selector');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.tap(find.widgetWithText(FilledButton, 'Import'));
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pumpAndSettle();
      expect(calls, ['getDirectoryPath']);
      expect(find.text('Your library is empty'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  testWidgets(
    'a selected directory opens the shared folder page and remains on Local',
    (tester) async {
      final dir = Directory('${temp.path}/offline-books')..createSync();
      Directory('${dir.path}/Series').createSync();
      final sources = ComicSourceManager();
      final previous = ComicSourceManager.runtimeSourceProvider;
      ComicSourceManager.runtimeSourceProvider = remoteLibraryComicSources;
      LocalFolders.entries.addListener(sources.refreshRuntimeSources);
      const channel = MethodChannel('plugins.flutter.io/file_selector');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'getDirectoryPath');
        return dir.path;
      });
      addTearDown(() async {
        messenger.setMockMethodCallHandler(channel, null);
        for (final folder in LocalFolders.entries.value) {
          await LocalFolders.remove(folder);
        }
        LocalFolders.entries.removeListener(sources.refreshRuntimeSources);
        ComicSourceManager.runtimeSourceProvider = previous;
        sources.refreshRuntimeSources();
      });
      await tester.pumpWidget(const MaterialApp(home: LocalComicsPage()));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await pickLocalFolder(tester.element(find.byType(LocalComicsPage)));
        // Complete real directory IO before returning to the fake widget clock.
        final key = LocalFolders.entries.value.single.library.sourceKey;
        final page = await WebDavLibraryEngines.find(
          key,
        )!.loadComicsInRoot('/', 1);
        expect(page.data.single.title, 'Series');
      });
      await tester.pumpAndSettle();
      expect(find.byType(RemoteLibraryFolderPage), findsOneWidget);
      expect(find.text('Series'), findsOneWidget);
      expect(find.text('offline-books'), findsOneWidget);
      Navigator.of(tester.element(find.byType(RemoteLibraryFolderPage))).pop();
      await tester.pumpAndSettle();
      expect(find.byType(LibraryFolderTile), findsOneWidget);
      expect(find.text('offline-books'), findsOneWidget);
      expect(find.text('Your library is empty'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
    variant: const TargetPlatformVariant({TargetPlatform.windows}),
  );

  testWidgets('empty category and query can return to the full library', (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: LocalComicsPage()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Downloaded'));
    await tester.pumpAndSettle();
    expect(find.text('No comics in this category'), findsOneWidget);
    await tester.tap(find.text('Show all comics'));
    await tester.pumpAndSettle();
    expect(find.text('Your library is empty'), findsOneWidget);
    await tester.tap(find.byTooltip('Search'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'missing');
    await tester.pumpAndSettle();
    expect(find.text('No matching comics'), findsOneWidget);
    await tester.tap(find.text('Show all comics'));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(find.text('Your library is empty'), findsOneWidget);
  });

  testWidgets('library keeps comics matched by block rules', (tester) async {
    final previous = appdata.settings['blockedWords'];
    appdata.settings['blockedWords'] = ['Blocked'];
    final comic = LocalComic(
      id: '1',
      title: 'Blocked Title',
      subtitle: '',
      tags: const [],
      directory: '',
      chapters: null,
      cover: '',
      comicType: ComicType.local,
      downloadedChapters: const [],
      createdAt: DateTime(2026),
    );
    await LocalManager().add(comic);
    addTearDown(() {
      LocalManager().removeComic(comic);
      appdata.settings['blockedWords'] = previous;
    });

    await tester.pumpWidget(const MaterialApp(home: LocalComicsPage()));
    await tester.pump();

    expect(find.text('Blocked Title'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  for (final language in ['en-US', 'zh-CN', 'zh-TW']) {
    testWidgets(
      'download concurrency explanations fit narrow large text in $language',
      (tester) async {
        appdata.settings['language'] = language;
        tester.view.physicalSize = const Size(320, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(1.5)),
              child: child!,
            ),
            home: const Scaffold(
              body: DataSyncSettings(storageOnly: true, section: 'Downloads'),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.text(
            'Images downloaded at once within each comic. Reduce this if the source limits requests.'
                .tl,
          ),
          findsOneWidget,
        );
        expect(
          find.text(
            'Comics downloaded at once per source. Different sources run in parallel.'
                .tl,
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }
}
