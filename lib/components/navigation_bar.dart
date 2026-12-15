part of 'components.dart';

/// A floating quick-nav bar on the bottom right with quick access to the
/// panes. Replaces the previous side pane / bottom bar layout. Hidden while
/// a route is pushed over the main view (reader etc). Search and settings
/// are pane pages too, so the bar never needs to survive over a route.
const _kFloatingBarHeight = 55.0;
const _kFloatingBarIconSize = 35.0;

class PaneItemEntry {
  const PaneItemEntry({
    required this.label,
    required this.icon,
    required this.activeIcon,
  });

  final String label;
  final IconData icon;
  final IconData activeIcon;
}

class NaviPane extends StatefulWidget {
  const NaviPane({
    required this.paneItems,
    required this.pageBuilder,
    required this.initialPage,
    required this.onPageChanged,
    required this.observer,
    required this.navigatorKey,
    super.key,
  });

  final List<PaneItemEntry> paneItems;

  final PageBuilder pageBuilder;
  final int initialPage;
  final void Function(int index) onPageChanged;
  final NaviObserver observer;
  final GlobalKey<NavigatorState> navigatorKey;

  static NaviPaneState of(BuildContext context) {
    return context.findAncestorStateOfType<NaviPaneState>()!;
  }

  /// Null when the context is not inside the shell (e.g. a page pushed on the
  /// root navigator).
  static NaviPaneState? maybeOf(BuildContext context) {
    return context.findAncestorStateOfType<NaviPaneState>();
  }

  /// Right inset a page-level control (the page chip) should use so it sits
  /// right next to the floating bar instead of the screen edge. Falls back to
  /// the plain margin when the shell bar is not shown.
  static double floatingBarInset(BuildContext context) {
    final barWidth = maybeOf(context)?.floatingBarWidth;
    if (barWidth == null) return 16;
    return math.max(16, MediaQuery.paddingOf(context).right) + barWidth + 8;
  }

  /// Bottom inset for a page-level control of [height] so it is vertically
  /// centered on the floating bar.
  static double floatingBarBottom(BuildContext context, double height) {
    final padding = MediaQuery.paddingOf(context).bottom;
    final barWidth = maybeOf(context)?.floatingBarWidth;
    if (barWidth == null) return 16 + padding;
    return 16 + padding + (_kFloatingBarHeight - height) / 2;
  }

  @override
  State<NaviPane> createState() => NaviPaneState();
}

