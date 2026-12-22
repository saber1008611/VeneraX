part of 'components.dart';

/// A floating quick-nav bar on the bottom right with quick access to the
/// panes. Replaces the previous side pane / bottom bar layout. Hidden while
/// a route is pushed over the main view (reader etc). Search and settings
/// are pane pages too, so the bar never needs to survive over a route.
const _kFloatingBarHeight = 55.0;
const _kFloatingBarIconSize = 28.0;
const _barWidthPerItem = 53.0;
const _barHeight = _kFloatingBarHeight + 4;
const _barMargin = 16.0;
const _actionGap = 8.0;
const _actionSize = 55.0;

class _BarGeometry extends InheritedWidget {
  const _BarGeometry({
    required this.width,
    required this.position,
    required this.action,
    required this.chip,
    required this.safeBottom,
    required super.child,
  });
  final double? width;
  final String position;
  final bool action, chip;
  final double safeBottom;

  bool stackChip(BuildContext context) =>
      width != null &&
      MediaQuery.sizeOf(context).width -
              MediaQuery.paddingOf(context).horizontal <
          width! +
              2 * _barMargin +
              (position == 'center' ? 2 : 1) * (_actionGap + 116);

  @override
  bool updateShouldNotify(_BarGeometry oldWidget) =>
      width != oldWidget.width ||
      position != oldWidget.position ||
      action != oldWidget.action ||
      safeBottom != oldWidget.safeBottom ||
      chip != oldWidget.chip;
}

class PaneItemEntry {
  const PaneItemEntry({
    required this.label,
    required this.icon,
    required this.activeIcon,
    this.hasPageChip = false,
  });

  final String label;
  final IconData icon;
  final IconData activeIcon;
  final bool hasPageChip;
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

  static _BarGeometry? _geometry(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_BarGeometry>();

  /// Use as scrollable tail padding, never as a fixed viewport reduction.
  static double scrollBottom(BuildContext context) {
    final bar = _geometry(context);
    final safe = MediaQuery.paddingOf(context).bottom;
    if (bar?.width == null || GlassPanel.inside(context)) return safe;
    final extra = bar!.action
        ? _actionSize + _actionGap
        : bar.chip && bar.stackChip(context)
        ? 40 + _actionGap
        : 0.0;
    return math.max(safe, bar.safeBottom) +
        _barMargin +
        _barHeight +
        extra +
        12;
  }

  static Widget pageChip(BuildContext context, Widget child) {
    final left = _geometry(context)?.position == 'left';
    final inset = floatingBarInset(context);
    return Positioned(
      left: left ? inset : null,
      right: left ? null : inset,
      bottom: floatingBarBottom(context, 40),
      child: child,
    );
  }

  /// Inset a page-level control (the page chip) should use so it sits
  /// right next to the floating bar instead of the screen edge. Falls back to
  /// the plain margin when the shell bar is not shown.
  static double floatingBarInset(BuildContext context) {
    final bar = _geometry(context);
    final padding = MediaQuery.paddingOf(context);
    final left = math.max(_barMargin, padding.left);
    final edge = math.max(_barMargin, padding.right);
    if (bar?.width == null) return edge;
    final right = switch (bar!.position) {
      'left' => left,
      'center' =>
        edge +
            math.max(
              0.0,
              (MediaQuery.sizeOf(context).width - left - edge - bar.width!) / 2,
            ),
      _ => edge,
    };
    if (bar.stackChip(context)) {
      return right + (bar.action ? _actionSize + _actionGap : 0);
    }
    return right + bar.width! + _actionGap;
  }

  /// Bottom inset for a page-level control of [height] so it is vertically
  /// centered on the floating bar.
  static double floatingBarBottom(BuildContext context, double height) {
    final padding = MediaQuery.paddingOf(context).bottom;
    final bar = _geometry(context);
    if (bar?.width == null) return _barMargin + padding;
    return _barMargin +
        bar!.safeBottom +
        (bar.stackChip(context)
            ? _barHeight + _actionGap
            : (_barHeight - height) / 2);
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
    if (widget.navigatorKey.currentState?.canPop() == true) {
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
    final index = widget.paneItems.indexWhere(
      (element) => element.label == label,
    );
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
    widget.observer.addListener(_routesChanged);
    _currentPage = widget.initialPage;
    controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 250),
    );
    super.initState();
  }

