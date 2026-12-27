import 'package:flutter/material.dart';
import 'package:venera/pages/reader/reader.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/global_state.dart';
import 'package:venera/foundation/res.dart';
import 'package:venera/pages/categories_page.dart';
import 'package:venera/pages/comic_source_page.dart';
import 'package:venera/pages/search_page.dart';
import 'package:venera/pages/settings/settings_page.dart';
import 'package:venera/utils/ext.dart';
import 'package:venera/utils/translations.dart';

class ExplorePage extends StatefulWidget {
  const ExplorePage({super.key});

  @override
  State<ExplorePage> createState() => _ExplorePageState();
}

class _ExplorePageState extends State<ExplorePage>
    with TickerProviderStateMixin, AutomaticKeepAliveClientMixin<ExplorePage> {
  late TabController controller;

  late List<String> pages;

  /// Per-tab state keys so the floating row can drive the active tab's filter
  /// panel, and per-tab pagination handles for its "3/120" chip.
  final Map<String, GlobalKey<_SingleExplorePageState>> _tabKeys = {};
  final Map<String, ComicListPagination> _paginations = {};

  /// Bumped when the active tab's filter state changes, so the filter button
  /// in the floating row rebuilds.
  final ValueNotifier<int> _floatingRevision = ValueNotifier(0);

  /// Keeps the explore pages of every source that is enabled in the settings.
  ///
  /// A source may declare several explore pages (for example "Recent" and
  /// "Ranking"). Once one page of a source is enabled, all of its pages are
  /// shown, so a page that a source gains later (a ranking page, a filter page)
  /// shows up without the user having to tick it in the settings again.
  static List<String> filterExplorePages(List<String> configured) {
    var titles = <String>{};
    for (var source in ComicSource.all()) {
      if (source.explorePages.any((page) => configured.contains(page.title))) {
        for (var page in source.explorePages) {
          titles.add(page.title);
        }
      }
    }
    var result = configured.where(titles.contains).toList();
    // 同源新增的页接在该源已配置的页后面，保持用户自己的顺序。
    for (var source in ComicSource.all()) {
      final sourcePages = source.explorePages
          .map((page) => page.title)
          .where(titles.contains)
          .toList();
      if (sourcePages.isEmpty) {
        continue;
      }
      final anchor = sourcePages.firstWhere(
        (title) => result.contains(title),
        orElse: () => '',
      );
      if (anchor.isEmpty) {
        continue;
      }
      var insertAt = result.indexOf(anchor) + 1;
      for (final title in sourcePages) {
        if (result.contains(title)) {
          continue;
        }
        result.insert(insertAt, title);
        insertAt++;
      }
    }
    // 运行时源（云盘漫画库）不在设置的清单里，直接把它们的发现页追加到末尾，
    // 这样新建的库不需要手动去「发现页设置」里勾选就能看到内容。
    for (var source in ComicSource.all()) {
      if (!ComicSourceManager().isRuntimeSourceKey(source.key)) {
        continue;
      }
      for (var page in source.explorePages) {
        if (!result.contains(page.title)) {
          result.add(page.title);
        }
      }
    }
    return result;
  }

  void onSettingsChanged() {
    var explorePages = filterExplorePages(
      List<String>.from(appdata.settings["explore_pages"]),
    );
    if (!pages.isEqualTo(explorePages)) {
      var oldController = controller;
      var newController = TabController(
        length: explorePages.length,
        vsync: this,
      );
      setState(() {
        pages = explorePages;
        controller = newController;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        oldController.dispose();
      });
    }
  }

  void onNaviItemTapped(int index) {
    if (index == 2) {
      int page = controller.index;
      String currentPageId = pages[page];
      GlobalState.find<_SingleExplorePageState>(currentPageId).toTop();
    }
  }

  void addPage() {
    showPopUpWidget(App.rootContext, setExplorePagesWidget());
  }

  NaviPaneState? naviPane;

  @override
  void initState() {
    pages = filterExplorePages(
      List<String>.from(appdata.settings["explore_pages"]),
    );
    controller = TabController(length: pages.length, vsync: this);
    controller.addListener(_onTabChanged);
    appdata.settings.addListener(onSettingsChanged);
    NaviPane.of(context).addNaviItemTapListener(onNaviItemTapped);
    super.initState();
  }

  @override
  void didChangeDependencies() {
    naviPane = NaviPane.of(context);
    _updateFloatingContent();
    super.didChangeDependencies();
  }

  @override
  void dispose() {
    controller.removeListener(_onTabChanged);
    controller.dispose();
    _floatingRevision.dispose();
    appdata.settings.removeListener(onSettingsChanged);
    naviPane?.removeNaviItemTapListener(onNaviItemTapped);
    naviPane?.clearFloatingContent(this);
    super.dispose();
  }

  ComicListPagination _paginationOf(String page) =>
      _paginations.putIfAbsent(page, () => ComicListPagination());

  GlobalKey<_SingleExplorePageState> _keyOf(String page) =>
      _tabKeys.putIfAbsent(page, () => GlobalKey());

  void _onTabChanged() {
    _updateFloatingContent();
  }

  /// Tab state reports a filter change (or came alive): refresh the row.
  void _onTabStateChanged() {
    _floatingRevision.value++;
    _updateFloatingContent();
  }

  /// Hand the filter button (right) to the shell's floating row. The page chip
  /// is drawn by [ComicList] itself at the bar row's left side, so it needs no
  /// handshake here.
  void _updateFloatingContent() {
    final pane = naviPane;
    if (pane == null || pages.isEmpty) return;
    final index = controller.index.clamp(0, pages.length - 1);
    final page = pages[index];
    final state = _tabKeys[page]?.currentState;
    pane.takeFloatingContent(
      owner: this,
      trailing: (state?.supportsFilters ?? false)
          ? _buildFilterButton(page)
          : null,
    );
  }

  /// Filter action above the nav bar, styled like the old refresh button.
  Widget _buildFilterButton(String page) {
    return ListenableBuilder(
      listenable: _floatingRevision,
      builder: (context, _) {
        final state = _tabKeys[page]?.currentState;
        if (state == null || !state.supportsFilters) {
          return const SizedBox.shrink();
        }
        final summary = state.filterSummary;
        final colorScheme = context.colorScheme;
        return Tooltip(
          message: summary.isEmpty ? "Filter".tl : summary,
          child: Badge(
            isLabelVisible: summary.isNotEmpty,
            smallSize: 8,
            backgroundColor: colorScheme.error,
            child: GlassSurface(
              elevated: true,
              floating: true,
              radius: BorderRadius.circular(28),
              child: InkWell(
                onTap: () => state.showFilterPanel(),
                child: SizedBox(
                  width: 55,
                  height: 55,
                  child: Icon(
                    Icons.filter_list,
                    size: 26,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  void refresh() {
    int page = controller.index;
    String currentPageId = pages[page];
    GlobalState.find<_SingleExplorePageState>(currentPageId).refresh();
  }

  ComicSource findSource(String page) {
    var comicSource = ComicSource.all().firstWhere(
      (source) => source.explorePages.any((data) => data.title == page),
    );
    return comicSource;
  }

  /// 发现页每个源只显示一页（见 [filterExplorePages]），这一页统一用该源
  /// 「分类」页的标题，和「分类」页里的同名标题保持一致。
  String tabLabel(String page) {
    final source = findSource(page);
    final categoryTitle = source.categoryData?.title;
    if (categoryTitle != null && categoryTitle.isNotEmpty) {
      return categoryTitle;
    }
    return page.ts(source.key);
  }

  TabPageSelectorItem buildSelectorItem(String page) {
    final source = findSource(page);
    final pageLabel = page.ts(source.key);
    final categoryTitle = source.categoryData?.title;
    return TabPageSelectorItem(
      label: categoryTitle ?? source.name,
      subtitle: categoryTitle == null && pageLabel != source.name
          ? pageLabel
          : null,
      searchTerms: '${source.key} $page',
    );
  }

  /// 长按发现页的标题：跳到「分类」页里同名的那一页。
  void openCategoryOf(String page) {
    final source = findSource(page);
    final categoryKey = source.categoryData?.key;
    if (categoryKey == null) {
      return;
    }
    // 「分类」页只显示设置里勾选的分类，没有勾选就先补上，否则跳过去是空的。
    final configured = List<String>.from(
      (appdata.settings['categories'] as List?)?.whereType<String>() ?? const [],
    );
    if (!configured.contains(categoryKey)) {
      configured.add(categoryKey);
      appdata.settings['categories'] = configured;
      appdata.saveData();
    }
    CategoriesPage.openCategory(context, categoryKey);
  }

  Tab buildTab(String page) {
    final source = findSource(page);
    final label = tabLabel(page);
    final canJump = source.categoryData != null;
    return Tab(
      key: Key(page),
      child: GestureDetector(
        onLongPress: canJump ? () => openCategoryOf(page) : null,
        child: Text(label),
      ),
    );
  }

  Widget buildBody(String i) => Material(
    type: MaterialType.transparency,
    child: _SingleExplorePage(
      i,
      key: _keyOf(i),
      pagination: _paginationOf(i),
      onStateChanged: _onTabStateChanged,
    ),
  );

  Widget buildEmpty() {
    var msg = "No Explore Pages".tl;
    msg += '\n';
    VoidCallback onTap;
    if (ComicSource.isEmpty) {
      msg += "Please add some sources".tl;
      onTap = () {
        context.to(() => ComicSourcePage());
      };
    } else {
      msg += "Please check your settings".tl;
      onTap = addPage;
    }
    return NetworkError(
      message: msg,
      retry: onTap,
      withAppbar: false,
      buttonText: "Manage".tl,
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    if (pages.isEmpty) {
      return buildEmpty();
    }

    final selectorItems = pages.map(buildSelectorItem).toList();
    Widget tabBar = Material(
      color: GlassStyle.of(context).tint(context.colorScheme),
      child: AppTabBar(
        key: PageStorageKey(pages.toString()),
        tabs: pages.map(buildTab).toList(),
        controller: controller,
        trailing: TabPageSelectorButton(
          controller: controller,
          items: selectorItems,
          onManage: addPage,
        ),
      ),
    ).paddingTop(context.padding.top);

    return Column(
      children: [
        tabBar,
        Expanded(
          child: MediaQuery.removePadding(
            context: context,
            removeTop: true,
            child: TabBarView(
              controller: controller,
              children: pages.map((e) => buildBody(e)).toList(),
            ),
          ),
        ),
      ],
    );
  }

  @override
  bool get wantKeepAlive => true;
}

/// Shows a single explore page in its own route.
///
/// The explore tab bar only keeps the first explore page of each source, so the
/// remaining pages of a source are opened from the category page of that source.
class SingleExplorePageView extends StatelessWidget {
  const SingleExplorePageView(this.title, {super.key});

  final String title;

  String _label() {
    for (var source in ComicSource.all()) {
      for (var page in source.explorePages) {
        if (page.title == title) {
          var name = source.name;
          if (name.isNotEmpty && title.startsWith("$name-")) {
            return title.substring(name.length + 1);
          }
          return title;
        }
      }
    }
    return title;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(_label())),
      body: Material(
        type: MaterialType.transparency,
        child: _SingleExplorePage(title, key: PageStorageKey(title)),
      ),
    );
  }
}

class _SingleExplorePage extends StatefulWidget {
  const _SingleExplorePage(
    this.title, {
    super.key,
    this.pagination,
    this.onStateChanged,
  });

  final String title;

  /// Shared with the floating row's page chip.
  final ComicListPagination? pagination;

  /// Notifies the explore host when filter state / availability changes, so
  /// the filter button in the floating row can appear and show its badge.
  final VoidCallback? onStateChanged;

  @override
  State<_SingleExplorePage> createState() => _SingleExplorePageState();
}

class _SingleExplorePageState extends AutomaticGlobalState<_SingleExplorePage>
    with AutomaticKeepAliveClientMixin<_SingleExplorePage> {
  late final ExplorePageData data;

  late final String comicSourceKey;

  bool _wantKeepAlive = true;

  late final scrollController = ReaderScrollController(
    devicePixelRatio: () => View.of(context).devicePixelRatio,
    refreshRate: () => View.of(context).display.refreshRate,
    enabled: () => true,
    redistribute: () => true,
    brakeOnHold: true,
  );

  VoidCallback? refreshHandler;

  /// Selected value of every filter group, in declaration order. Empty when
  /// the page declares no filters.
  late List<String> _filterValues;

  List<SearchOptions> get _filters => data.filterOptions ?? const [];

  String get _filterStorageKey =>
      'explore_filters::$comicSourceKey::${widget.title}';

  List<String> _loadFilterValues() {
    final filters = _filters;
    if (filters.isEmpty) {
      return [];
    }
    final stored = appdata.settings[_filterStorageKey];
    final values = <String>[];
    for (var i = 0; i < filters.length; i++) {
      final filter = filters[i];
      if (stored is List &&
          i < stored.length &&
          stored[i] is String &&
          filter.options.containsKey(stored[i])) {
        values.add(stored[i] as String);
      } else {
        values.add(filter.defaultValue);
      }
    }
    return values;
  }

  bool get _supportsFilters =>
      _filters.isNotEmpty &&
      (data.loadPageWithOptions != null || data.loadNextWithOptions != null);

  /// Public surface for the floating row's filter button.
  bool get supportsFilters => _supportsFilters;

  void showFilterPanel() => _showFilterPanel();

  /// "全部 · 中文" style summary of the selected filters, empty when untouched.
  String get filterSummary {
    final filters = _filters;
    return [
      for (var i = 0; i < filters.length; i++)
        if (i < _filterValues.length)
          _filterSummary(filters[i], _filterValues[i]),
    ].where((e) => e.isNotEmpty).join(" · ");
  }

  void onSettingsChanged() {
    var explorePages = appdata.settings["explore_pages"];
    if (!explorePages.contains(widget.title)) {
      _wantKeepAlive = false;
      updateKeepAlive();
    }
  }

  @override
  void initState() {
    super.initState();
    for (var source in ComicSource.all()) {
      for (var d in source.explorePages) {
        if (d.title == widget.title) {
          data = d;
          comicSourceKey = source.key;
          _filterValues = _loadFilterValues();
          appdata.settings.addListener(onSettingsChanged);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) widget.onStateChanged?.call();
          });
          return;
        }
      }
    }
    throw "Explore Page ${widget.title} Not Found!";
  }

  @override
  void dispose() {
    appdata.settings.removeListener(onSettingsChanged);
    scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final content = ScrollConfiguration(behavior: readerScrollBehavior, child: _buildContent());
    // The page chip lives on the same row as the shell's floating bar, parked
    // just left of it. It is stacked here (not inside ComicList) so every list
    // variant — plain, multi-part and mixed — gets one.
    final pagination = widget.pagination;
    if (pagination == null) return content;
    return Stack(
      children: [
        Positioned.fill(child: content),
        NaviPane.pageChip(context, ComicPageChip(pagination: pagination)),
      ],
    );
  }

  Widget _buildContent() {
    if (data.loadMultiPart != null) {
      return _MultiPartExplorePage(
        key: PageStorageKey("comic_list::${widget.title}"),
        data: data,
        controller: scrollController,
        comicSourceKey: comicSourceKey,
        refreshHandlerCallback: (c) {
          refreshHandler = c;
        },
      );
    } else if (data.loadPage != null || data.loadNext != null) {
      final list = ComicList(
        enablePageStorage: true,
        forceContinuous: true,
        showPageSelector: false,
        pagination: widget.pagination,
        loadPage: _supportsFilters && data.loadPageWithOptions != null
            ? (page) => data.loadPageWithOptions!(page, _filterValues)
            : data.loadPage,
        loadNext: _supportsFilters && data.loadNextWithOptions != null
            ? (next) => data.loadNextWithOptions!(next, _filterValues)
            : data.loadNext,
        key: PageStorageKey("comic_list::${widget.title}"),
        controller: scrollController,
        refreshHandlerCallback: (c) {
          refreshHandler = c;
        },
      );
      return list;
    } else if (data.loadMixed != null) {
      return _MixedExplorePage(
        data,
        comicSourceKey,
        key: PageStorageKey("comic_list::${widget.title}"),
        controller: scrollController,
        refreshHandlerCallback: (c) {
          refreshHandler = c;
        },
      );
    } else {
      return const Center(child: Text("Empty Page"));
    }
  }

  /// Human readable form of one selected filter, empty when it is untouched.
  String _filterSummary(SearchOptions filter, String value) {
    if (filter.isDisplayOnly || value == filter.defaultValue) {
      return '';
    }
    switch (filter.type) {
      case 'checkbox':
        return value == 'true' ? filter.label : '';
      case 'tristate':
        final label = ['忽略', '包含', '排除'][int.tryParse(value) ?? 0];
        return '$label${filter.label}';
      case 'sort':
        final parts = value.split(':');
        final index = int.tryParse(parts.first) ?? 0;
        final ascending = parts.length > 1 ? parts[1] != 'desc' : true;
        return '${filter.options['$index'] ?? ''}${ascending ? '↑' : '↓'}';
      case 'text':
        return value;
      default:
        return filter.options[value] ?? value;
    }
  }

  Future<void> _showFilterPanel() async {
    final filters = _filters;
    if (filters.isEmpty) {
      return;
    }
    final temp = List<String>.from(_filterValues);
    final applied = await showGlassBottomSheet<bool>(
      context: context,
      useRootNavigator: true,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setSheetState) {
            return SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 16, 8, 0),
                    child: Row(
                      children: [
                        Text(
                          "筛选".tl,
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        const Spacer(),
                        TextButton(
                          onPressed: () {
                            setSheetState(() {
                              for (var i = 0; i < temp.length; i++) {
                                temp[i] = filters[i].defaultValue;
                              }
                            });
                          },
                          child: Text("重置".tl),
                        ),
                      ],
                    ),
                  ),
                  Flexible(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (var i = 0; i < filters.length; i++)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 8),
                              child: SearchOptionWidget(
                                option: filters[i],
                                value: temp[i],
                                onChanged: (v) {
                                  setSheetState(() {
                                    temp[i] = v;
                                  });
                                },
                                sourceKey: comicSourceKey,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: SizedBox(
                      width: double.infinity,
                      child: FilledButton(
                        onPressed: () => Navigator.of(context).pop(true),
                        child: Text("应用".tl),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
    if (applied != true || !mounted) {
      return;
    }
    var changed = false;
    for (var i = 0; i < temp.length; i++) {
      if (i >= _filterValues.length || temp[i] != _filterValues[i]) {
        changed = true;
        break;
      }
    }
    if (!changed) {
      return;
    }
    setState(() {
      _filterValues = temp;
      appdata.settings[_filterStorageKey] = temp;
    });
    appdata.saveData();
    widget.onStateChanged?.call();
    // Apply after the rebuild so the list reloads with the new values.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        refreshHandler?.call();
      }
    });
  }

  @override
  Object? get key => widget.title;

  @override
  void refresh() {
    refreshHandler?.call();
  }

  @override
  bool get wantKeepAlive => _wantKeepAlive;

  void toTop() {
    if (scrollController.hasClients) {
      scrollController.animateTo(
        scrollController.position.minScrollExtent,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeInOut,
      );
    }
  }
}

class _MixedExplorePage extends StatefulWidget {
  const _MixedExplorePage(
    this.data,
    this.sourceKey, {
    super.key,
    this.controller,
    required this.refreshHandlerCallback,
  });

  final ExplorePageData data;

  final String sourceKey;

  final ScrollController? controller;

  final void Function(VoidCallback c) refreshHandlerCallback;

  @override
  State<_MixedExplorePage> createState() => _MixedExplorePageState();
}

class _MixedExplorePageState
    extends MultiPageLoadingState<_MixedExplorePage, Object> {
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    widget.refreshHandlerCallback(refresh);
  }

  void refresh() {
    reset();
  }

  Iterable<Widget> buildSlivers(BuildContext context, List<Object> data) sync* {
    List<Comic> cache = [];
    for (var part in data) {
      if (part is ExplorePagePart) {
        if (cache.isNotEmpty) {
          yield SliverGridComics(comics: cache);
          yield const SliverToBoxAdapter(child: Divider());
          cache = [];
        }
        yield* _buildExplorePagePart(context, part, widget.sourceKey);
        yield const SliverToBoxAdapter(child: Divider());
      } else {
        cache.addAll(part as List<Comic>);
      }
    }
    if (cache.isNotEmpty) {
      yield SliverGridComics(comics: cache);
    }
  }

  @override
  Widget buildContent(BuildContext context, List<Object> data) {
    return SmoothCustomScrollView(
      controller: widget.controller,
      slivers: [
        ...buildSlivers(context, data),
        const SliverListLoadingIndicator(),
      ],
    );
  }

  @override
  Future<Res<List<Object>>> loadData(int page) async {
    var res = await widget.data.loadMixed!(page);
    if (res.error) {
      return res;
    }
    for (var element in res.data) {
      if (element is! ExplorePagePart && element is! List<Comic>) {
        return const Res.error("function loadMixed return invalid data");
      }
    }
    return res;
  }
}

Iterable<Widget> _buildExplorePagePart(
  BuildContext context,
  ExplorePagePart part,
  String sourceKey,
) sync* {
  Widget buildTitle(ExplorePagePart part) {
    return SliverToBoxAdapter(
      child: SizedBox(
        height: 56,
        child: Padding(
          padding: const EdgeInsets.only(left: 16, right: 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  part.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: ts.s18.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              if (part.viewMore != null)
                TextButton(
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 48),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    foregroundColor: context.colorScheme.onSurfaceVariant,
                  ),
                  onPressed: () {
                    var context = App.mainNavigatorKey!.currentContext!;
                    part.viewMore!.jump(context);
                  },
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text("View more".tl),
                      const SizedBox(width: 4),
                      const Icon(Icons.chevron_right_rounded, size: 18),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget buildComics(ExplorePagePart part) {
    return SliverGridComics(comics: part.comics);
  }

  yield buildTitle(part);
  yield buildComics(part);
}

class _MultiPartExplorePage extends StatefulWidget {
  const _MultiPartExplorePage({
    super.key,
    required this.data,
    required this.controller,
    required this.comicSourceKey,
    required this.refreshHandlerCallback,
  });

  final ExplorePageData data;

  final ScrollController controller;

  final String comicSourceKey;

  final void Function(VoidCallback c) refreshHandlerCallback;

  @override
  State<_MultiPartExplorePage> createState() => _MultiPartExplorePageState();
}

class _MultiPartExplorePageState extends State<_MultiPartExplorePage> {
  late final ExplorePageData data;

  List<ExplorePagePart>? parts;

  bool loading = true;

  String? message;

  Map<String, dynamic> get state => {
    "loading": loading,
    "message": message,
    "parts": parts,
  };

  void restoreState(dynamic state) {
    if (state == null) return;
    loading = state["loading"];
    message = state["message"];
    parts = state["parts"];
  }

  void storeState() {
    PageStorage.of(context).writeState(context, state, identifier: _storageId);
  }

  // Persist under an explicit string identifier rather than the context-derived
  // one. The context identifier is the ancestor PageStorageKey chain, which a
  // descendant scroll view lacking its own key (e.g. the one inside
  // NetworkError) computes identically — it would then read this map as its
  // scroll offset and crash casting Map to double?. A plain string identifier
  // can never equal a Scrollable's identifier.
  Object get _storageId =>
      'explore_multipart::${widget.comicSourceKey}::${widget.data.title}';

  void refresh() {
    setState(() {
      loading = true;
      message = null;
      parts = null;
    });
    storeState();
  }

  @override
  void initState() {
    super.initState();
    data = widget.data;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    restoreState(
      PageStorage.of(context).readState(context, identifier: _storageId),
    );
    widget.refreshHandlerCallback(refresh);
  }

  bool _fetching = false;
  Future<void> load() async {
    if (_fetching) return;
    _fetching = true;
    try {
      final res = await Future.sync(() => data.loadMultiPart!());
      if (!mounted) return;
      message = res.errorMessage;
      if (res.success) {
        parts = res.data;
        if (parts!.isEmpty) message = 'No comics'.tl;
      }
    } catch (error) {
      message = error.toString();
    } finally {
      _fetching = false;
      if (mounted) {
        setState(() => loading = false);
        storeState();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (loading) {
      load();
      return const Center(child: CircularProgressIndicator());
    } else if (message != null) {
      return NetworkError(
        message: message!,
        retry: () {
          setState(() {
            loading = true;
            message = null;
          });
        },
        withAppbar: false,
      );
    } else {
      return buildPage();
    }
  }

  Widget buildPage() {
    return SmoothCustomScrollView(
      key: const PageStorageKey('scroll'),
      controller: widget.controller,
      slivers: _buildPage(context).toList(),
    );
  }

  Iterable<Widget> _buildPage(BuildContext context) sync* {
    for (var part in parts!) {
      yield* _buildExplorePagePart(context, part, widget.comicSourceKey);
    }
  }
}
