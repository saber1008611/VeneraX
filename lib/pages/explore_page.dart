import 'package:flutter/material.dart';
import 'dart:math' as math;
import 'package:sliver_tools/sliver_tools.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/global_state.dart';
import 'package:venera/foundation/log.dart';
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
    with AutomaticKeepAliveClientMixin<ExplorePage> {
  bool showFB = true;

  double location = 0;

  late List<String> pages;

  final scrollController = ScrollController();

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
      setState(() {
        pages = explorePages;
      });
    }
  }

  void onNaviItemTapped(int index) {
    // The floating bar keeps pane order 0..paneItems.length-1; explore is the
    // third pane. Tapping the active pane scrolls the page to the top.
    if (index == 2) {
      scrollController.animateTo(
        scrollController.position.minScrollExtent,
        duration: const Duration(milliseconds: 200),
        curve: Curves.ease,
      );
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
    appdata.settings.addListener(onSettingsChanged);
    NaviPane.of(context).addNaviItemTapListener(onNaviItemTapped);
    super.initState();
  }

  @override
  void didChangeDependencies() {
    naviPane = NaviPane.of(context);
    super.didChangeDependencies();
  }

  @override
  void dispose() {
    scrollController.dispose();
    appdata.settings.removeListener(onSettingsChanged);
    naviPane?.removeNaviItemTapListener(onNaviItemTapped);
    super.dispose();
  }

  void refresh() {
    for (var page in pages) {
      var state = GlobalState.findOrNull<_ExploreSectionState>(page);
      if (state != null) {
        state.refresh();
      }
    }
  }

  Widget buildFAB() => Material(
    color: Colors.transparent,
    child: FloatingActionButton(
      key: const Key("FAB"),
      onPressed: refresh,
      tooltip: "Refresh".tl,
      elevation: 1,
      hoverElevation: 2,
      backgroundColor: context.colorScheme.surfaceContainerHigh,
      foregroundColor: context.colorScheme.onSurfaceVariant,
      child: const Icon(Icons.refresh),
    ),
  );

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

  Widget buildBody(String i) => _ExploreSection(i, key: PageStorageKey(i));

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

    return Stack(
      children: [
        Positioned.fill(
          child: NotificationListener<ScrollNotification>(
            onNotification: (notifications) {
              if (notifications.metrics.axis == Axis.horizontal) {
                if (!showFB) {
                  setState(() {
                    showFB = true;
                  });
                }
                return true;
              }

              var current = notifications.metrics.pixels;
              var overflow = notifications.metrics.outOfRange;
              if (current > location && current != 0 && showFB) {
                setState(() {
                  showFB = false;
                });
              } else if ((current < location - 50 || current == 0) &&
                  !showFB) {
                setState(() {
                  showFB = true;
                });
              }
              if ((current > location || current < location - 50) &&
                  !overflow) {
                location = current;
              }
              return false;
            },
            child: SmoothCustomScrollView(
              controller: scrollController,
              scrollbarTopPadding: context.padding.top,
              slivers: [
                SliverPadding(padding: EdgeInsets.only(top: context.padding.top)),
                for (var page in pages) buildBody(page),
                SliverPadding(
                  padding: EdgeInsets.only(
                    bottom: math.max(context.padding.bottom, 16) + 72,
                  ),
                ),
              ],
            ),
          ),
        ),
        Positioned(
          right: 16,
          bottom: 16,
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 150),
            reverseDuration: const Duration(milliseconds: 150),
            child: showFB ? buildFAB() : const SizedBox(),
            transitionBuilder: (widget, animation) {
              var tween = Tween<Offset>(
                begin: const Offset(0, 1),
                end: const Offset(0, 0),
              );
              return SlideTransition(
                position: tween.animate(animation),
                child: widget,
              );
            },
          ),
        ),
      ],
    );
  }

  @override
  bool get wantKeepAlive => true;
}