  bool _routeRebuildPending=false;
  void _routesChanged(){
    if(_routeRebuildPending) return;
    _routeRebuildPending=true;
    WidgetsBinding.instance.addPostFrameCallback((_){
      _routeRebuildPending=false;
      if(mounted) setState((){});
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void didUpdateWidget(NaviPane oldWidget){
    super.didUpdateWidget(oldWidget);
    if(oldWidget.observer!=widget.observer){
      oldWidget.observer.removeListener(_routesChanged);
      widget.observer.addListener(_routesChanged);
    }
  }

  @override
  void dispose() {
    widget.observer.removeListener(_routesChanged);
    controller.dispose();
    super.dispose();
  }

  void handleMainViewUpdate() {
    updateWidget();
  }

  late double sideInsets = 0;

  bool get canPop =>
      _navigatorStackLength > 1 || (!App.isDesktop && _currentPage != 0);

  int get _navigatorStackLength => widget.observer.routes.length;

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
  double? get floatingBarWidth => _shouldShowFloatingBar
      ? widget.paneItems.length * _barWidthPerItem + 4
      : null;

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
            widget.navigatorKey.currentState?.maybePop();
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
        width: _barWidthPerItem,
        height: _kFloatingBarHeight,
        onTap: onTap,
        builder: (context, pressed) {
          final highlighted = active || pressed;
          return AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            width: _barWidthPerItem - 4,
            height: 47,
            decoration: BoxDecoration(
              color: active
                  ? colorScheme.primary.withValues(alpha: .16)
                  : pressed
                  ? colorScheme.secondaryContainer.toOpacity(0.45)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(24),
            ),
            child: Icon(
              icon,
              size: _kFloatingBarIconSize,
              color: highlighted ? colorScheme.primary : colorScheme.onSurface,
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
    return GlassSurface(
      radius: BorderRadius.circular(_barHeight / 2),
      elevated: true,
      floating: true,
      child: Padding(
        padding: const EdgeInsets.all(2),
        child: Row(mainAxisSize: MainAxisSize.min, children: items),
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
      crossAxisAlignment: appdata.settings['floatingBarPosition'] == 'left'
          ? CrossAxisAlignment.start
          : CrossAxisAlignment.end,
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
    final position =
        appdata.settings['floatingBarPosition'] as String? ?? 'right';
    final alignment = switch (position) {
      'left' => Alignment.bottomLeft,
      'center' => Alignment.bottomCenter,
      _ => Alignment.bottomRight,
    };
    Widget content = Stack(
      children: [
        Positioned.fill(
          child: _BarGeometry(
            position: position,
            width: floatingBarWidth,
            action: floatingTrailing != null,
            chip:
                _topRouteKeepsShellBar ||
                widget.paneItems.elementAtOrNull(_currentPage)?.hasPageChip ==
                    true,
            safeBottom: context.padding.bottom,
            child: buildMainView(),
          ),
        ),
        // The bar belongs to the main view and hides while a route is stacked
        // above (reader, comic page, ...). Search and settings are pane pages,
        // so the bar never needs to survive over a pushed route.
        // Structure: refresh/secondary action buttons on top, nav bar below.
        Positioned(
          left: math.max(_barMargin, context.padding.left),
          right: math.max(_barMargin, context.padding.right),
          bottom: _barMargin + context.padding.bottom,
          child: Align(
            alignment: alignment,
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
    content = GlassMotion(child: content);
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
          child: Center(child: widget.builder(context, _pressed)),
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
    routes.remove(route);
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
    final ordered = routes.toList();
    final index = ordered.indexWhere((entry) => identical(entry, oldRoute));
    if (index >= 0) ordered.removeAt(index);
    if (newRoute != null) {
      ordered.insert(index < 0 ? ordered.length : index, newRoute);
    }
    routes = Queue.of(ordered);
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
    final avoidGestures =
        App.isIOS ||
        (App.isAndroid && media.orientation == Orientation.landscape);
    final padding = media.padding;
    return SizedBox.expand(
      child: MediaQuery(
        data: avoidGestures
            ? media.copyWith(
                padding: padding.copyWith(
                  left: math.max(padding.left, media.systemGestureInsets.left),
                  right: math.max(
                    padding.right,
                    media.systemGestureInsets.right,
                  ),
                ),
              )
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
