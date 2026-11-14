part of 'components.dart';

/// A floating pill on the bottom right with quick access to the panes and a
/// few actions. Replaces the previous side pane / bottom bar layout.
const _kFloatingBarHeight = 48.0;
const _kFloatingBarIconSize = 24.0;
const _kFloatingBarPadding = 8.0;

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

class PaneActionEntry {
  const PaneActionEntry({
    required this.label,
    required this.icon,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final void Function() onTap;
}

class NaviPane extends StatefulWidget {
  const NaviPane({
    required this.paneItems,
    required this.paneActions,
    required this.pageBuilder,
    required this.initialPage,
    required this.onPageChanged,
    required this.observer,
    required this.navigatorKey,
    super.key,
  });

  final List<PaneItemEntry> paneItems;
  final List<PaneActionEntry> paneActions;
  final PageBuilder pageBuilder;
  final int initialPage;
  final void Function(int index) onPageChanged;
  final NaviObserver observer;
  final GlobalKey<NavigatorState> navigatorKey;

  static NaviPaneState of(BuildContext context) {
    return context.findAncestorStateOfType<NaviPaneState>()!;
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

  set currentPage(int value) {
    _currentPage = value;
    updateWidget();
  }

  /// Jump to a pane with the given [index] if it differs from the current one,
  /// otherwise scroll the page to the top.
  void updatePage(int index) {
    if (index == _currentPage) {
      _notifyNaviItemTapListeners(index);
      return;
    }
    setState(() {
      _currentPage = index;
      widget.onPageChanged(index);
    });
    updateWidget();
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

  Widget buildMainView() {
    return HeroControllerScope(
      controller: MaterialApp.createMaterialHeroController(),
      child: PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, result) {
          if (didPop) return;
          if (_navigatorStackLength > 1) {
            widget.navigatorKey.currentState?.pop();
          } else if (!App.isDesktop && _currentPage != 0) {
            setState(() {
              _currentPage = 0;
            });
            widget.onPageChanged(0);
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

  Widget _buildFloatingItem({
    required IconData icon,
    required String tooltip,
    required bool active,
    required void Function() onTap,
  }) {
    var colorScheme = context.colorScheme;
    return Tooltip(
      message: tooltip,
      child: SizedBox(
        width: _kFloatingBarIconSize + 16,
        height: _kFloatingBarHeight - _kFloatingBarPadding,
        child: Material(
          color: active
              ? colorScheme.primaryContainer
              : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: onTap,
            child: Icon(
              active ? icon : icon,
              size: _kFloatingBarIconSize,
              color: active
                  ? colorScheme.onPrimaryContainer
                  : colorScheme.secondary,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFloatingAction(IconData icon, String label,
      VoidCallback onTap) {
    var colorScheme = context.colorScheme;
    return Tooltip(
      message: label,
      child: SizedBox(
        width: _kFloatingBarIconSize + 16,
        height: _kFloatingBarHeight - _kFloatingBarPadding,
        child: Material(
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(12),
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: onTap,
            child: Icon(
              icon,
              size: _kFloatingBarIconSize,
              color: colorScheme.secondary,
            ),
          ),
        ),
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
    for (var action in widget.paneActions) {
      items.add(
        _buildFloatingAction(
          action.icon,
          action.label,
          action.onTap,
        ),
      );
    }
    return Material(
      elevation: 8,
      borderRadius: BorderRadius.circular(
        _kFloatingBarHeight / 2,
      ),
      color: context.colorScheme.surface,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: items,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    Widget content = Stack(
      children: [
        Positioned.fill(
          child: buildMainView(),
        ),
        Positioned(
          right: 16,
          bottom: math.max(context.padding.bottom, 16),
          child: buildFloatingBar(),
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

  final NaviPaneState state;  @override
  State<_NaviMainView> createState() => _NaviMainViewState();
}

class _NaviMainViewState extends State<_NaviMainView> {
  @override
  void initState() {
    widget.state.widget.observer.addListener(onRebuild);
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
    return SizedBox.expand(
      child: MediaQuery.removePadding(
        context: context,
        removeTop: false,
        removeBottom: false,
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
