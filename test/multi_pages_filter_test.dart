import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/pages/comic_source_page.dart';
import 'package:venera/pages/explore_page.dart';
import 'package:venera/pages/settings/settings_page.dart';
import 'package:venera/utils/translations.dart';

ComicSource _source(int i, {List<String> titles = const []}) => ComicSource(
  'Source $i',
  'filter_test_$i',
  null,
  null,
  null,
  null,
  [
    for (final title in titles)
      ExplorePageData(
        title,
        ExplorePageType.multiPageComicList,
        null,
        null,
        null,
        null,
      ),
  ],
  const SearchPageData(null, null, null),
  null,
  null,
  null,
  null,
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
  final registered = <String>[];

  setUpAll(() async {
    await AppTranslation.init();
    temp = Directory.systemTemp.createTempSync('multi-pages-filter-');
    App.dataPath = temp.path;
  });

  tearDownAll(() {
    try {
      temp.deleteSync(recursive: true);
    } catch (_) {}
  });

  setUp(() => appdata.settings['languageFilterSources'] = []);

  tearDown(() {
    for (final key in registered) {
      ComicSourceManager().remove(key);
    }
    registered.clear();
  });

  // Closing the page saves settings with real file IO.
  Future<void> settleWrites(WidgetTester tester) async {
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 25));
    }
  }

  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(400, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: App.rootNavigatorKey,
        home: Scaffold(body: setLanguageFilterSourcesWidget()),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('cloud libraries stay registered but out of source and explore UI', (
    tester,
  ) async {
    final manager = ComicSourceManager();
    final previous = ComicSourceManager.runtimeSourceProvider;
    final saved = appdata.settings['explore_pages'];
    addTearDown(() {
      ComicSourceManager.runtimeSourceProvider = previous;
      manager.refreshRuntimeSources();
      appdata.settings['explore_pages'] = saved;
    });

    // The manager tracks native keys, including older libraries without
    // any naming convention. One library shares an online source's title.
    final cloud = _source(41, titles: ['Cloud folder', 'Shared']);
    final extra = _source(42, titles: ['New library']);
    final script = _source(43, titles: ['Shared', 'Online only']);
    final runtime = [cloud];
    ComicSourceManager.runtimeSourceProvider = () => runtime;
    manager.refreshRuntimeSources();
    expect(manager.add(script), isTrue);
    registered.add(script.key);
    runtime.add(extra);
    manager.refreshRuntimeSources();
    expect(manager.scriptSources, [script]);
    expect(ComicSource.find(cloud.key), same(cloud));
    expect(ComicSource.fromIntKey(extra.intKey), same(extra));
    appdata.settings['explore_pages'] = ['Cloud folder', 'Shared'];

    await tester.pumpWidget(const MaterialApp(home: ComicSourcePage()));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey(script.key)), findsOneWidget);
    expect(find.byKey(ValueKey(cloud.key)), findsNothing);
    expect(find.byKey(ValueKey(extra.key)), findsNothing);

    await tester.pumpWidget(MaterialApp(
      home: NaviPane(
        paneItems: const [
          PaneItemEntry(label: 'Browse', icon: Icons.home, activeIcon: Icons.home),
        ],
        initialPage: 0,
        onPageChanged: (_) {},
        observer: NaviObserver(),
        navigatorKey: GlobalKey<NavigatorState>(),
        pageBuilder: (_) => const ExplorePage(),
      ),
    ));
    await tester.pumpAndSettle();
    final tabs = tester.widget<AppTabBar>(find.byType(AppTabBar)).tabs;
    expect(tabs.map((tab) => tab.key), [const Key('Shared'), const Key('Online only')]);

    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.rootNavigatorKey,
      home: Scaffold(body: setExplorePagesWidget()),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Shared'), findsOneWidget);
    expect(find.textContaining('Cloud folder'), findsNothing);
    expect(find.textContaining('New library'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await settleWrites(tester);
    expect(appdata.settings['explore_pages'], ['Shared']);
  });

  testWidgets('empty list without sources shows no add button', (
    tester,
  ) async {
    await open(tester);
    expect(find.text('No items'.tl), findsOneWidget);
    expect(find.widgetWithText(TextButton, 'Add'.tl), findsNothing);
    expect(find.byIcon(Icons.add), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await settleWrites(tester);
  });

  testWidgets('long add dialog keeps its buttons on screen', (tester) async {
    for (var i = 0; i < 40; i++) {
      final source = _source(i);
      expect(ComicSourceManager().add(source), isTrue);
      registered.add(source.key);
    }
    await open(tester);
    expect(find.text('No items'.tl), findsOneWidget);

    // The button in the middle of the empty page.
    await tester.tap(find.byIcon(Icons.add).last);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    await tester.tap(find.byType(CheckboxListTile).first);
    await tester.pump();
    final confirm = find.descendant(
      of: find.byType(Dialog),
      matching: find.byType(FilledButton),
    );
    expect(tester.getRect(confirm).bottom, lessThanOrEqualTo(700));

    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(find.text('No items'.tl), findsNothing);
    expect(find.text('Source 0'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await settleWrites(tester);
    expect(appdata.settings['languageFilterSources'], ['filter_test_0']);
  });
}