class NaviPaneState extends State<NaviPane>
    with SingleTickerProviderStateMixin {
  var _currentPage = 0;

  final listeners = <void Function()>[];

  void addListener(void Function() callback) {
    listeners.add(callback);
  }

  void removeListener(void Function() callback) {
    listeners.remove(callback);
  }

  void notifyListeners() {
    for (var l in listeners) {
      l();
    }
  }

  void addNaviItemTapListener(void Function(int index) callback) {
    _naviItemTapListeners.add(callback);
  }

  void removeNaviItemTapListener(void Function(int index) callback) {
    _naviItemTapListeners.remove(callback);
  }

  final _naviItemTapListeners = <void Function(int index)>[];

  void _notifyNaviItemTapListeners(int index) {
    for (var l in _naviItemTapListeners.toList()) {
      l(index);
    }
  }

  int get currentPage => _currentPage;

  /// Extra controls the current pane renders with the floating bar: [leading]
  /// sits on the bar's own row to its left (the explore page's "3/120" page
  /// chip), [trailing] is an action above the bar (the explore filter button),
  /// in the slot the old refresh button used.
  /// Owners that put controls on the floating bar, oldest first. The last one
  /// wins: a pushed list page (the category page) registers later and takes
  /// the row over from the pane beneath it, and the pane's own controls come
  /// back once that page clears them.
  final List<_FloatingEntry> _floatingEntries = [];

  _FloatingEntry? get _floatingTop =>
      _floatingEntries.isEmpty ? null : _floatingEntries.last;

  Widget? get floatingLeading => _floatingTop?.leading;

  Widget? get floatingTrailing => _floatingTop?.trailing;

  /// Update the content of an [owner] that already registered.
  void setFloatingContent({
    required Object owner,
    Widget? leading,
    Widget? trailing,
  }) {
    final entry = _entryOf(owner);
    if (entry == null) return;
    if (identical(entry.leading, leading) &&
        identical(entry.trailing, trailing)) {
      return;
    }
    entry.leading = leading;
    entry.trailing = trailing;
    _scheduleFloatingUpdate();
  }

  /// Register [owner] (appended last, so it wins over earlier owners) and set
  /// its content.
  void takeFloatingContent({
    required Object owner,
    Widget? leading,
    Widget? trailing,
  }) {
    final entry = _entryOf(owner);
    if (entry == null) {
      _floatingEntries.add(
        _FloatingEntry(owner: owner, leading: leading, trailing: trailing),
      );
    } else {
      if (identical(entry.leading, leading) &&
          identical(entry.trailing, trailing)) {
        return;
      }
      entry.leading = leading;
      entry.trailing = trailing;
    }
    _scheduleFloatingUpdate();
  }

  void clearFloatingContent(Object owner) {
    final length = _floatingEntries.length;
    _floatingEntries.removeWhere((e) => identical(e.owner, owner));
    if (_floatingEntries.length == length) return;
    _scheduleFloatingUpdate();
  }

  _FloatingEntry? _entryOf(Object owner) {
    for (final entry in _floatingEntries) {
      if (identical(entry.owner, owner)) return entry;
    }
    return null;
  }

  /// Pane content is rebuilt inside its route's build, so a direct setState
  /// from there would throw; defer one frame instead.
  void _scheduleFloatingUpdate() {
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() {});
    });
  }

  set currentPage(int value) {
    _currentPage = value;
    updateWidget();
  }

  /// Jump to a pane with the given [index] if it differs from the current one,
  /// otherwise scroll the page to the top.
  void updatePage(int index) {
    // The bar can be visible over a pushed page (category list). A pane tap has
    // to return to the shell first: otherwise the pane switches underneath an
    // opaque route and the tap looks like it did nothing.
    if (_navigatorStackLength > 1) {
      widget.navigatorKey.currentState?.popUntil((route) => route.isFirst);
    }
    if (index == _currentPage) {
      _notifyNaviItemTapListeners(index);
      return;
    }
    _paneBackHandler = null;
    setState(() {
      _currentPage = index;
      widget.onPageChanged(index);
    });
    // The page lives inside the Navigator's route; the route must rebuild for
    // the switch animation to run (NaviPane's setState alone doesn't reach it).
    _mainViewUpdateHandler?.call();
  }

  /// Finds the pane whose label is [label], for jumping between panes.
  /// Returns null when no such pane exists.
  int? indexOfPane(String label) {
    final index =
        widget.paneItems.indexWhere((element) => element.label == label);
    return index == -1 ? null : index;
  }

  void updateWidget() {
    setState(() {});
    for (var l in listeners.toList()) {
      l();
    }
  }

  /// Set by [_NaviMainView] so pane switches can rebuild the route content.
  void Function()? _mainViewUpdateHandler;

  late AnimationController controller;

  @override
  void initState() {
    _currentPage = widget.initialPage;
    controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 250),
    );
    super.initState();
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  void handleMainViewUpdate() {
    updateWidget();
  }

  late double sideInsets = 0;

  bool get canPop =>
      _navigatorStackLength > 1 ||
      (!App.isDesktop && _currentPage != 0);

  var _navigatorStackLength = 1;

  /// The bar belongs to the main view: it hides while a route is stacked
  /// above (reader, comic page, ...), except for the few list pages pushed with
  /// [AppPageRoute.keepsShellBar] (the category list), which keep it so their
  /// page chip has a home.
  bool get _shouldShowFloatingBar =>
      _navigatorStackLength <= 1 || _topRouteKeepsShellBar;

  bool get _topRouteKeepsShellBar {
    final routes = widget.observer.routes;
    if (routes.isEmpty) return false;
    final top = routes.last;
    return top is AppPageRoute && top.keepsShellBar;
  }

  /// Width of the floating bar, or null while the bar is hidden. Pages use it
  /// to park their page chip right next to the bar.
  double? get floatingBarWidth =>
      _shouldShowFloatingBar ? widget.paneItems.length * 53.0 + 4 : null;

  /// Lets the active pane consume the system back gesture before the shell
  /// decides to switch panes or leave the app. Home's edit mode registers
  /// here so back exits editing instead of being swallowed at the root pane.
  VoidCallback? _paneBackHandler;

  void setPaneBackHandler(VoidCallback? handler) {
    _paneBackHandler = handler;
  }

  final _heroController = MaterialApp.createMaterialHeroController();

  Widget buildMainView() {
    return HeroControllerScope(
      controller: _heroController,
      child: PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, result) {
          if (didPop) return;
          if (_navigatorStackLength > 1) {
            widget.navigatorKey.currentState?.pop();
          } else if (!App.isDesktop && _currentPage != 0) {
            // Reuse the pane switch: it also rebuilds the route content, so
            // the bar and the page change together. Setting the index alone
            // only updated the bar and left the pane on screen.
            updatePage(0);
          } else {
            final handler = _paneBackHandler;
            if (handler != null) {
              handler();
            } else if (App.isAndroid || App.isOhos) {
              // At the home pane there is nothing left to pop: system back
              // leaves the app instead of being swallowed.
              unawaited(SystemNavigator.pop());
            }
          }
        },
        child: NotificationListener<NavigationNotification>(
          onNotification: (notification) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              setState(() {
                _navigatorStackLength = widget.observer.routes.length;
              });
            });
            return false;
          },
          child: Navigator(
            key: widget.navigatorKey,
            observers: [widget.observer],
            onGenerateRoute: (settings) {
              return AppPageRoute(
                builder: (context) {
                  return _NaviMainView(state: this);
                },
              );
            },
          ),
        ),
      ),
    );
  }

  Widget buildMainViewContent() {
    return widget.pageBuilder(_currentPage);
  }

  /// Icons sit on a plain strip; the selected pane shows the pill highlight
  /// behind its icon. The press/selected state is drawn by one container
  /// (highlight + icon color together), no IconButton is layered on top —
  /// a tap layer above the highlight was why the highlight could get hidden.
  Widget _buildFloatingItem({
    required IconData icon,
    required String tooltip,
    required bool active,
    required void Function() onTap,
  }) {
    var colorScheme = context.colorScheme;
    return Tooltip(
      message: tooltip,
      child: _PressableItem(
        width: _kFloatingBarIconSize + 18,
        height: _kFloatingBarHeight,
        onTap: onTap,
        builder: (context, pressed) {
          final highlighted = active || pressed;
          return AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            width: _kFloatingBarIconSize + 18,
            height: _kFloatingBarIconSize + 14,
            decoration: BoxDecoration(
              color: active
                  ? colorScheme.secondaryContainer
                  : pressed
                  ? colorScheme.secondaryContainer.toOpacity(0.45)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(
              icon,
              size: _kFloatingBarIconSize,
              // `secondary` is a muted tone; thin outlined glyphs (search,
              // settings) become near-invisible on it. onSurfaceVariant is
              // dark enough to read at rest while staying below the active
              // color in emphasis.
              color: highlighted
                  ? colorScheme.onSecondaryContainer
                  : colorScheme.onSurfaceVariant,
            ),
          );
        },
      ),
    );
  }

  Widget buildFloatingBar() {
    var items = <Widget>[];
    for (var i = 0; i < widget.paneItems.length; i++) {
      var item = widget.paneItems[i];
      items.add(
        _buildFloatingItem(
          icon: _currentPage == i ? item.activeIcon : item.icon,
          tooltip: item.label,
          active: _currentPage == i,
          onTap: () => updatePage(i),
        ),
      );
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
      decoration: BoxDecoration(
        color: context.colorScheme.surfaceContainerHigh.toOpacity(0.9),
        borderRadius: BorderRadius.circular(_kFloatingBarHeight / 2),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: items,
      ),
    );
  }

  /// Bottom right stack: a pane action (e.g. the explore filter button) sits
  /// above the nav bar, exactly where the old refresh button used to be, and
  /// the page chip stays on the bar's row to its left. Only the parts a pane
  /// registered are present.
  Widget buildFloatingStack() {
    final rowChildren = <Widget>[];
    if (floatingLeading != null) {
      rowChildren.add(floatingLeading!);
      rowChildren.add(const SizedBox(width: 8));
    }
    rowChildren.add(buildFloatingBar());
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (floatingTrailing != null) ...[
          floatingTrailing!,
          const SizedBox(height: 8),
        ],
        Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: rowChildren,
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    Widget content = Stack(
      children: [
        Positioned.fill(
          child: buildMainView(),
        ),
        // The bar belongs to the main view and hides while a route is stacked
        // above (reader, comic page, ...). Search and settings are pane pages,
        // so the bar never needs to survive over a pushed route.
        // Structure: refresh/secondary action buttons on top, nav bar below.
        Positioned(
          right: math.max(16, context.padding.right),
          bottom: 16 + context.padding.bottom,
          child: Align(
            alignment: Alignment.bottomRight,
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 150),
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
              child: _shouldShowFloatingBar
                  ? KeyedSubtree(
                      key: const ValueKey('floating-bar'),
                      child: buildFloatingStack(),
                    )
                  : const SizedBox(key: ValueKey('floating-bar-hidden')),
            ),
          ),
        ),
      ],
    );
    if (App.isIOS) {
      return PhysicalModel(
        color: context.colorScheme.surface,
        elevation: 0,
        child: content,
      );
    }
    return content;
  }
}

