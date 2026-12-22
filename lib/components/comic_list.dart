part of 'components.dart';

/// Live pagination state of a [ComicList].
///
/// Hosts that render their own page indicator (the explore and category pages
/// put a "3/120" chip in the floating row instead of the old Back/Next bar)
/// read [page]/[maxPage] from here and call [jumpToPage] on tap.
class ComicListPagination extends ChangeNotifier {
  int _page = 1;
  int? _maxPage;

  int get page => _page;
  int? get maxPage => _maxPage;

  void Function(int page)? _jump;

  bool get canJump => _jump != null;

  void jumpToPage(int page) => _jump?.call(page);

  void _sync({required int page, required int? maxPage}) {
    if (_page == page && _maxPage == maxPage) return;
    _page = page;
    _maxPage = maxPage;
    notifyListeners();
  }
}

/// Page jump dialog shared by the chip in the floating row and the old
/// Back/Next bar.
void showJumpToPageDialog(
  BuildContext context,
  ComicListPagination pagination,
) {
  String value = '';
  showDialog(
    context: App.rootContext,
    builder: (context) {
      return ContentDialog(
        title: "Jump to page".tl,
        content: TextField(
          keyboardType: TextInputType.number,
          decoration: InputDecoration(labelText: "Page".tl),
          inputFormatters: <TextInputFormatter>[
            FilteringTextInputFormatter.digitsOnly,
          ],
          onChanged: (v) {
            value = v;
          },
        ).paddingHorizontal(16),
        actions: [
          Button.filled(
            onPressed: () {
              Navigator.of(context).pop();
              var page = int.tryParse(value);
              if (page == null) {
                context.showMessage(message: "Invalid page".tl);
              } else {
                var maxPage = pagination.maxPage;
                if (page > 0 && (maxPage == null || page <= maxPage)) {
                  pagination.jumpToPage(page);
                } else {
                  context.showMessage(message: "Invalid page".tl);
                }
              }
            },
            child: Text("Jump".tl),
          ),
        ],
      );
    },
  );
}

/// Compact "3/120" page chip for the shell's floating row. Tapping it opens
/// the jump-to-page dialog. Renders nothing until a [ComicList] binds itself,
/// so pages without pagination (multi-part explore pages) show no chip.
class ComicPageChip extends StatelessWidget {
  const ComicPageChip({required this.pagination, super.key});