/// One source's explore page rendered inline as a card section of the
/// aggregated explore page: a title row plus the first screen of comics in a
/// grid. Tapping the title (or "View more") opens the full page in its own
/// route; long-pressing jumps to the matching category page.
class _ExploreSection extends StatefulWidget {
  const _ExploreSection(this.title, {super.key});

  final String title;

  @override
  State<_ExploreSection> createState() => _ExploreSectionState();
}

class _ExploreSectionState extends AutomaticGlobalState<_ExploreSection> {
  late final ExplorePageData data;
  late final ComicSource source;

  Object? _payload;
  bool _loading = true;
  String? _message;

  VoidCallback? refreshHandler;

  @override
  void initState() {
    super.initState();
    source = ComicSource.all().firstWhere(
      (s) => s.explorePages.any((page) => page.title == widget.title),
    );
    data = source.explorePages.firstWhere(
      (page) => page.title == widget.title,
    );
  }

  @override
  void didChangeDependencies() {
    refreshHandler = refresh;
    super.didChangeDependencies();
  }

  @override
  void refresh() {
    setState(() {
      _loading = true;
      _message = null;
      _payload = null;
    });
  }

  @override
  void update() {
    setState(() {});
  }

  @override
  String get key => widget.title;

  Future<void> _load() async {
    try {
      if (data.loadMixed != null) {
        var res = await data.loadMixed!(1);
        if (res.error) {
          _message = res.errorMessage;
        } else {
          var comics = <Comic>[];
          var parts = <ExplorePagePart>[];
          for (var item in res.data) {
            if (item is ExplorePagePart) {
              parts.add(item);
            } else if (item is List<Comic>) {
              comics.addAll(item);
            }
          }
          _payload = (parts: parts, comics: comics);
        }
      } else if (data.loadMultiPart != null) {
        var res = await data.loadMultiPart!();
        if (res.error) {
          _message = res.errorMessage;
        } else {
          _payload = (parts: res.data, comics: <Comic>[]);
        }
      } else if (data.loadPage != null) {
        var res = await data.loadPage!(1);
        if (res.error) {
          _message = res.errorMessage;
        } else {
          _payload = (parts: <ExplorePagePart>[], comics: res.data);
        }
      } else {
        _message = null;
        _payload = null;
      }
    } catch (e, s) {
      Log.error("Explore", e, s);
      _message = e.toString();
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
        });
      }
    }
  }

  Iterable<Widget> _buildTitleRow(BuildContext context) sync* {
    yield SliverToBoxAdapter(
      child: GestureDetector(
        onLongPress: source.categoryData != null
            ? () {
                final categoryKey = source.categoryData?.key;
                if (categoryKey == null) return;
                final configured = List<String>.from(
                  (appdata.settings['categories'] as List?)
                          ?.whereType<String>() ??
                      const [],
                );
                if (!configured.contains(categoryKey)) {
                  configured.add(categoryKey);
                  appdata.settings['categories'] = configured;
                  appdata.saveData();
                }
                CategoriesPage.openCategory(context, categoryKey);
              }
            : null,
        child: Container(
          height: 56,
          padding: const EdgeInsets.only(left: 16, right: 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  widget.title,
                  style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 48),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  foregroundColor: context.colorScheme.onSurfaceVariant,
                ),
                onPressed: () {
                  context.to(() => SingleExplorePageView(widget.title));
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

  Iterable<Widget> _buildContent(BuildContext context) sync* {
    final record = _payload as ({List<ExplorePagePart> parts, List<Comic> comics})?;
    if (record == null) {
      yield const SliverToBoxAdapter(child: SizedBox());
      return;
    }
    for (var part in record.parts) {
      yield SliverToBoxAdapter(
        child: Container(
          height: 48,
          padding: const EdgeInsets.only(left: 16, right: 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  part.title,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (part.viewMore != null)
                TextButton(
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 48),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    foregroundColor: context.colorScheme.onSurfaceVariant,
                  ),
                  onPressed: () =>
                      part.viewMore!.jump(App.mainNavigatorKey!.currentContext!),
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
      );
      yield SliverGridComics(comics: part.comics);
    }
    if (record.comics.isNotEmpty) {
      yield SliverGridComics(comics: record.comics);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      _load();
      return const SliverToBoxAdapter(
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_message != null) {
      return SliverToBoxAdapter(
        child: NetworkError(
          message: _message!,
          withAppbar: false,
          retry: refresh,
        ),
      );
    }
    return MultiSliver(
      children: [
        ..._buildTitleRow(context),
        ..._buildContent(context),
        const SliverPadding(padding: EdgeInsets.only(bottom: 16)),
      ],
    );
  }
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
        child: _SingleExplorePage(title, key: PageStorageKey(title)),
      ),
    );
  }
}

class _SingleExplorePage extends StatefulWidget {
  const _SingleExplorePage(this.title, {super.key});

  final String title;

  @override
  State<_SingleExplorePage> createState() => _SingleExplorePageState();
}

class _SingleExplorePageState extends AutomaticGlobalState<_SingleExplorePage>
    with AutomaticKeepAliveClientMixin<_SingleExplorePage> {
  late final ExplorePageData data;

  late final String comicSourceKey;

  bool _wantKeepAlive = true;

  var scrollController = ScrollController();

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
    if (data.loadMultiPart != null) {
      return _MultiPartExplorePage(
        key: const PageStorageKey("comic_list"),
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
        loadPage: _supportsFilters && data.loadPageWithOptions != null
            ? (page) => data.loadPageWithOptions!(page, _filterValues)
            : data.loadPage,
        loadNext: _supportsFilters && data.loadNextWithOptions != null
            ? (next) => data.loadNextWithOptions!(next, _filterValues)
            : data.loadNext,
        key: const PageStorageKey("comic_list"),
        controller: scrollController,
        refreshHandlerCallback: (c) {
          refreshHandler = c;
        },
      );
      if (!_supportsFilters) {
        return list;
      }
      return Column(
        children: [
          _buildFilterBar(context),
          Expanded(child: list),
        ],
      );
    } else if (data.loadMixed != null) {
      return _MixedExplorePage(
        data,
        comicSourceKey,
        key: const PageStorageKey("comic_list"),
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

  Widget _buildFilterBar(BuildContext context) {
    final filters = _filters;
    final active = <String>[
      for (var i = 0; i < filters.length; i++)
        if (i < _filterValues.length)
          _filterSummary(filters[i], _filterValues[i]),
    ].where((e) => e.isNotEmpty).toList();
    return SizedBox(
      height: 48,
      child: Row(
        children: [
          TextButton.icon(
            onPressed: _showFilterPanel,
            icon: const Icon(Icons.filter_list, size: 20),
            label: Text("筛选".tl),
          ),
          Expanded(
            child: Text(
              active.join(" · "),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          const SizedBox(width: 16),
        ],
      ),
    );
  }

  Future<void> _showFilterPanel() async {
    final filters = _filters;
    if (filters.isEmpty) {
      return;
    }
    final temp = List<String>.from(_filterValues);
    final applied = await showModalBottomSheet<bool>(
      context: context,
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
          yield SliverGridComics(comics: (cache));
          yield const SliverToBoxAdapter(child: Divider());
          cache.clear();
        }
        yield* _buildExplorePagePart(context, part, widget.sourceKey);
        yield const SliverToBoxAdapter(child: Divider());
      } else {
        cache.addAll(part as List<Comic>);
      }
    }
    if (cache.isNotEmpty) {
      yield SliverGridComics(comics: (cache));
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

  void load() async {
    var res = await data.loadMultiPart!();
    loading = false;
    if (mounted) {
      setState(() {
        if (res.error) {
          message = res.errorMessage;
        } else {
          parts = res.data;
        }
      });
      storeState();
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