/// A self-drawn tap target: tracks the press state and hands it to [builder],
/// which paints the pressed/selected visuals itself. No IconButton/InkWell is
/// layered above the visuals, so nothing can cover the highlight.
/// One page's controls on the floating bar (see [NaviPaneState.takeFloatingContent]).
class _FloatingEntry {
  _FloatingEntry({required this.owner, this.leading, this.trailing});

  final Object owner;
  Widget? leading;
  Widget? trailing;
}

class _PressableItem extends StatefulWidget {
  const _PressableItem({
    required this.width,
    required this.height,
    required this.onTap,
    required this.builder,
  });

  final double width;
  final double height;
  final void Function() onTap;
  final Widget Function(BuildContext context, bool pressed) builder;

  @override
  State<_PressableItem> createState() => _PressableItemState();
}

class _PressableItemState extends State<_PressableItem> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onTap: widget.onTap,
        child: SizedBox(
          width: widget.width,
          height: widget.height,
          child: Center(
            child: widget.builder(context, _pressed),
          ),
        ),
      ),
    );
  }
}

typedef NaviItemTapListener = void Function(int);
typedef PageBuilder = Widget Function(int page);

class NaviObserver extends NavigatorObserver implements Listenable {
  var routes = Queue<Route>();

  int get pageCount {
    int count = 0;
    for (var route in routes) {
      if (route is AppPageRoute) {
        count++;
      }
    }
    return count;
  }

