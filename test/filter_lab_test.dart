import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/utils/translations.dart';
import 'package:venera/pages/filter_choices.dart';
import 'package:venera/pages/explore_page.dart';
import 'package:venera/pages/search_page.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/res.dart';

SearchOptions opt(String label, int n, {String type = 'select'}) =>
    SearchOptions(
      LinkedHashMap.of({for (int i = 0; i < n; i++) '$i': '值$i'}),
      label,
      type,
      null,
    );
SearchOptions choices(String label, Map<String, String> items) =>
    SearchOptions(LinkedHashMap.of(items), label, 'select', null);
final pica = [
  choices("排序", {'dd': '最新', 'da': '最早', 'ld': '最多爱心', 'vd': '最多浏览'}),
  opt("类型", 39),
  choices('榜单', {'': '不启用', 'H24': '日榜', 'D7': '周榜', 'D30': '月榜'}),
  SearchOptions(LinkedHashMap(), '只看收藏', 'checkbox', 'false'),
];
final calls = <List<String>>[];
Future<Res<List<Comic>>> load(int page, List<String> options) async {
  calls.add([...options]);
  return Res(<Comic>[], subData: 1);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await AppTranslation.init();
    App.dataPath = Directory.systemTemp.createTempSync('filter-ui-').path;
  });
  for (final width in [320.0, 720.0]) {
    testWidgets(
      'inner pills grow 10-15 percent and long rankings never fold $width',
      (t) async {
        t.view.physicalSize = Size(width, 700);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        const oldPillKey = ValueKey('old-pill-baseline');
        const newPillKey = ValueKey('new-pill');
        final ranks = opt('榜单', 17);
        var rank = '0';
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  children: [
                    Container(
                      key: oldPillKey,
                      constraints: const BoxConstraints(minHeight: 30),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Flexible(
                            child: Text(
                              'TEST',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w400,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    FilterPill(
                      key: newPillKey,
                      label: 'TEST',
                      active: false,
                      onTap: () {},
                    ),
                    StatefulBuilder(
                      builder: (c, set) => SearchOptionWidget(
                        option: ranks,
                        value: rank,
                        onChanged: (v) => set(() => rank = v),
                        sourceKey: 'qa_ranking',
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        final oldSize = t.getSize(find.byKey(oldPillKey));
        final newSize = t.getSize(find.byKey(newPillKey));
        expect(newSize.width / oldSize.width, inInclusiveRange(1.10, 1.15));
        expect(newSize.height / oldSize.height, inInclusiveRange(1.10, 1.15));
        print('PILL $width old=$oldSize new=$newSize');
        final section = find.byType(SearchOptionWidget);
        final last = find.descendant(
          of: section,
          matching: find.widgetWithText(FilterPill, '值16'),
        );
        expect(last, findsOneWidget);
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
        await t.ensureVisible(last);
        await t.pumpAndSettle();
        await t.tap(last);
        await t.pumpAndSettle();
        expect(rank, '16');
        expect(last, findsOneWidget);
        expect(t.takeException(), isNull);
      },
    );
    testWidgets('text input grows in height but keeps its field width $width', (
      t,
    ) async {
      t.view.physicalSize = Size(width, 700);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      const baseline = ValueKey('old-text-field');
      const changed = ValueKey('new-text-field');
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => Column(
                children: [
                  TextField(
                    key: baseline,
                    style: Theme.of(context).textTheme.bodyMedium,
                    decoration: InputDecoration(
                      labelText: 'Input',
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                  ),
                  SearchOptionWidget(
                    key: changed,
                    option: SearchOptions(
                      LinkedHashMap(),
                      'Input',
                      'text',
                      null,
                    ),
                    value: '',
                    onChanged: (_) {},
                    sourceKey: 'qa_input',
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      final field = find.descendant(
        of: find.byKey(changed),
        matching: find.byType(TextField),
      );
      final oldSize = t.getSize(find.byKey(baseline));
      final newSize = t.getSize(field);
      final padding =
          t.widget<TextField>(field).decoration!.contentPadding! as EdgeInsets;
      expect(newSize.height / oldSize.height, inInclusiveRange(1.10, 1.15));
      expect(newSize.width, oldSize.width);
      expect(padding.left / 12, inInclusiveRange(1.10, 1.15));
      print('FIELD $width old=$oldSize new=$newSize');
      expect(t.takeException(), isNull);
    });
    testWidgets('Zero uses the same pills for sort and direction $width', (
      t,
    ) async {
      t.view.physicalSize = Size(width, 700);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final sort = SearchOptions(
        LinkedHashMap.of({'0': '上架时间', '1': '人气', '2': '收藏'}),
        '排序',
        'sort',
        '0:desc',
      );
      final values = ['0:desc'];
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (c, set) => ExploreFilters(
                filters: [sort],
                values: values,
                sourceKey: 'zerobyw33',
                change: (i, v) => set(() => values[i] = v),
                launch: (_, __) {},
              ),
            ),
          ),
        ),
      );
      expect(find.byType(FilterPill), findsNWidgets(4));
      for (final entry in sort.options.entries) {
        await t.tap(find.text(entry.value));
        await t.pump();
        expect(values.single, '${entry.key}:desc');
        await t.tap(find.byIcon(Icons.arrow_downward_rounded));
        await t.pump();
        expect(values.single, '${entry.key}:asc');
        await t.tap(find.byIcon(Icons.arrow_upward_rounded));
        await t.pump();
        expect(values.single, '${entry.key}:desc');
      }
      expect(t.takeException(), isNull);
    });
    testWidgets('fold and selection $width', (t) async {
      t.view.physicalSize = Size(width, 720);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final vals = ['0', '[]'];
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: StatefulBuilder(
                builder: (c, set) => ExploreFilters(
                  filters: [
                    opt("分类", 10),
                    opt("题材", 71, type: 'multi-select'),
                  ],
                  values: vals,
                  sourceKey: 'bakamh',
                  change: (i, v) => set(() => vals[i] = v),
                  launch: (_, __) {},
                ),
              ),
            ),
          ),
        ),
      );
      expect(find.text("值70"), findsNothing);
      await t.tap(find.text('值1'));
      await t.pump();
      await t.tap(find.text('值2'));
      await t.pump();
      expect(vals[0], '2');
      await t.tap(find.text('题材'));
      await t.pumpAndSettle();
      expect(find.text('值70'), findsOneWidget);
      await t.tap(find.text('值0').last);
      await t.pump();
      await t.tap(find.text('值1').last);
      await t.pump();
      expect(jsonDecode(vals[1]), ['0', '1']);
      await t.tap(find.text('题材'));
      await t.pump();
      expect(find.text('值70'), findsNothing);
      expect(find.text('值0 等 2 项'), findsOneWidget);
      expect(t.takeException(), isNull);
    });
    testWidgets('Pica links stay visible $width', (t) async {
      t.view.physicalSize = Size(width, 720);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final vals = ['ld', '0', '', 'false'];
      String? dest;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: StatefulBuilder(
                builder: (c, set) => ExploreFilters(
                  filters: pica,
                  values: vals,
                  sourceKey: 'picacomic',
                  change: (i, v) => set(() => vals[i] = v),
                  launch: (i, k) => dest = k,
                ),
              ),
            ),
          ),
        ),
      );
      expect(find.text('值38'), findsOneWidget);
      expect(
        t.getTopLeft(find.text('最新')).dy,
        lessThan(t.getTopLeft(find.text('日榜')).dy),
      );
      expect(
        t.getTopLeft(find.text('只看收藏')).dy,
        lessThan(t.getTopLeft(find.text('类型')).dy),
      );
      await t.tap(find.text("周榜"));
      await t.pump();
      expect(dest, 'D7');
      expect(vals, ['ld', '0', '', 'false']);
      await t.tap(find.text("只看收藏"));
      await t.pump();
      expect(vals, ['dd', '0', '', 'true']);
      expect(find.text("最多爱心"), findsNothing);
      expect(find.text('类型'), findsNothing);
      await t.tap(find.text('最早收藏'));
      await t.pump();
      expect(vals[0], 'da');
      await t.tap(find.text("只看收藏"));
      await t.pump();
      expect(find.text('值38'), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  }
  for (final width in [320.0, 720.0]) {
    testWidgets(
      'rank immediately replaces the current results without navigation $width',
      (t) async {
        final screenHeight = width == 320 ? 600.0 : 820.0;
        t.view.physicalSize = Size(width, screenHeight);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        final src = _source(width.round(), titles: ['Example $width']);
        expect(ComicSourceManager().add(src), true);
        appdata.settings['explore_pages'] = ['Example $width'];
        await t.pumpWidget(
          MaterialApp(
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
        final initialCalls = calls.length;
        await t.tap(find.byIcon(Icons.filter_list));
        await t.pumpAndSettle();
        final size = t.getSize(
          find
              .descendant(
                of: find.byType(BottomSheet).first,
                matching: find.byType(GlassPanel),
              )
              .first,
        );
        final maxHeight = (screenHeight * .62).clamp(0.0, 440.0);
        final maxWidth = width < 476 ? width : 476.0;
        expect(size.height, lessThanOrEqualTo(maxHeight));
        expect(size.width, lessThanOrEqualTo(maxWidth));
        print('OUTER $width $size max=${Size(maxWidth, maxHeight.toDouble())}');
        await t.tap(find.text('最多爱心'));
        await t.pump();
        await t.tap(find.text('日榜'));
        await t.pumpAndSettle();
        expect(find.text('Example $width · 日榜'), findsNothing);
        expect(find.byType(BottomSheet), findsNothing);
        expect(t.element(find.byType(ComicList).first), same(listElement));
        expect(calls.length, initialCalls + 1);
        expect(calls.last, ['dd', '0', 'H24', 'false']);
        expect(find.byIcon(Icons.filter_list), findsOneWidget);
        await t.tap(find.byIcon(Icons.filter_list));
        await t.pumpAndSettle();
        expect(
          t.widget<FilterPill>(find.widgetWithText(FilterPill, '日榜')).active,
          isTrue,
        );
        await t.tap(find.text('周榜'));
        await t.pumpAndSettle();
        expect(calls.last, ['dd', '0', 'D7', 'false']);
        expect(t.element(find.byType(ComicList).first), same(listElement));
        expect(calls.length, initialCalls + 2);
        expect(find.byIcon(Icons.filter_list), findsOneWidget);
        await t.tap(find.byIcon(Icons.filter_list));
        await t.pumpAndSettle();
        await t.tap(find.text('最多浏览'));
        await t.pump();
        await t.tap(find.text('应用'.tl));
        await t.pumpAndSettle();
        expect(calls.last, ['vd', '0', '', 'false']);
        expect(t.takeException(), isNull);
        await t.pumpWidget(const SizedBox());
      },
    );
  }
}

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
        (page) => load(page, []),
        null,
        null,
        null,
        filterOptions: pica,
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
