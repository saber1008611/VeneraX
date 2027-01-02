import 'dart:async';
import 'dart:convert';
import 'package:venera/pages/filter_choices.dart';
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
  String? _floatingPage;
  bool _floatingSettled = false;
  bool _openingFilterPanel = false;
  String? _pendingFilterPage;
  int? _pendingFilterPane;
  Timer? _pendingFilterTimer;
  int _pendingFilterGeneration = 0;
  int? _scheduledFilterGeneration;

  /// Keeps the explore pages of every source that is enabled in the settings.
  ///
  /// A source may declare several explore pages (for example "Recent" and
  /// "Ranking"). Once one page of a source is enabled, all of its pages are
  /// shown, so a page that a source gains later (a ranking page, a filter page)
  /// shows up without the user having to tick it in the settings again.
  static List<String> filterExplorePages(List<String> configured) {
    var titles = <String>{};
    for (var source in ComicSourceManager().scriptSources) {
      if (source.explorePages.any((page) => configured.contains(page.title))) {
        for (var page in source.explorePages) {
          titles.add(page.title);
        }
      }
    }
    var result = configured.where(titles.contains).toList();
    // 同源新增的页接在该源已配置的页后面，保持用户自己的顺序。
    for (var source in ComicSourceManager().scriptSources) {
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
    return result;
  }

  void onSettingsChanged() {
    var explorePages = filterExplorePages(
      List<String>.from(appdata.settings["explore_pages"]),
    );
    if (!pages.isEqualTo(explorePages)) {
      _clearPendingFilter();
      var oldController = controller;
      var newController = TabController(
        length: explorePages.length,
        vsync: this,
      );
      _detachTabListeners(oldController);
      _attachTabListeners(newController);
      setState(() {
        pages = explorePages;
        controller = newController;
      });
      _updateFloatingContent();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        oldController.dispose();
      });
    }
  }

  void onNaviItemTapped(int index) {
    if (index == 2 && pages.isNotEmpty) {
      int page = controller.index;
      String currentPageId = pages[page];
      GlobalState.find<_SingleExplorePageState>(currentPageId).toTop();
    }
  }

  void addPage() {
    showPopUpWidget(App.rootContext, setExplorePagesWidget());
  }

  NaviPaneState? naviPane;
  int? _owningPaneIndex;

  @override
  void initState() {
    pages = filterExplorePages(
      List<String>.from(appdata.settings["explore_pages"]),
    );
    controller = TabController(length: pages.length, vsync: this);
    _attachTabListeners(controller);
    appdata.settings.addListener(onSettingsChanged);
    NaviPane.of(context).addNaviItemTapListener(onNaviItemTapped);
    super.initState();
  }

  @override
  void didChangeDependencies() {
    final pane = NaviPane.of(context);
    if (!identical(pane, naviPane)) _owningPaneIndex = pane.currentPage;
    naviPane = pane;
    _updateFloatingContent();
    super.didChangeDependencies();
  }

  @override
  void dispose() {
    _clearPendingFilter();
    _detachTabListeners(controller);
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

  void _attachTabListeners(TabController value) {
    value.addListener(_onTabChanged);
    value.animation?.addListener(_onTabChanged);
  }

  void _detachTabListeners(TabController value) {
    value.removeListener(_onTabChanged);
    value.animation?.removeListener(_onTabChanged);
  }

  /// During a drag TabBarView only updates the fractional animation/offset;
  /// the integer index is committed at ScrollEnd. During a tap/animateTo the
  /// destination index is already selected even if its page is not mounted.
  String? get _visiblePage {
    if (pages.isEmpty) return null;
    final position = controller.indexIsChanging
        ? controller.index
        : (controller.animation?.value.round() ?? controller.index);
    return pages[position.clamp(0, pages.length - 1)];
  }

  bool get _selectionSettled {
    final value = controller.animation?.value ?? controller.index.toDouble();
    return !controller.indexIsChanging &&
        (value - controller.index).abs() < .001;
  }

  _SingleExplorePageState? get _visibleTabState {
    final page = _visiblePage;
    if (page == null) return null;
    final state = _tabKeys[page]?.currentState;
    return state != null && state.mounted && state.widget.title == page
        ? state
        : null;
  }

  bool _pageDeclaresFilters(String page) {
    for (final source in ComicSourceManager().scriptSources) {
      for (final data in source.explorePages) {
        if (data.title != page) continue;
        return (data.filterOptions?.isNotEmpty ?? false) &&
            (data.loadPageWithOptions != null ||
                data.loadNextWithOptions != null);
      }
    }
    return false;
  }

  void _onTabChanged() {
    // A drag can produce dozens of animation notifications. Only refresh on
    // crossing into (or bouncing back to) a different visible source.
    if (!mounted) return;
    if (_visiblePage != _floatingPage ||
        _selectionSettled != _floatingSettled) {
      _updateFloatingContent();
    }
    _tryPendingFilter();
  }

  /// A kept-alive page may report its filter state after another tab took
  /// over the viewport. It must not replace the active tab's floating row.
  void _onTabStateChanged(String page) {
    if (!mounted || page != _visiblePage) return;
    _floatingRevision.value++;
    _updateFloatingContent();
    _tryPendingFilter();
  }

  void _clearPendingFilter() {
    _pendingFilterTimer?.cancel();
    _pendingFilterTimer = null;
    _pendingFilterPage = null;
    _pendingFilterPane = null;
    _scheduledFilterGeneration = null;
    _pendingFilterGeneration++;
  }

  bool get _canOpenFilterHere =>
      mounted &&
      naviPane?.currentPage == _owningPaneIndex &&
      ModalRoute.of(context)?.isCurrent != false;

  void _requestVisibleFilterPanel() {
    // NaviPane paints this action on a later frame. Even a still-visible old
    // button must read the actual tab at the instant of this tap.
    if (!_canOpenFilterHere || _openingFilterPanel) return;
    final page = _visiblePage;
    if (page == null) return;
    final state = _visibleTabState;
    if (!(state?.supportsFilters ?? _pageDeclaresFilters(page))) return;
    _clearPendingFilter();
    if (_selectionSettled && state != null) {
      _openVisibleFilterPanel();
      return;
    }
    // A swipe can visibly reach the next page before ScrollEnd. Keep just
    // this click briefly, then open only if that same source actually settles
    // and mounts. Another swipe, a bounce to a different source, a pane
    // switch, settings change or an unusually long transition cancels it.
    _pendingFilterPage = page;
    _pendingFilterPane = naviPane?.currentPage;
    _pendingFilterTimer = Timer(
      const Duration(milliseconds: 800),
      _clearPendingFilter,
    );
    _tryPendingFilter();
  }

  void _tryPendingFilter() {
    final page = _pendingFilterPage;
    if (page == null || !mounted) return;
    if (!_canOpenFilterHere ||
        page != _visiblePage ||
        _pendingFilterPane != naviPane?.currentPage) {
      _clearPendingFilter();
      return;
    }
    if (!_selectionSettled || _visibleTabState?.supportsFilters != true) return;
    final generation = _pendingFilterGeneration;
    if (_scheduledFilterGeneration == generation) return;
    _scheduledFilterGeneration = generation;
    // Scroll notifications can be sent during layout. Open the modal after
    // this frame, and check the click/selection again at that point.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scheduledFilterGeneration == generation) {
        _scheduledFilterGeneration = null;
      }
      if (!mounted || generation != _pendingFilterGeneration) return;
      if (!_canOpenFilterHere ||
          page != _visiblePage ||
          _pendingFilterPane != naviPane?.currentPage) {
        _clearPendingFilter();
        return;
      }
      if (!_selectionSettled || _visibleTabState?.supportsFilters != true) {
        return;
      }
      _clearPendingFilter();
      _openVisibleFilterPanel();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> _openVisibleFilterPanel() async {
    if (!_canOpenFilterHere || _openingFilterPanel || !_selectionSettled) {
      return;
    }
    final state = _visibleTabState;
    if (state == null || !state.supportsFilters) return;
    _openingFilterPanel = true;
    try {
      await state.showFilterPanel();
    } finally {
      _openingFilterPanel = false;
    }
  }

  /// Hand the filter button (right) to the shell's floating row. The page chip
  /// is drawn by [ComicList] itself at the bar row's left side, so it needs no
  /// handshake here.
  void _updateFloatingContent() {
    final pane = naviPane;
    if (pane == null) return;
    final page = _visiblePage;
    _floatingPage = page;
    _floatingSettled = _selectionSettled;
    if (page == null) {
      pane.clearFloatingContent(this);
      return;
    }
    final state = _visibleTabState;
    pane.takeFloatingContent(
      owner: this,
      trailing: (state?.supportsFilters ?? _pageDeclaresFilters(page))
          ? _buildFilterButton()
          : null,
    );
  }

  /// Filter action above the nav bar, styled like the old refresh button.
  Widget _buildFilterButton() {
    return ListenableBuilder(
      listenable: _floatingRevision,
      builder: (context, _) {
        final page = _visiblePage;
        final state = _visibleTabState;
        if (page == null ||
            !(state?.supportsFilters ?? _pageDeclaresFilters(page))) {
          return const SizedBox.shrink();
        }
        // The destination's filters are declared but its widget may not
        // have mounted yet. Show a loading current-source action (its tap
        // can queue), not the previous source's summary or callback.
        final ready = state != null && _selectionSettled;
        final summary = ready ? state.filterSummary : '';
        final colorScheme = context.colorScheme;
        return Tooltip(
          message: !ready
              ? "Loading".tl
              : (summary.isEmpty ? "Filter".tl : summary),
          child: Badge(
            isLabelVisible: summary.isNotEmpty,
            smallSize: 8,
            backgroundColor: colorScheme.error,
            child: GlassSurface(
              elevated: true,
              floating: true,
              radius: BorderRadius.circular(28),
              child: InkWell(
                onTap: _requestVisibleFilterPanel,
                child: SizedBox(
                  width: 55,
                  height: 55,
                  child: Icon(
                    Icons.filter_list,
                    size: 26,
                    color: ready
                        ? colorScheme.onSurfaceVariant
                        : colorScheme.onSurfaceVariant.withValues(alpha: .45),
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
    if (pages.isEmpty) return;
    int page = controller.index;
    String currentPageId = pages[page];
    GlobalState.find<_SingleExplorePageState>(currentPageId).refresh();
  }

  ComicSource findSource(String page) {
    var comicSource = ComicSourceManager().scriptSources.firstWhere(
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
      (appdata.settings['categories'] as List?)?.whereType<String>() ??
          const [],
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
      onStateChanged: () => _onTabStateChanged(i),
    ),
  );

  Widget buildEmpty() {
    var msg = "No Explore Pages".tl;
    msg += '\n';
    VoidCallback onTap;
    if (ComicSourceManager().scriptSources.isEmpty) {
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
    for (var source in ComicSourceManager().scriptSources) {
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

  bool _validStored(SearchOptions f, String v) {
    switch (f.type) {
      case 'text':
        return true;
      case 'checkbox':
        return v == 'true' || v == 'false';
      case 'sort':
        final parts = v.split(':');
        return parts.length == 2 &&
            f.options.containsKey(parts[0]) &&
            ['asc', 'desc'].contains(parts[1]);
      case 'multi-select':
        try {
          final list = jsonDecode(v);
          return list is List && list.every(f.options.containsKey);
        } catch (_) {
          return false;
        }
      default:
        return f.options.containsKey(v);
    }
  }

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
          _validStored(filter, stored[i])) {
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

  Future<void> showFilterPanel() => _showFilterPanel();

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
    for (var source in ComicSourceManager().scriptSources) {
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
    final content = ScrollConfiguration(
      behavior: readerScrollBehavior,
      child: _buildContent(),
    );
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
      case 'multi-select':
        try {
          return (jsonDecode(value) as List)
              .map((k) => filter.options[k] ?? '')
              .join('、');
        } catch (_) {
          return '';
        }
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
    final rank = _findRoleIndex(filters, 'ranking', (f) => f.label == '榜单');
    final subgroup = _findRoleIndex(
      filters,
      'subgroup',
      (f) => f.label == '人气分榜',
    );
    // Day/week/month/total periods can be applied to a filtered list.
    final periodRank =
        rank >= 0 &&
        filters[rank].options.keys.toSet().containsAll(const [
          'day',
          'week',
          'month',
          'total',
        ]);
    String selectedGroup() {
      if (subgroup < 0) return '0';
      if (temp[subgroup] != '0') return temp[subgroup];
      for (final label in ['题材', '受众']) {
        final i = filters.indexWhere((g) => g.label == label);
        if (i < 0 || temp[i] == filters[i].defaultValue) continue;
        final title = filters[i].options[temp[i]];
        for (final e in filters[subgroup].options.entries) {
          if (e.value == title) return e.key;
        }
      }
      return '0';
    }

    final applied = await showGlassBottomSheet<bool>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      useSafeArea: true,
      constraints: const BoxConstraints(maxWidth: 476),
      builder: (context) {
        final keyboard = MediaQuery.viewInsetsOf(context).bottom;
        final height = MediaQuery.sizeOf(context).height;
        return Padding(
          padding: EdgeInsets.only(bottom: keyboard),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: (height * .62).clamp(0.0, 440.0),
            ),
            child: SafeArea(
              top: false,
              child: StatefulBuilder(
                builder: (context, setSheetState) {
                  void reset() {
                    for (var i = 0; i < temp.length; i++) {
                      temp[i] = filters[i].defaultValue;
                    }
                  }

                  void change(int i, String v) {
                    setSheetState(() {
                      final compatible = rank >= 0 &&
                          isFilterCompatibleWithRank(
                            filters[rank],
                            filters[i],
                            isSubgroup: i == subgroup,
                            periodRank: periodRank,
                            sourceKey: comicSourceKey,
                          );
                      if (rank >= 0 && i != rank && !compatible) {
                        temp[rank] = filters[rank].defaultValue;
                        if (subgroup >= 0) {
                          temp[subgroup] = filters[subgroup].defaultValue;
                        }
                      }
                      temp[i] = v;
                    });
                  }

                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 6, 12, 2),
                        child: Row(
                          children: [
                            Text(
                              '筛选'.tl,
                              style: Theme.of(context).textTheme.titleSmall
                                  ?.copyWith(fontWeight: FontWeight.w600),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                widget.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                            ),
                            TextButton(
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                              ),
                              onPressed: () => setSheetState(reset),
                              child: Text('重置'.tl),
                            ),
                            FilledButton(
                              style: FilledButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                minimumSize: const Size(64, 40),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                ),
                              ),
                              onPressed: () => Navigator.of(context).pop(true),
                              child: Text('应用'.tl),
                            ),
                          ],
                        ),
                      ),
                      Flexible(
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                          child: ExploreFilters(
                            filters: filters,
                            values: temp,
                            sourceKey: comicSourceKey,
                            change: change,
                            launch: (i, id) {
                              final rankOpt = filters[i];
                              if (rankOpt.exclusive == false &&
                                  rankOpt.compatibleWith == null) {
                                temp[i] = id;
                              } else if (rankOpt.compatibleWith != null ||
                                  rankOpt.exclusive == true) {
                                final group = selectedGroup();
                                final clear = temp[i] == id;
                                for (var j = 0; j < filters.length; j++) {
                                  if (j == i || j == subgroup) continue;
                                  final keep = isFilterCompatibleWithRank(
                                    rankOpt,
                                    filters[j],
                                    isSubgroup: false,
                                    periodRank: periodRank,
                                    sourceKey: comicSourceKey,
                                  );
                                  if (!keep) {
                                    temp[j] = filters[j].defaultValue;
                                  }
                                }
                                if (subgroup >= 0) {
                                  temp[subgroup] =
                                      (!clear && id.endsWith('1'))
                                      ? group
                                      : filters[subgroup].defaultValue;
                                }
                                temp[i] = clear ? rankOpt.defaultValue : id;
                              } else if (comicSourceKey == 'wnacg') {
                                // WNACG accepts both a time range and a category.
                                temp[i] = id;
                              } else if (comicSourceKey == 'jm' || periodRank) {
                                final sort = _findRoleIndex(
                                  filters,
                                  'sort',
                                  (g) => g.label == '排序',
                                );
                                if (sort >= 0) {
                                  temp[sort] = filters[sort].defaultValue;
                                }
                                temp[i] = temp[i] == id
                                    ? rankOpt.defaultValue
                                    : id;
                              } else {
                                final clear = temp[i] == id;
                                final group = selectedGroup();
                                reset();
                                if (!clear) {
                                  temp[i] = id;
                                  if (subgroup >= 0 && id.endsWith('1')) {
                                    temp[subgroup] = group;
                                  }
                                }
                              }
                              if (rankOpt.instantApply == false) {
                                setSheetState(() {});
                              } else {
                                Navigator.of(context).pop(true);
                              }
                            },
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        );
      },
    );
    if (!mounted) return;
    if (applied != true) {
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

int _findRoleIndex(
  List<SearchOptions> filters,
  String role,
  bool Function(SearchOptions) fallback,
) {
  final byRole = filters.indexWhere((f) => f.role == role);
  if (byRole >= 0) return byRole;
  return filters.indexWhere(fallback);
}

@visibleForTesting
bool isFilterCompatibleWithRank(
  SearchOptions rankOpt,
  SearchOptions target, {
  required bool isSubgroup,
  required bool periodRank,
  required String sourceKey,
}) {
  final compat = rankOpt.compatibleWith;
  if (compat != null) {
    if (isSubgroup) return true;
    if (compat.contains('!${target.label}')) return false;
    if (compat.contains('*')) return true;
    return compat.contains(target.label);
  }
  if (rankOpt.exclusive == false) return true;
  if (rankOpt.exclusive == true) return isSubgroup;
  return sourceKey == 'wnacg' ||
      (periodRank && target.label != '排序') ||
      (sourceKey == 'jm' && target.label == '分类') ||
      isSubgroup;
}

/// Ranking choices apply immediately to the current discovery list.
class ExploreFilters extends StatelessWidget {
  const ExploreFilters({
    super.key,
    required this.filters,
    required this.values,
    required this.sourceKey,
    required this.change,
    required this.launch,
  });
  final List<SearchOptions> filters;
  final List<String> values;
  final String sourceKey;
  final void Function(int, String) change;
  final void Function(int, String) launch;

  @override
  Widget build(BuildContext context) {
    final rank = _findRoleIndex(filters, 'ranking', (f) => f.label == '榜单');
    final fav = _findRoleIndex(filters, 'favorites', (f) => f.label == '只看收藏');
    final sort = _findRoleIndex(
      filters,
      'sort',
      (f) => ['排序', 'Sort By'].contains(f.label),
    );
    final favorites = fav >= 0 && values[fav] == 'true';
    final ranked = rank >= 0 && values[rank].isNotEmpty;
    final subgroup = _findRoleIndex(
      filters,
      'subgroup',
      (f) => f.label == '人气分榜',
    );
    // Komiic's global hotComics ignores FAVORITE_COUNT. The category
    // query has a distinct, working favorite sort.
    final types = filters.indexWhere((g) => g.type == 'multi-select');
    final conditional =
        sort >= 0 &&
        types >= 0 &&
        filters[sort].options.containsKey('FAVORITE_COUNT');
    final hasType = conditional && !['', '[]'].contains(values[types]);
    final order = [
      if (sort >= 0) sort,
      if (rank >= 0) rank,
      if (subgroup >= 0 && ranked && values[rank].endsWith('1')) subgroup,
      for (var i = 0; i < filters.length; i++)
        if (i != sort &&
            i != rank &&
            i != subgroup &&
            (i != fav || rank < 0) &&
            !favorites)
          i,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final i in order)
          if (i == rank)
            FilterChoices(
              key: ValueKey('links-$sourceKey'),
              label: filters[i].displayLabel ??
                  (sourceKey == 'wnacg' ? '排序' : '榜单'),
              choices: (filters[i].keepDefaultInShortcuts ??
                      sourceKey == 'wnacg')
                  ? filters[i].options
                  : (Map.of(filters[i].options)..remove('')),
              selected: [values[i]],
              shortcuts: true,
              keepOpen: true,
              onPick: (k) => launch(i, k),
              trailing: fav < 0
                  ? null
                  : FilterPill(
                      label: '只看收藏',
                      active: favorites,
                      icon: favorites
                          ? Icons.star_rounded
                          : Icons.star_outline_rounded,
                      onTap: () {
                        if (!favorites) {
                          for (var j = 0; j < filters.length; j++) {
                            if (j != fav && j != sort) {
                              change(j, filters[j].defaultValue);
                            }
                          }
                          if (sort >= 0 &&
                              !['dd', 'da'].contains(values[sort])) {
                            change(sort, 'dd');
                          }
                        }
                        change(fav, (!favorites).toString());
                      },
                    ),
            )
          else if (i == sort &&
              ranked &&
              filters[i].type == 'select' &&
              filters[i].options.length > 1)
            FilterChoices(
              label: filters[i].label,
              choices: filters[i].options,
              selected: const [],
              onPick: (k) => change(i, k),
            )
          else if (i == sort && conditional)
            FilterChoices(
              label: '排序',
              choices: {
                for (final e in filters[i].options.entries)
                  if (hasType || e.key != 'FAVORITE_COUNT') e.key: e.value,
              },
              selected: [values[i]],
              onPick: (k) => change(i, k),
            )
          else if (i == sort && favorites)
            FilterChoices(
              label: '收藏时间',
              choices: const {'dd': '最新收藏', 'da': '最早收藏'},
              selected: [values[i]],
              onPick: (v) => change(i, v),
            )
          else if (!filters[i].isDisplayOnly &&
              !(filters[i].type == 'select' && filters[i].options.length <= 1))
            SearchOptionWidget(
              key: ValueKey('$sourceKey/$i'),
              option: filters[i],
              value: values[i],
              onChanged: (v) {
                if (conditional &&
                    i == types &&
                    v == '[]' &&
                    values[sort] == 'FAVORITE_COUNT') {
                  change(sort, filters[sort].defaultValue);
                }
                change(i, v);
              },
              sourceKey: sourceKey,
            ),
      ],
    );
  }
}
