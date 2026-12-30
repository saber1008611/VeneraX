import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/res.dart';
import 'package:venera/pages/explore_page.dart';
import 'package:venera/pages/filter_choices.dart';
import 'package:venera/utils/translations.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await AppTranslation.init();
    App.dataPath = Directory.systemTemp
        .createTempSync('explore-swipe-qa-')
        .path;
  });

  testWidgets(
    'tablet swipe then immediate filter tap cannot target the previous source',
    (t) async {
      t.view.physicalSize = const Size(1100, 800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final oldLoad = Completer<Res<List<Comic>>>();
      final calls = <String, List<List<String>>>{'A': [], 'B': [], 'C': []};
      final titles = ['Swipe A', 'Swipe B', 'Swipe C'];
      for (final id in ['A', 'B', 'C']) {
        final source = _source(id, 'Swipe $id', (page, options) {
          calls[id]!.add([...options]);
          if (id == 'A' && calls['A']!.length == 2) return oldLoad.future;
          return Future.value(Res(<Comic>[], subData: 1));
        });
        expect(ComicSourceManager().add(source), isTrue);
      }
      appdata.settings['explore_pages'] = titles;
      await t.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: InkRipple.splashFactory),
          navigatorKey: App.rootNavigatorKey,
          home: NaviPane(
            paneItems: const [
              PaneItemEntry(
                label: 'Browse',
                icon: Icons.home,
                activeIcon: Icons.home,
              ),
            ],
            initialPage: 0,
            onPageChanged: (_) {},
            observer: NaviObserver(),
            navigatorKey: GlobalKey<NavigatorState>(),
            pageBuilder: (_) => const ExplorePage(),
          ),
        ),
      );
      await t.pumpAndSettle();

      final filter = find.byIcon(Icons.filter_list);
      final sheet = find.byType(BottomSheet);
      final tabView = find.byType(TabBarView);
      TabController getTab() => t.widget<TabBarView>(tabView).controller!;
      Future<void> frames() async {
        // Advance the actual ballistic scroll and subsequent sheet animation,
        // not just one large fake-time jump while an old list load is pending.
        for (var i = 0; i < 45; i++) {
          await t.pump(const Duration(milliseconds: 16));
        }
      }

      void expectSheet(String id) {
        expect(sheet, findsOneWidget);
        expect(
          find.descendant(of: sheet, matching: find.text('Swipe $id')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: sheet,
            matching: find.widgetWithText(FilterPill, '$id option'),
          ),
          findsOneWidget,
        );
        for (final other in ['A', 'B', 'C'].where((v) => v != id)) {
          expect(
            find.descendant(
              of: sheet,
              matching: find.widgetWithText(FilterPill, '$other option'),
            ),
            findsNothing,
            reason: 'Old source $other choices leaked into current source $id',
          );
        }
      }

      Future<void> open() async {
        await t.tap(filter);
        var waitMs = 0;
        while (sheet.evaluate().isEmpty && waitMs < 800) {
          await t.pump(const Duration(milliseconds: 16));
          waitMs += 16;
        }
        expect(
          sheet,
          findsOneWidget,
          reason: 'one tap must open the settled source within 800ms',
        );
        print('FILTER opening delay $waitMs ms');
        await t.pump(const Duration(milliseconds: 350));
        await t.pump();
      }

      Future<void> apply(String id) async {
        await t.tap(find.widgetWithText(FilterPill, '$id option'));
        await t.pump();
        await t.tap(find.text('应用'.tl));
        await frames();
        expect(sheet, findsNothing);
      }

      Future<void> swipeAndOpen({
        required bool forward,
        required int destination,
      }) async {
        final originalIndex = getTab().index;
        final size = t.getSize(tabView);
        final drag = await t.startGesture(t.getCenter(tabView));
        await drag.moveBy(Offset(forward ? -45 : 45, 0));
        await t.pump();
        await drag.moveBy(Offset((forward ? -1 : 1) * size.width * .74, 0));
        await t.pump(const Duration(milliseconds: 16));
        // This is the real TabBarView drag path: the new page is already
        // mostly visible but the selected integer updates only on ScrollEnd.
        expect(getTab().animation!.value.round(), destination);
        expect(
          getTab().index,
          originalIndex,
          reason: 'Must exercise pre-ScrollEnd selection',
        );
        await drag.up();
        // Deliberately no pump between release and opening; this used to dispatch
        // through NaviPane's deferred old floating button closure.
        await open();
        print(
          'SWIPE target=$destination index=${getTab().index} position=${getTab().animation!.value} sheet=${sheet.evaluate().length}',
        );
      }

      await open();
      expectSheet('A');
      await apply('A');
      expect(calls['A']!.last, ['1']);
      expect(oldLoad.isCompleted, isFalse);

      await swipeAndOpen(forward: true, destination: 1);
      expectSheet('B');
      await apply('B');
      expect(calls['B']!.last, ['1']);

      // Stale request resolves after the user has already switched source.
      oldLoad.complete(Res(<Comic>[], subData: 1));
      await frames();
      await open();
      expectSheet('B');
      expect(
        t
            .widget<FilterPill>(find.widgetWithText(FilterPill, 'B option'))
            .active,
        isTrue,
      );
      await t.tap(find.text('应用'.tl));
      await frames();

      await swipeAndOpen(forward: true, destination: 2);
      expectSheet('C');
      await t.tap(find.text('应用'.tl));
      await frames();
      await swipeAndOpen(forward: false, destination: 1);
      expectSheet('B');
      expect(
        t
            .widget<FilterPill>(find.widgetWithText(FilterPill, 'B option'))
            .active,
        isTrue,
      );
      await t.tap(find.text('应用'.tl));
      await frames();
      await swipeAndOpen(forward: false, destination: 0);
      expectSheet('A');
      expect(
        t
            .widget<FilterPill>(find.widgetWithText(FilterPill, 'A option'))
            .active,
        isTrue,
      );
      await t.tap(find.text('应用'.tl));
      await frames();
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'animated cold/cached destinations never open the previous source',
    (t) async {
      t.view.physicalSize = const Size(1100, 800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      for (final id in ['R', 'S', 'T', 'U']) {
        expect(
          ComicSourceManager().add(
            _source(
              id,
              'Cold $id',
              (_, __) async => Res(<Comic>[], subData: 1),
              hasFilters: id != 'U',
            ),
          ),
          isTrue,
        );
      }
      appdata.settings['explore_pages'] = [
        'Cold R',
        'Cold S',
        'Cold T',
        'Cold U',
      ];
      await t.pumpWidget(_tabHost());
      await t.pumpAndSettle();
      final filter = find.byIcon(Icons.filter_list);
      final sheet = find.byType(BottomSheet);
      final tabView = find.byType(TabBarView);
      TabController controller() => t.widget<TabBarView>(tabView).controller!;
      VoidCallback oldTap() => t
          .widget<InkWell>(
            find.ancestor(of: filter, matching: find.byType(InkWell)).first,
          )
          .onTap!;
      void check(String id) {
        expect(
          find.descendant(of: sheet, matching: find.text('Cold $id')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: sheet,
            matching: find.widgetWithText(FilterPill, '$id option'),
          ),
          findsOneWidget,
        );
      }

      Future<void> close() async {
        await t.tap(find.text('应用'.tl));
        await t.pumpAndSettle();
        expect(sheet, findsNothing);
      }

      final rTap = oldTap();
      await t.tap(find.text('Cold T'));
      // Real tab-button navigation; invoke its previously painted callback
      // before the cold destination has mounted.
      rTap();
      expect(controller().indexIsChanging, isTrue);
      await t.pump(const Duration(milliseconds: 16));
      expect(sheet, findsNothing);
      await t.pumpAndSettle();
      expect(controller().index, 2);
      check('T');
      await close();

      final tTap = oldTap();
      await t.tap(find.text('Cold R'));
      tTap(); // the destination is already kept alive, but not stable
      expect(controller().indexIsChanging, isTrue);
      await t.pump(const Duration(milliseconds: 16));
      expect(sheet, findsNothing);
      await t.pumpAndSettle();
      check('R');
      await close();

      final stale = oldTap();
      await t.tap(find.text('Cold U'));
      stale();
      await t.pumpAndSettle();
      expect(sheet, findsNothing);
      expect(
        filter,
        findsNothing,
        reason:
            'a source without filters must not display a previous source action',
      );

      await t.tap(find.text('Cold T'));
      await t.pumpAndSettle();
      final tBeforeSettings = oldTap();
      appdata.settings['explore_pages'] = ['Cold R', 'Cold S'];
      tBeforeSettings();
      await t.pumpAndSettle();
      if (sheet.evaluate().isEmpty) {
        await t.tap(filter);
        await t.pumpAndSettle();
      }
      check('R');
      await close();
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets('bounce and a swift second swipe cancel an earlier queued tap', (
    t,
  ) async {
    t.view.physicalSize = const Size(1100, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    for (final id in ['E', 'F', 'G']) {
      expect(
        ComicSourceManager().add(
          _source(id, 'Fast $id', (_, __) async => Res(<Comic>[], subData: 1)),
        ),
        isTrue,
      );
    }
    appdata.settings['explore_pages'] = ['Fast E', 'Fast F', 'Fast G'];
    await t.pumpWidget(_tabHost());
    await t.pumpAndSettle();
    final filter = find.byIcon(Icons.filter_list);
    final sheet = find.byType(BottomSheet);
    final tabView = find.byType(TabBarView);
    TabController controller() => t.widget<TabBarView>(tabView).controller!;
    final width = t.getSize(tabView).width;
    Future<TestGesture> dragLeft(double fraction) async {
      final drag = await t.startGesture(t.getCenter(tabView));
      await drag.moveBy(const Offset(-45, 0));
      await t.pump();
      await drag.moveBy(Offset(-width * fraction, 0));
      await t.pump(const Duration(milliseconds: 16));
      return drag;
    }

    final bounce = await dragLeft(.70);
    expect(controller().animation!.value.round(), 1);
    await t.tap(filter);
    await t.pump(const Duration(milliseconds: 16));
    expect(sheet, findsNothing);
    await bounce.moveBy(Offset(width * .56, 0));
    await t.pump(const Duration(milliseconds: 16));
    expect(controller().animation!.value.round(), 0);
    await bounce.up();
    await t.pumpAndSettle();
    expect(controller().index, 0);
    expect(
      sheet,
      findsNothing,
      reason: 'queued click must be cancelled when swipe returns to E',
    );

    final first = await dragLeft(.76);
    expect(controller().animation!.value.round(), 1);
    await first.up();
    await t.tap(filter);
    await t.pump(const Duration(milliseconds: 16));
    expect(sheet, findsNothing);
    final second = await dragLeft(.82);
    expect(controller().animation!.value.round(), 2);
    await second.up();
    await t.pumpAndSettle();
    expect(controller().index, 2);
    expect(
      sheet,
      findsNothing,
      reason: 'a later G swipe supersedes the pending F click',
    );
    await t.tap(filter);
    await t.pumpAndSettle();
    expect(
      find.descendant(
        of: sheet,
        matching: find.widgetWithText(FilterPill, 'G option'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: sheet,
        matching: find.widgetWithText(FilterPill, 'F option'),
      ),
      findsNothing,
    );
    await t.tap(find.text('应用'.tl));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets(
    'a stale filter callback cannot open after leaving the discovery pane or pushing another route',
    (t) async {
      t.view.physicalSize = const Size(1100, 800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      expect(
        ComicSourceManager().add(
          _source('H', 'Owner H', (_, __) async => Res(<Comic>[], subData: 1)),
        ),
        isTrue,
      );
      appdata.settings['explore_pages'] = ['Owner H'];
      final navKey = GlobalKey<NavigatorState>();
      await t.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: InkRipple.splashFactory),
          navigatorKey: App.rootNavigatorKey,
          home: NaviPane(
            paneItems: const [
              PaneItemEntry(
                label: 'Browse',
                icon: Icons.home,
                activeIcon: Icons.home,
              ),
              PaneItemEntry(
                label: 'Other',
                icon: Icons.settings,
                activeIcon: Icons.settings,
              ),
            ],
            initialPage: 0,
            onPageChanged: (_) {},
            observer: NaviObserver(),
            navigatorKey: navKey,
            pageBuilder: (page) => page == 0
                ? const ExplorePage()
                : const Scaffold(body: Center(child: Text('Other view'))),
          ),
        ),
      );
      await t.pumpAndSettle();
      final pane = t.state<NaviPaneState>(find.byType(NaviPane));
      final filter = find.byIcon(Icons.filter_list);
      final sheet = find.byType(BottomSheet);
      VoidCallback callback() => t
          .widget<InkWell>(
            find.ancestor(of: filter, matching: find.byType(InkWell)).first,
          )
          .onTap!;
      final leaving = callback();
      // Same controller method used by the navigation bar's tap handler.
      pane.updatePage(1);
      leaving();
      await t.pumpAndSettle();
      expect(find.text('Other view'), findsOneWidget);
      expect(sheet, findsNothing);
      pane.updatePage(0);
      await t.pumpAndSettle();
      final beforeRoute = callback();
      navKey.currentState!.push<void>(
        MaterialPageRoute(
          builder: (_) =>
              const Scaffold(body: Center(child: Text('Nested view'))),
        ),
      );
      beforeRoute();
      await t.pumpAndSettle();
      expect(find.text('Nested view'), findsOneWidget);
      expect(sheet, findsNothing);
      navKey.currentState!.pop();
      await t.pumpAndSettle();
      await t.tap(filter);
      await t.pumpAndSettle();
      expect(
        find.descendant(
          of: sheet,
          matching: find.widgetWithText(FilterPill, 'H option'),
        ),
        findsOneWidget,
      );
      await t.tap(find.text('应用'.tl));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      await t.pumpWidget(const SizedBox());
    },
  );
}

Widget _tabHost() => MaterialApp(
  theme: ThemeData(splashFactory: InkRipple.splashFactory),
  navigatorKey: App.rootNavigatorKey,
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
);

ComicSource _source(
  String id,
  String title,
  Future<Res<List<Comic>>> Function(int, List<String>) load, {
  bool hasFilters = true,
}) => ComicSource(
  'Swipe source $id',
  'swipe_test_$id',
  null,
  null,
  null,
  null,
  [
    ExplorePageData(
      title,
      ExplorePageType.multiPageComicList,
      (page) => load(page, ['0']),
      null,
      null,
      null,
      filterOptions: hasFilters
          ? [
              SearchOptions(
                LinkedHashMap.of({'0': '$id default', '1': '$id option'}),
                '$id type',
                'select',
                '0',
              ),
            ]
          : null,
      loadPageWithOptions: hasFilters ? load : null,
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
