import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/utils/translations.dart';
import 'package:venera/pages/filter_choices.dart';
import 'package:venera/pages/explore_page.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/res.dart';

import 'package:flutter/services.dart';
import 'package:venera/foundation/js_engine.dart';
import 'dart:collection';

final calls = <List<String>>[];
Future<Res<List<Comic>>> load(int page, List<String> options) async {
  calls.add([...options]);
  return Res(<Comic>[], subData: 1);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final pages = <String, ExplorePageData>{};
  setUpAll(() async {
    final temp = await Directory.systemTemp.createTemp('filter-actions-');
    App.dataPath = temp.path;
    App.cachePath = (await Directory('${temp.path}/cache').create()).path;
    App.versionForTest = '4.43.2';
    await appdata.init();
    await AppTranslation.init();
    await JsEngine().init();
    final font = File('C:/Windows/Fonts/msyh.ttc');
    if (await font.exists()) {
      final loader = FontLoader(
        'FilterCJK',
      )..addFont(font.readAsBytes().then((data) => ByteData.sublistView(data)));
      await loader.load();
    }
    JsEngine().runCode(
      'Network.get=Network.post=Network.sendRequest=Network.fetchBytes=async()=>{throw Error("offline")};void 0',
    );
    final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
    for (final path in manifest.listAssets().where(
      (p) => p.startsWith('assets/source_updates/') && p.endsWith('.js'),
    )) {
      final src = await ComicSourceParser().parse(
        await rootBundle.loadString(path),
        '${temp.path}/${path.split("/").last}',
      );
      JsEngine().runCode('void (ComicSource.sources.${src.key}.init=()=>{})');
      pages[src.key] = src.explorePages.first;
    }
    expect(pages, hasLength(16));
    pages['manual_rank'] = _source('manual_rank', [
      SearchOptions(LinkedHashMap.of({'new': 'New', 'old': 'Old'}), '排序', 'select', 'new',
          role: 'sort'),
      SearchOptions(LinkedHashMap.of({'': 'None', 'day': 'Day'}), '榜单', 'select', '',
          role: 'ranking', compatibleWith: ['*', '!排序'],
          exclusive: false, instantApply: false),
    ], titles: ['Manual rank']).explorePages.first;
  });
  for (final key in [
    "manual_rank",
    "bakamh",
    "bilimanga",
    "copy_manga",
    "copy_manga_hot",
    "dm5",
    "hitomi",
    "jm",
    "komiic",
    "lizimh",
    "manga_dex",
    "mynos",
    "picacomic",
    "vomicmh",
    "wnacg",
    "zaimanhua",
    "zerobyw33",
  ]) {
    testWidgets('in-place filtering and unfolded rankings $key', (t) async {
      t.view.physicalSize = const Size(390, 820);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final page = pages[key]!;
      final groups = page.filterOptions!;
      final src = _source(key, groups, titles: [page.title]);
      expect(ComicSourceManager().add(src), true);
      appdata.settings['explore_pages'] = [page.title];
      await t.pumpWidget(
        MaterialApp(
          theme: ThemeData(fontFamily: 'FilterCJK'),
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
      expect(find.byIcon(Icons.filter_list), findsOneWidget);
      final listElement = t.element(find.byType(ComicList).first);

      Future<void> open() async {
        await t.tap(find.byIcon(Icons.filter_list));
        await t.pumpAndSettle();
      }

      await open();
      final sheet = find.byType(BottomSheet);
      expect(t.getSize(sheet).height, lessThanOrEqualTo(440));
      expect(t.getSize(sheet).width, lessThanOrEqualTo(390));
      print('SHEET $key ${t.getSize(sheet)}');
      final rank = groups.indexWhere((g) => g.label == '榜单');
      void expectRankOpen() {
        if (rank < 0) return;
        final section = find.byKey(ValueKey('links-$key'));
        expect(section, findsOneWidget);
        expect(
          find.descendant(
            of: section,
            matching: find.byIcon(Icons.expand_more),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: section,
            matching: find.byIcon(Icons.expand_less),
          ),
          findsNothing,
        );
        for (final e in groups[rank].options.entries.where(
          (e) => key == 'wnacg' || e.key.isNotEmpty,
        )) {
          expect(
            find.descendant(
              of: section,
              matching: find.widgetWithText(FilterPill, e.value),
            ),
            findsOneWidget,
            reason:
                '$key ranking ${e.value} must be built without tapping its heading',
          );
        }
      }

      Future<void> pick(String label) async {
        final item = find.text(label);
        await t.ensureVisible(item);
        await t.pumpAndSettle();
        await t.tap(item);
        await t.pumpAndSettle();
      }

      expectRankOpen();
      if (key == 'manual_rank') await pick('Old');
      if (key == 'jm') await pick('同人');
      if (key == 'zaimanhua') await pick('少年');
      if (key == 'wnacg') {
        expect(find.text('AI图集'), findsOneWidget);
        expect(find.text('最近更新'), findsOneWidget);
        await t.ensureVisible(find.text('同人志'));
        await t.pumpAndSettle();
        await t.tap(find.text('同人志'));
        await t.pumpAndSettle();
      }
      if (rank >= 0) {
        for (final e in groups[rank].options.entries.where(
          (e) => e.key.isNotEmpty,
        )) {
          final chip = find.widgetWithText(FilterPill, e.value);
          expect(chip, findsOneWidget, reason: '$key ranking must never fold');
          await t.ensureVisible(chip);
          await t.pumpAndSettle();
          final before = calls.length;
          await t.tap(chip);
          await t.pumpAndSettle();
          if (key == 'manual_rank') {
            expect(sheet, findsOneWidget);
            expect(calls.length, before);
            await pick('应用'.tl);
            expect(calls.last, ['new', 'day']);
          }
          expect(sheet, findsNothing);
          expect(find.byIcon(Icons.filter_list), findsOneWidget);
          expect(t.element(find.byType(ComicList).first), same(listElement));
          expect(calls.length, before + 1);
          expect(calls.last[rank], e.key);
          if (key == 'wnacg') expect(calls.last[1], '5');
          if (key == 'jm') expect(calls.last[1], 'doujin');
          if (key == 'zaimanhua')
            expect(calls.last[7], e.key == '11' ? 'a3262' : '0');
          await open();
          expectRankOpen();
        }
        print('RANKS $key ${groups[rank].options.length - 1}');
      }
      if (key == 'jm') {
        await pick('單本');
        await pick('应用'.tl);
        expect(calls.last, ['mr', 'single', 'mv']);
        await open();
        await pick('最新');
        await pick('应用'.tl);
        expect(calls.last, ['mr', 'single', '']);
        await open();
      }
      if (key == 'zaimanhua') {
        await pick('月人气榜');
        await open();
        await pick('科幻');
        await pick('应用'.tl);
        expect(calls.last[6], '21');
        expect(calls.last[7], 't2');
        await open();
        await pick('总人气榜');
        expect(calls.last[7], 't2');
        await open();
        await pick('周点击榜');
        expect(calls.last[7], '0');
        await open();
      }
      if (key == 'wnacg') {
        await t.ensureVisible(find.text('单行本'));
        await t.pumpAndSettle();
        await t.tap(find.text('单行本'));
        await t.pump();
        await t.tap(find.text('应用'.tl));
        await t.pumpAndSettle();
        expect(calls.last, ['year', '6']);
        await open();
        await t.ensureVisible(find.text('最近更新'));
        await t.pumpAndSettle();
        await t.tap(find.text('最近更新'));
        await t.pumpAndSettle();
        expect(calls.last, ['', '6']);
        expect(t.element(find.byType(ComicList).first), same(listElement));
      } else {
        await t.tap(find.text('重置'.tl));
        await t.pump();
        await t.tap(find.text('应用'.tl));
        await t.pumpAndSettle();
      }
      await t.pumpWidget(const SizedBox());
      expect(t.takeException(), isNull);
    });
  }
}

ComicSource _source(
  String key,
  List<SearchOptions> groups, {
  List<String> titles = const [],
}) => ComicSource(
  key,
  key,
  null,
  null,
  null,
  null,
  [
    for (final title in titles)
      ExplorePageData(
        title,
        ExplorePageType.multiPageComicList,
        (page) => load(page, []),
        null,
        null,
        null,
        filterOptions: groups,
        loadPageWithOptions: load,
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
