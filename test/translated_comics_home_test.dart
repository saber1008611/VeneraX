import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_details_cache.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/image_translation/pre_translation_tasks.dart';
import 'package:venera/foundation/home_layout.dart';
import 'package:venera/foundation/image_translation/translation_store.dart';
import 'package:venera/pages/home_page.dart';
import 'package:venera/pages/translated_comics_page.dart';
import 'package:venera/utils/translations.dart';

void main() {
  late Directory tempDir;
  late String originalDataPath;
  late dynamic originalHomeSections;
  late dynamic originalEnabledComics;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await AppTranslation.init();
    originalDataPath = App.dataPath;
    originalHomeSections = appdata.settings['homeSections'];
    originalEnabledComics =
        appdata.implicitData['imageTranslationEnabledComics'];
    tempDir = await Directory.systemTemp.createTemp('venera-translated-home-');
    App.dataPath = tempDir.path;
    await TranslationStore().init();
  });

  tearDownAll(() async {
    TranslationStore().close();
    ComicDetailsCache().close();
    App.dataPath = originalDataPath;
    appdata.settings['homeSections'] = originalHomeSections;
    appdata.implicitData['imageTranslationEnabledComics'] =
        originalEnabledComics;
    await tempDir.delete(recursive: true);
  });

  setUp(() {
    TranslationStore().clearAll();
    appdata.implicitData['imageTranslationEnabledComics'] = {
      'pending@src': true,
    };
    appdata.settings['homeSections'] = [
      for (var section in kHomeSections)
        {'id': section.id, 'visible': section.id == 'translatedComics'},
    ];
    const chapter = TranslationChapterIdentity(
      scopePrefix: 'pageTranslation@2@auto>zh@src@comic@ch1@',
      sourceKey: 'src',
      comicId: 'comic',
      chapterId: 'ch1',
      sourceLang: 'auto',
      targetLang: 'zh',
      comicTitle: 'Comic',
      chapterTitle: 'Chapter 1',
    );
    TranslationStore().put(
      '${chapter.scopePrefix}page1',
      const [],
      chapter: chapter,
    );
  });

  test(
    'normalization appends the translated-comics section to old layouts',
    () {
      appdata.settings['homeSections'] = [
        {'id': 'history', 'visible': true},
      ];

      var layout = normalizeHomeLayout();

      expect(layout.map((item) => item.id), contains('translatedComics'));
      expect(
        layout.singleWhere((item) => item.id == 'translatedComics').visible,
        isTrue,
      );
    },
  );

  testWidgets('home opens the library and a long press offers re-translation', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(const MaterialApp(home: HomePage()));
    await tester.pump();

    expect(find.text('Translation Library'), findsOneWidget);

    await tester.tap(find.text('Translation Library'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(TranslatedComicsPage), findsOneWidget);
    expect(find.text('Comic'), findsOneWidget);
    expect(find.text('Translated'), findsOneWidget);
    expect(find.text('Not translated'), findsOneWidget);

    await tester.tap(find.text('Not translated'));
    await tester.pumpAndSettle();
    expect(find.text('pending'), findsOneWidget);
    await tester.tap(find.text('Translated'));
    await tester.pumpAndSettle();

    await tester.longPress(find.byType(ComicTile).first);
    await tester.pumpAndSettle();
    expect(find.text('Re-translate'), findsOneWidget);
    expect(find.text('Comic Translation'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('untranslated covers offer removal without any stored pages', (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: TranslatedComicsPage()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Not translated'));
    await tester.pumpAndSettle();
    await tester.longPress(find.byType(ComicTile).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove from translation library'));
    await tester.pumpAndSettle();
    expect(find.text('Confirm'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'home exposes progress and controls before the first stored page',
    (tester) async {
      final manager = PreTranslationTaskManager.instance;
      final task = PreTranslationTask(
        id: 'download',
        cid: 'pending',
        sourceKey: 'src',
        comicType: ComicType.fromKey('src'),
        title: 'Download book',
        localOnly: true,
        chapters: [
          PreTranslationChapter(eid: '0', title: 'One', total: 10, done: 3),
        ],
        createdAt: DateTime.now(),
      );
      manager.currentTasks.add(task);
      addTearDown(() => manager.currentTasks.remove(task));
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const MaterialApp(home: HomePage()));
      await tester.pumpAndSettle();
      expect(find.text('Download book'), findsNWidgets(2)); // Task and shelf title.
      expect(find.textContaining('30%'), findsOneWidget);
      expect(find.byTooltip('Stop translation'), findsOneWidget);
      expect(find.byTooltip('Remove from translation library'), findsOneWidget);
      expect(find.byType(SimpleComicTile), findsNWidgets(2));
      await tester.longPress(find.byType(SimpleComicTile).first);
      await tester.pumpAndSettle();
      expect(find.text('Stop translation'), findsOneWidget);
      expect(find.text('Remove from translation library'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  test('the library remembers the actual engine of each chapter', () {
    const chapter = TranslationChapterIdentity(
      scopePrefix: 'pageTranslation@3@ja>zh@src@comic@ch2@',
      sourceKey: 'src',
      comicId: 'comic',
      chapterId: 'ch2',
      sourceLang: 'ja',
      targetLang: 'zh',
    );
    TranslationStore().put(
      '${chapter.scopePrefix}p1@',
      const [],
      chapter: chapter,
    );
    expect(storedTranslationScopes('src', 'comic'), {
      'ch1': 'pageTranslation@2@auto>zh@src@comic@ch1@',
      'ch2': chapter.scopePrefix,
    });
  });

  testWidgets('home cover long press exposes the same menu', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: HomePage()));
    await tester.pumpAndSettle();
    await tester.longPress(find.byType(SimpleComicTile).first);
    await tester.pumpAndSettle();
    expect(find.text('Re-translate'), findsOneWidget);
    expect(find.text('Comic Translation'), findsNothing);
  });

  testWidgets('library page keeps comics matched by block rules', (
    tester,
  ) async {
    final previous = appdata.settings['blockedWords'];
    appdata.settings['blockedWords'] = ['Comic'];
    addTearDown(() => appdata.settings['blockedWords'] = previous);

    await tester.pumpWidget(const MaterialApp(home: TranslatedComicsPage()));
    await tester.pump();

    expect(find.text('Comic'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