  @override
  void didPop(Route route, Route? previousRoute) {
    routes.removeLast();
    notifyListeners();
  }

  @override
  void didPush(Route route, Route? previousRoute) {
    routes.addLast(route);
    notifyListeners();
  }

  @override
  void didRemove(Route route, Route? previousRoute) {
    routes.remove(route);
    notifyListeners();
  }

  @override
  void didReplace({Route? newRoute, Route? oldRoute}) {
    routes.remove(oldRoute);
    if (newRoute != null) {
      routes.add(newRoute);
    }
    notifyListeners();
  }

  final List<VoidCallback> listeners = [];

  @override
  void addListener(VoidCallback listener) {
    listeners.add(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    listeners.remove(listener);
  }

  void notifyListeners() {
    for (var listener in listeners) {
      listener();
    }
  }
}

class _NaviMainView extends StatefulWidget {
  const _NaviMainView({required this.state});

  final NaviPaneState state;

  @override
  State<_NaviMainView> createState() => _NaviMainViewState();
}

class _NaviMainViewState extends State<_NaviMainView> {
  @override
  void initState() {
    widget.state.widget.observer.addListener(onRebuild);
    widget.state._mainViewUpdateHandler = () {
      setState(() {});
    };
    super.initState();
  }

  void onRebuild() {
    setState(() {});
  }

  @override
  void dispose() {
    widget.state.widget.observer.removeListener(onRebuild);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    var state = widget.state;
    final media = MediaQuery.of(context);
    final avoidGestures = App.isIOS ||
        (App.isAndroid && media.orientation == Orientation.landscape);
    final padding = media.padding;
    return SizedBox.expand(
      child: MediaQuery(
        data: avoidGestures
            ? media.copyWith(padding: padding.copyWith(
                left: math.max(padding.left, media.systemGestureInsets.left),
                right: math.max(padding.right, media.systemGestureInsets.right),
              ))
            : media,
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 250),
          reverseDuration: const Duration(milliseconds: 250),
          switchInCurve: Curves.easeInOutCubicEmphasized,
          switchOutCurve: Curves.easeInOutCubicEmphasized.flipped,
          child: Container(
            key: ValueKey(state.currentPage),
            child: state.buildMainViewContent(),
          ),
        ),
      ),
    );
  }
}