  final ComicListPagination pagination;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: pagination,
      builder: (context, _) {
        if (!pagination.canJump) return const SizedBox.shrink();
        final colorScheme = context.colorScheme;
        return Tooltip(
          message: "Jump to page".tl,
          child: GlassSurface(
            radius: BorderRadius.circular(20),
            elevated: true,
            floating: true,
            child: InkWell(
              onTap: () => showJumpToPageDialog(context, pagination),
              child: SizedBox(
                height: 40,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Center(
                    child: Text(
                      '${pagination.page}/${pagination.maxPage ?? '?'}',
                      style: Theme.of(context).textTheme.labelLarge?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class ComicList extends StatefulWidget {
  const ComicList({
    super.key,
    this.loadPage,
    this.loadNext,
    this.leadingSliver,
    this.trailingSliver,
    this.errorLeading,
    this.menuBuilder,
    this.controller,
    this.refreshHandlerCallback,
    this.selectionHandlerCallback,
    this.onSelectionStateChanged,
    this.enablePageStorage = false,
    this.enableSelection = false,
    this.scrollbar = true,
    this.scrollbarTopPadding = 0,
    this.pagination,
    this.showPageSelector = true,
    this.forceContinuous = false,
    this.singleGrid = false,
  });

  final Future<Res<List<Comic>>> Function(int page)? loadPage;

  final Future<Res<List<Comic>>> Function(String? next)? loadNext;

  final Widget? leadingSliver;

  final Widget? trailingSliver;

  final Widget? errorLeading;

  final List<MenuEntry> Function(Comic)? menuBuilder;

  final ScrollController? controller;

  final void Function(VoidCallback c)? refreshHandlerCallback;

  /// Receives a callback the host can invoke to enter multi-select mode (e.g.
  /// from a toolbar button), since long-press isn't discoverable for everyone.
  /// Only meaningful together with [enableSelection].
  final void Function(VoidCallback enterSelection)? selectionHandlerCallback;

  /// Fires with the new selecting state whenever multi-select is entered or
  /// exited. Hosts with their own app bar use it to hide that bar while the
  /// grid shows its selection bar, avoiding two stacked bars.
  final void Function(bool selecting)? onSelectionStateChanged;

  final bool enablePageStorage;

  /// When true, comics can be multi-selected (via the long-press menu or the
  /// host's [selectionHandlerCallback] button) to batch-favorite them; on
  /// mobile, a left-swipe quick-favorites a single comic to the configured
  /// Quick Favorite folder. Off by default so other ComicList pages are
  /// unaffected.
  final bool enableSelection;

  /// Whether to overlay a draggable [AppScrollBar] for fast scrolling. On by
  /// default since every ComicList is a top-level comic grid.
  final bool scrollbar;

  /// Top inset for the scrollbar thumb so it clears a top app bar (e.g. a
  /// pinned [Appbar] when [Scaffold.extendBodyBehindAppBar] is used).
  final double scrollbarTopPadding;

  /// Optional live pagination handle. When set, the host owns the page
  /// indicator and can jump pages through it.
  final ComicListPagination? pagination;

  /// Whether to draw the Back / Page x / Next bars. Explore and category pages
  /// turn this off and use a compact chip in the floating row instead.
  final bool showPageSelector;

  /// Loads every page by appending as the user scrolls, ignoring the global
  /// `comicListDisplayMode` setting (explore and category pages always scroll
  /// seamlessly into the next page).
  final bool forceContinuous;
  final bool singleGrid;

  @override
  State<ComicList> createState() => ComicListState();
}

class ComicListState extends State<ComicList> {
  int? _maxPage;

  final Map<int, List<Comic>> _data = {};

  int _page = 1;

  /// First page of the strip in continuous mode. A page jump restarts the
  /// strip here so tapping "page 60" doesn't have to fetch the 59 before it.
  int _startPage = 1;

  String? _error;

  final Map<int, bool> _loading = {};
  int _generation = 0;

  String? _nextUrl;

  late bool enablePageStorage = widget.enablePageStorage;

  bool get _continuous =>
      widget.forceContinuous ||
      appdata.settings['comicListDisplayMode'] != 'paging';

  // ---- Multi-select (only active when widget.enableSelection) ----
  bool _selecting = false;
  final Map<Comic, bool> _selected = {};

  /// Comics currently loaded: the current page in paging mode, every loaded
  /// page in continuous mode. "Select all" is necessarily limited to these —
  /// results on not-yet-loaded pages can't be selected without fetching them.
  List<Comic> get _loadedComics {
    if (!_continuous) return _data[_page] ?? const [];
    return _data.values.expand((e) => e).toList();
  }

  void _enterSelect(Comic c) {
    setState(() {
      _selecting = true;
      _selected[c] = true;
    });
    widget.onSelectionStateChanged?.call(true);
  }

  void _toggleSelect(Comic c) {
    setState(() {
      // remove() returns null when the key was absent → it wasn't selected.
      if (_selected.remove(c) == null) {
        _selected[c] = true;
      }
    });
  }

  void _exitSelect() {
    setState(() {
      _selecting = false;
      _selected.clear();
    });
    widget.onSelectionStateChanged?.call(false);
  }

  /// Enter selection mode without pre-selecting any comic — used by the host's
  /// toolbar button (long-press isn't discoverable for everyone).
  void _enterSelectMode() {
    if (_selecting) return;
    setState(() => _selecting = true);
    widget.onSelectionStateChanged?.call(true);
  }

  /// Quick-favorite [comic] to the configured Quick Favorite folder
  /// (Settings → Local Favorites → Quick Favorite). Falls back to the folder
  /// picker when it isn't set or the folder no longer exists.
  void _quickFavorite(Comic comic) {
    final folder = appdata.settings['quickFavorite'];
    if (folder is! String ||
        folder.isEmpty ||
        !LocalFavoritesManager().folderNames.contains(folder)) {
      addFavorite([comic]);
      return;
    }
    final ok = LocalFavoritesManager().addComic(
      folder,
      favoriteItemFromComic(comic),
    );
    App.rootContext.showMessage(
      message: ok ? "Added to favorites".tl : "Already in favorites".tl,
    );
  }

  /// Remove [comic] from every favorite folder it belongs to.
  void _removeAllFavorites(Comic comic) => _removeAllFavoritesOf([comic]);

  /// Remove each of [comics] from every favorite folder it belongs to.
  void _removeAllFavoritesOf(List<Comic> comics) {
    LocalFavoritesManager().batchDeleteComicsInAllFolders([
      for (final c in comics) ComicID(ComicType.fromKey(c.sourceKey), c.id),
    ]);
    App.rootContext.showMessage(message: "Removed from favorites".tl);
  }

  /// Swipe panes for a grid tile. Mobile only (gated in SliverGridComics).
  ///
  /// Left swipe reveals "Add to collection" then "Add to favorites" (orange,
  /// at the trailing edge); a large left swipe quick-favorites to the
  /// configured folder without a tap. When the comic is already favorited, a
  /// right swipe reveals a red "Cancel favorite" that clears every folder, and
  /// a large right swipe does it without a tap. Neither full swipe removes the
  /// tile — these lists aren't the item's home.
  SwipePanes _favoriteSwipePanes(Comic comic) {
    final favorited = LocalFavoritesManager().isExist(
      comic.id,
      ComicType.fromKey(comic.sourceKey),
    );
    final canCollect = !ComicCollectionStore.isCollectionSourceKey(
      comic.sourceKey,
    );
    return (
      start: favorited
          ? SwipePane(
              extentRatio: 0.3,
              dismissOnFullSwipe: true,
              keepItemOnFullSwipe: true,
              // Clear gap below so resting to reveal the button doesn't trip
              // the quick-cancel.
              dismissThreshold: 0.7,
              onFullSwipe: () => _removeAllFavorites(comic),
              actions: [
                SwipeAction(
                  icon: Icons.heart_broken_outlined,
                  label: "Cancel favorite".tl,
                  onPressed: () => _removeAllFavorites(comic),
                  backgroundColor: const Color(0xFFE53935),
                  foregroundColor: Colors.white,
                ),
              ],
            )
          : null,
      end: SwipePane(
        extentRatio: canCollect ? 0.5 : 0.3,
        dismissOnFullSwipe: true,
        keepItemOnFullSwipe: true,
        dismissThreshold: 0.7,
        onFullSwipe: () => _quickFavorite(comic),
        actions: [
          // Collection sits on the leading side; a collection can't nest.
          if (canCollect)
            SwipeAction(
              icon: Icons.library_books_outlined,
              label: "Add to collection".tl,
              onPressed: () => showAddToCollectionDialog(context, [comic]),
              backgroundColor: context.colorScheme.secondaryContainer,
              foregroundColor: context.colorScheme.onSecondaryContainer,
            ),
          // Favorite sits at the trailing edge, in the common orange.
          SwipeAction(
            icon: Icons.favorite_outline,
            label: "Add to favorites".tl,
            onPressed: () => addFavorite([comic]),
            backgroundColor: const Color(0xFFFF9800),
            foregroundColor: Colors.white,
          ),
        ],
      ),
    );
  }

  List<MenuEntry> _menuBuilderWithSelect(Comic c) {
    return [
      MenuEntry(
        action: MenuAction.select,
        icon: Icons.checklist,
        text: "Multi-Select".tl,
        onClick: () => _enterSelect(c),
      ),
      ...?widget.menuBuilder?.call(c),
    ];
  }

  /// Overflow menu for the multi-select bar: batch favorite, file into a
  /// collection, or clear from all folders. Each action no-ops on an empty
  /// selection.
  Widget _buildSelectMenu() {
    return MenuButton(
      entries: [
        MenuEntry(
          icon: Icons.favorite_outline,
          text: "Add to favorites".tl,
          onClick: () {
            if (_selected.isEmpty) return;
            addFavorite(_selected.keys.toList());
            _exitSelect();
          },
        ),
        // The batch path is the main way a collection gets built: pick the
        // three volumes of one story, then file them together in one step.
        MenuEntry(
          icon: Icons.library_books_outlined,
          text: "Add to collection".tl,
          onClick: () {
            if (_selected.isEmpty) return;
            showAddToCollectionDialog(context, _selected.keys.toList());
            _exitSelect();
          },
        ),
        // Undo a mis-tapped batch favorite: clear the selected comics from
        // every folder in one step.
        MenuEntry(
          icon: Icons.heart_broken_outlined,
          text: "Cancel favorite".tl,
          onClick: () {
            if (_selected.isEmpty) return;
            _removeAllFavoritesOf(_selected.keys.toList());
            _exitSelect();
          },
        ),
      ],
    );
  }

  Widget _buildSelectAppbar() {
    return SliverAppbar(
      leading: Tooltip(
        message: "Cancel".tl,
        child: IconButton(
          icon: const Icon(Icons.close),
          onPressed: _exitSelect,
        ),
      ),
      title: Text(_selected.length.toString()),
      actions: [
        IconButton(
          icon: const Icon(Icons.select_all),
          tooltip: "Select All".tl,
          onPressed: () => setState(() {
            for (final c in _loadedComics) {
              _selected[c] = true;
            }
          }),
        ),
        IconButton(
          icon: const Icon(Icons.deselect),
          tooltip: "Deselect".tl,
          onPressed: _selected.isEmpty
              ? null
              : () => setState(() => _selected.clear()),
        ),
        // Favorite / collection / unfavorite live in an overflow menu, like
        // the other multi-select pages, keeping the bar uncluttered.
        _buildSelectMenu(),
      ],
    );
  }

  /// SliverGridComics configured for the current (normal / selecting) mode.
  SliverGridComics _buildGrid(
    List<Comic> comics, {
    void Function()? onLastItemBuild,
    bool filtered = false,
  }) {
    return SliverGridComics(
      comics: comics,
      hideBlocked: !filtered,
      enableContextMenu: !_selecting,
      onLastItemBuild: onLastItemBuild,
      menuBuilder: _selecting
          ? null
          : (widget.enableSelection
                ? _menuBuilderWithSelect
                : widget.menuBuilder),
      selections: _selecting ? _selected : null,
      onTapWithIndex: _selecting
          ? (comic, heroID, index) => _toggleSelect(comic)
          : null,
      swipeActionBuilder:
          (widget.enableSelection && !_selecting && App.isMobile)
          ? _favoriteSwipePanes
          : null,
    );
  }

  Map<String, dynamic> get state => {
    'maxPage': _maxPage,
    'data': _data,
    'page': _page,
    'startPage': _startPage,
    'error': _error,
    'loading': _loading,
    'nextUrl': _nextUrl,
  };

  void restoreState(Map<String, dynamic>? state) {
    if (state == null || !enablePageStorage) {
      return;
    }
    _maxPage = state['maxPage'];
    _clearGrids();
    if (!identical(_data, state['data'])) {
      _data.clear();
      _data.addAll(state['data']);
    }
    _page = state['page'];
    _startPage = state['startPage'] ?? state['page'] ?? 1;
    _error = state['error'];
    // Loads from a previous State cannot complete in this one.
    if (!identical(_loading, state['loading'])) _loading.clear();
    _nextUrl = state['nextUrl'];
    _publishPagination();
  }

  void storeState() {
    // A page load can finish after the list was popped; `State.context` throws
    // once the element is unmounted.
    if (!enablePageStorage || !mounted) return;
    PageStorage.of(context).writeState(context, state);
  }

  void refresh() {
    _generation++;
    _clearGrids();
    _data.clear();
    _page = 1;
    _startPage = 1;
    _maxPage = null;
    _error = null;
    _nextUrl = null;
    _loading.clear();
    _publishPagination();
    storeState();
    setState(() {});
  }

  /// Push the current page / max page into the host's [ComicListPagination].
  void _publishPagination() {
    if (!mounted) return;
    (widget.pagination ?? _ownPagination)?._sync(
      page: _page,
      maxPage: _maxPage,
    );
  }

  /// Handle used by the built-in jump dialog when the host supplied none.
  ComicListPagination get _paginationHandle {
    final own = _ownPagination ??= ComicListPagination();
    own._jump = (page) {
      if (mounted) jumpToPage(page);
    };
    return widget.pagination ?? own;
  }

  /// Host-side page jump (chip in the floating row).
  void jumpToPage(int page) {
    if (!mounted) return;
    _generation++;
    _loading.clear();
    _clearGrids();
    setState(() {
      _error = null;
      _data.clear();
      if (widget.loadPage != null) {
        _startPage = page;
        _page = page;
      } else {
        // Next-token sources can only be walked forward from the start.
        _startPage = 1;
        _page = 1;
        _nextUrl = null;
        _maxPage = null;
      }
    });
    _publishPagination();
    storeState();
    _loadPage(page);
  }

  @override
  void initState() {
    super.initState();
    _bindPagination();
  }

  void _bindPagination() {
    final handle = _paginationHandle;
    handle._jump = (page) {
      if (!mounted) return;
      jumpToPage(page);
    };
    // A restored list already knows its page count.
    handle._sync(page: _page, maxPage: _maxPage);
  }

  @override
  void didUpdateWidget(covariant ComicList oldWidget) {
    super.didUpdateWidget(oldWidget);
    _clearGrids();
    if (!identical(oldWidget.pagination, widget.pagination)) {
      _bindPagination();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _clearGrids();
    restoreState(PageStorage.of(context).readState(context));
    widget.refreshHandlerCallback?.call(refresh);
    widget.selectionHandlerCallback?.call(_enterSelectMode);
  }

  void remove(Comic c) {
    _clearGrids();
    if (_data[_page] == null || !_data[_page]!.remove(c)) {
      for (var page in _data.values) {
        if (page.remove(c)) {
          break;
        }
      }
    }
    setState(() {});
  }

  Widget _buildPageSelector() {
    return Row(
      children: [
        FilledButton(
          onPressed: _page > 1
              ? () {
                  setState(() {
                    _error = null;
                    _page--;
                  });
                  _publishPagination();
                }
              : null,
          child: Text("Back".tl),
        ).fixWidth(84),
        Expanded(
          child: Center(
            child: Material(
              color: Theme.of(context).colorScheme.surfaceContainer,
              borderRadius: BorderRadius.circular(8),
              child: InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => showJumpToPageDialog(context, _paginationHandle),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 6,
                  ),
                  child: Text("Page $_page / ${_maxPage ?? '?'}"),
                ),
              ),
            ),
          ),
        ),
        FilledButton(
          onPressed: _page < (_maxPage ?? (_page + 1))
              ? () {
                  setState(() {
                    _error = null;
                    _page++;
                  });
                  _publishPagination();
                }
              : null,
          child: Text("Next".tl),
        ).fixWidth(84),
      ],
    ).paddingVertical(8).paddingHorizontal(16);
  }

  /// Fallback handle for the jump dialog when the host didn't supply one.
  ComicListPagination? _ownPagination;

  Widget _buildSliverPageSelector() {
    return SliverToBoxAdapter(child: _buildPageSelector());
  }

  Future<void> _loadPage(int page) async {
    if (widget.loadPage == null && widget.loadNext == null) {
      _error = "loadPage and loadNext can't be null at the same time";
      Future.microtask(() {
        if (mounted) setState(() {});
      });
      return;
    }
    if (_data[page] != null || _loading[page] == true) {
      return;
    }
    _loading[page] = true;
    final generation = _generation;
    try {
      if (widget.loadPage != null) {
        final res = await Future.sync(() => widget.loadPage!(page));
        if (!mounted || generation != _generation) return;
        if (res.success) {
          if (res.data.isEmpty) {
            setState(() {
              _data[page] = const [];
              _maxPage ??= page;
            });
          } else {
            setState(() {
              _data[page] = res.data;
              if (res.subData != null && res.subData is int) {
                _maxPage = res.subData;
              }
            });
            _mirrorComicsToDomain(res.data);
          }
        } else {
          setState(() {
            _error = res.errorMessage ?? "Unknown error".tl;
          });
        }
      } else {
        try {
          while (_data[page] == null && mounted && generation == _generation) {
            await _fetchNext(generation);
            if (_maxPage != null && page > _maxPage!) break;
          }
          if (mounted && generation == _generation) {
            setState(() {});
          }
        } catch (e) {
          if (mounted && generation == _generation) {
            setState(() {
              _error = e.toString();
            });
          }
        }
      }
    } catch (error, stack) {
      if (mounted && generation == _generation) {
        setState(() => _error = error.toString());
        Log.error('ComicList', error, stack);
      }
    } finally {
      if (mounted && generation == _generation) {
        _loading[page] = false;
        _publishPagination();
        storeState();
      }
    }
  }

  Future<void> _fetchNext(int generation) async {
    var res = await widget.loadNext!(_nextUrl);
    if (!mounted || generation != _generation) return;
    _data[_data.length + 1] = res.data;
    if (res.subData == null) {
      _maxPage = _data.length;
    } else {
      _nextUrl = res.subData;
    }
  }

  void _mirrorComicsToDomain(List<Comic> comics) {
    // Online and cloud pages both mirror synchronously to SQLite.
    final pending = List<Comic>.of(comics);
    _pageMirrors = _pageMirrors.then((_) => _mirrorPage(pending));
  }

  static Future<void> _pageMirrors = Future<void>.value();

  static Future<void> _mirrorPage(List<Comic> comics) async {
    const repo = ComicStateRepository();
    final scheduler = SchedulerBinding.instance;
    for (final comic in comics) {
      // Priority.idle repeatedly queues zero-delay timers while a ticker is
      // running. Yield to the next frame instead, at most one row per frame
      // across all pages, even if a loading animation never settles.
      if (scheduler.transientCallbackCount > 0) {
        await scheduler.endOfFrame;
      }
      await Future<void>.delayed(Duration.zero);
      try {
        repo.mirrorComic(comic);
      } catch (_) {}
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget child = _continuous ? buildContinuousMode() : buildPagingMode();
    if (widget.enableSelection) {
      // While selecting, the system back gesture / button cancels selection
      // instead of leaving the page.
      child = PopScope(
        canPop: !_selecting,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && _selecting) _exitSelect();
        },
        child: child,
      );
    }
    // The compact page chip is drawn by the hosting page (it needs to stay on
    // top of every list variant — ComicList, multi-part lists, mixed pages),
    // so nothing is overlaid here.
    return child;
  }

  Widget buildPagingMode() {
    if (_error != null) {
      return Column(
        children: [
          if (widget.errorLeading != null) widget.errorLeading!,
          if (widget.showPageSelector) _buildPageSelector(),
          Expanded(
            child: NetworkError(
              withAppbar: false,
              message: _error!,
              retry: () {
                setState(() {
                  _error = null;
                });
              },
            ),
          ),
        ],
      );
    }
    if (_data[_page] == null) {
      _loadPage(_page);
      return Column(
        children: [
          if (widget.errorLeading != null) widget.errorLeading!,
          const Expanded(child: Center(child: CircularProgressIndicator())),
        ],
      );
    }
    return SmoothCustomScrollView(
      key: enablePageStorage ? PageStorageKey('scroll$_page') : null,
      controller: widget.controller,
      scrollbar: widget.scrollbar,
      scrollbarTopPadding: widget.scrollbarTopPadding,
      slivers: [
        if (_selecting)
          _buildSelectAppbar()
        else if (widget.leadingSliver != null)
          widget.leadingSliver!,
        if (widget.showPageSelector && _maxPage != 1)
          _buildSliverPageSelector(),
        _buildGrid(_data[_page] ?? const []),
        if (widget.showPageSelector &&
            _data[_page]!.length > 6 &&
            _maxPage != 1)
          _buildSliverPageSelector(),
        if (widget.trailingSliver != null) widget.trailingSliver!,
      ],
    );
  }

  final _firstGrid = GlobalKey();
  final _pageGrids = <int, SliverGridComics>{};
  var _visibleComics = <Comic>[];
  final _pageStarts = <(int, int)>[];
  int? _tailGrid;
  int? _tailPage;
  int? _columns;

  void _refilter() => setState(_clearGrids);

  void _clearGrids() {
    _pageGrids.clear();
    _visibleComics = <Comic>[];
    _pageStarts.clear();
    _tailGrid = _tailPage = null;
  }

  void _loadAfter(int? grid) {
    final page = _tailPage;
    if (!mounted ||
        page == null ||
        grid != _tailGrid ||
        _error != null ||
        (_maxPage != null && page >= _maxPage!)) {
      return;
    }
    _loadPage(page + 1);
  }

  // Only the final grid may have a partial row. Borrow from subsequent
  // batches, even when a whole batch fits into the preceding row.
  List<Widget> _packedGrids(List<int> pages, int columns) {
    if (_columns != columns) {
      _pageGrids.clear();
      _columns = columns;
    }
    for (final page in pages) {
      if (_tailPage != null && page <= _tailPage!) continue;
      final start = _visibleComics.length;
      _visibleComics.addAll(_data[page]!.where((c) => isBlocked(c) == null));
      if (_visibleComics.length > start) _pageStarts.add((page, start));
      _tailPage = page;
    }

    // Empty or fully filtered pages have no new tile to request the next one.
    if (_pageStarts.lastOrNull?.$1 != pages.last && _error == null) {
      final generation = _generation;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && generation == _generation && _tailPage == pages.last) {
          _loadAfter(_tailGrid);
        }
      });
    }
    // A sliver per source page forces Flutter to keep at least one tile
    // laid out per page. A large folder needs a single lazy viewport.
    final source = _visibleComics.firstOrNull?.sourceKey;
    if (source != null &&
        !widget.enableSelection &&
        widget.menuBuilder == null &&
        (widget.singleGrid || WebDavLibraryEngines.find(source) != null)) {
      _tailGrid = pages.first;
      return [
        _FolderGrid(
          key: _firstGrid,
          comics: _visibleComics,
          onEnd: () => _loadAfter(pages.first),
        ),
      ];
    }
    final grids = <Widget>[];
    var start = 0;
    for (var i = 0; i < _pageStarts.length; i++) {
      final grid = _pageStarts[i].$1;
      final next = i + 1 < _pageStarts.length
          ? _pageStarts[i + 1].$2
          : _visibleComics.length;
      if (next <= start) continue; // Entire batch filled the previous row.
      final end = (((next + columns - 1) ~/ columns) * columns).clamp(
        0,
        _visibleComics.length,
      );
      _tailGrid = grid;
      final cached = _pageGrids[grid];
      final reuse = !widget.enableSelection && widget.menuBuilder == null;
      final child =
          reuse && cached != null && cached.comics.length == end - start
          ? cached
          : _buildGrid(
              _visibleComics.sublist(start, end),
              onLastItemBuild: () => _loadAfter(grid),
              filtered: true,
            );
      if (reuse) _pageGrids[grid] = child;
      grids.add(
        KeyedSubtree(
          key: grids.isEmpty ? _firstGrid : ValueKey(grid),
          child: child,
        ),
      );
      start = end;
    }
    return grids;
  }

  int? _pageAtOffset(double pixels) {
    final sliver = _firstGrid.currentContext?.findRenderObject();
    if (_pageStarts.isEmpty ||
        sliver is! RenderSliverGrid ||
        sliver.geometry == null) {
      return null;
    }
    final layout = sliver.gridDelegate.getLayout(sliver.constraints);
    if (layout is! SliverGridRegularTileLayout || layout.mainAxisStride <= 0) {
      return null;
    }
    final row =
        ((pixels + 2 - sliver.constraints.precedingScrollExtent) /
                layout.mainAxisStride)
            .floor();
    if (row <= 0) return _pageStarts.first.$1;
    final lastIndex = (row + 1) * layout.crossAxisCount - 1;
    var low = 0, high = _pageStarts.length;
    while (low + 1 < high) {
      final mid = (low + high) ~/ 2;
      if (_pageStarts[mid].$2 <= lastIndex) {
        low = mid;
      } else {
        high = mid;
      }
    }
    return _pageStarts[low].$1;
  }

  /// Keep the page chip in sync with what is actually on screen, in both
  /// scroll directions.
  void _syncVisiblePage(double pixels) {
    final page = _pageAtOffset(pixels);
    if (page == null || page == _page || !mounted) return;
    _page = page;
    _publishPagination();
    storeState();
  }

  Widget buildContinuousMode() {
    if (_error != null && _data.isEmpty) {
      return Column(
        children: [
          if (widget.errorLeading != null) widget.errorLeading!,
          if (widget.showPageSelector) _buildPageSelector(),
          Expanded(
            child: NetworkError(
              withAppbar: false,
              message: _error!,
              retry: () {
                setState(() {
                  _error = null;
                });
              },
            ),
          ),
        ],
      );
    }
    if (_data[_startPage] == null) {
      _loadPage(_startPage);
      return Column(
        children: [
          if (widget.errorLeading != null) widget.errorLeading!,
          const Expanded(child: Center(child: CircularProgressIndicator())),
        ],
      );
    }
    if (widget.singleGrid && _startPage == 1 &&
        _data[1]!.isEmpty && _maxPage == 1) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('No comics'.tl),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: refresh,
              icon: const Icon(Icons.refresh),
              label: Text('Refresh'.tl),
            ),
          ],
        ),
      );
    }
    final pages = _data.keys.where((e) => e >= _startPage).toList()..sort();
    return LayoutBuilder(
      builder: (context, constraints) {
        final columns = SliverGridDelegateWithComics().columnsForWidth(
          constraints.maxWidth,
        );
        final lastPage = pages.last;
        // A stable key keeps the scroll position while pages are appended (the
        // old key embeds _page, so every page change rebuilt the scroll view and
        // threw the user back to the top). Jumping resets it via _startPage.
        return NotificationListener<ScrollNotification>(
          onNotification: (notification) {
            if (notification.depth != 0) return false;
            if (notification is ScrollUpdateNotification ||
                notification is ScrollEndNotification) {
              _syncVisiblePage(notification.metrics.pixels);
            }
            return false;
          },
          child: SmoothCustomScrollView(
            // Must stay a PageStorageKey: with no key in the scroll path the
            // scroll position and the list state shared the same PageStorage
            // slot, so the position cast the stored map to double and crashed.
            key: PageStorageKey('continuous-scroll-$_startPage'),
            scrollCacheExtent: ScrollCacheExtent.viewport(
              // Keep short lists resident when reversing a fling.
              lastPage == _maxPage && pages.length <= 3 ? 1.75 : 1,
            ),
            controller: widget.controller,
            scrollbar: widget.scrollbar,
            scrollbarTopPadding: widget.scrollbarTopPadding,
            slivers: [
              if (_selecting)
                _buildSelectAppbar()
              else if (widget.leadingSliver != null)
                widget.leadingSliver!,
              ..._packedGrids(pages, columns),
              if (_visibleComics.isEmpty && _error == null &&
                  _maxPage != null && lastPage >= _maxPage!)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(
                    child: OutlinedButton.icon(
                      onPressed: refresh,
                      icon: const Icon(Icons.refresh),
                      label: Text("${'No comics'.tl} · ${'Refresh'.tl}"),
                    ),
                  ),
                ),
              if (_error != null)
                SliverToBoxAdapter(
                  child: Column(
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.error_outline),
                          const SizedBox(width: 8),
                          Expanded(child: Text(_error!, maxLines: 3)),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Center(
                        child: OutlinedButton(
                          onPressed: () {
                            setState(() {
                              _error = null;
                              _pageGrids.remove(_tailGrid);
                            });
                          },
                          child: Text("Retry".tl),
                        ),
                      ),
                    ],
                  ).paddingHorizontal(16).paddingVertical(8),
                )
              else if (_maxPage == null || lastPage < _maxPage!)
                const SliverListLoadingIndicator(),
              // Room for the page chip drawn over the list's bottom left corner.
              if (!widget.showPageSelector)
                const SliverToBoxAdapter(child: SizedBox(height: 48)),
              if (widget.trailingSliver != null) widget.trailingSliver!,
            ],
          ),
        );
      },
    );
  }
}
