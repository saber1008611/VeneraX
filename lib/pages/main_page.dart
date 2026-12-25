import 'package:flutter/material.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/pages/search_page.dart';
import 'package:venera/pages/settings/settings_page.dart';
import 'package:venera/utils/translations.dart';

import '../components/components.dart';
import '../foundation/app.dart';
import 'explore_page.dart';
import 'favorites/favorites_page.dart';
import 'home_page.dart';

class MainPage extends StatefulWidget {
  const MainPage({super.key});

  @override
  State<MainPage> createState() => _MainPageState();
}

class _MainPageState extends State<MainPage> {
  late final NaviObserver _observer;

  GlobalKey<NavigatorState>? _navigatorKey;

  void to(Widget Function() widget, {bool preventDuplicate = false}) async {
    if (preventDuplicate) {
      var page = widget();
      if ("/${page.runtimeType}" == _observer.routes.last.toString()) return;
    }
    _navigatorKey!.currentContext!.to(widget);
  }

  void back() {
    _navigatorKey!.currentContext!.pop();
  }

  @override
  void initState() {
    _observer = NaviObserver();
    _navigatorKey = GlobalKey();
    App.mainNavigatorKey = _navigatorKey;
    index = int.tryParse(appdata.settings['initialPage'].toString()) ?? 0;
    if (index < 0 || index >= _pages.length) index = 0;
    super.initState();
  }

  /// Search and settings are pane pages (MHW-shell style): switching panes
  /// never pushes a route, so the quick nav bar always stays consistent and
  /// there is no "page hidden under a pushed route" problem to work around.
  final _pages = [
    const HomePage(),
    const FavoritesPage(key: PageStorageKey('favorites')),
    const ExplorePage(key: PageStorageKey('explore')),
    const SearchPage(key: PageStorageKey('search')),
    const SettingsPage(key: PageStorageKey('settings')),
  ];

  var index = 0;

  @override
  Widget build(BuildContext context) {
    return WorkspaceFrame(
      enabled:
          App.isMobile &&
          !App.isAndroid &&
          MediaQuery.sizeOf(context).shortestSide >= 600,
      child: NaviPane(
        initialPage: index,
        observer: _observer,
        navigatorKey: _navigatorKey!,
        paneItems: [
          PaneItemEntry(
            label: 'Home'.tl,
            icon: Icons.home_outlined,
            activeIcon: Icons.home,
          ),
          PaneItemEntry(
            label: 'Favorites'.tl,
            icon: Icons.local_activity_outlined,
            activeIcon: Icons.local_activity,
          ),
          PaneItemEntry(
            label: 'Explore'.tl,
            hasPageChip: true,
            icon: Icons.explore_outlined,
            activeIcon: Icons.explore,
          ),
          PaneItemEntry(
            label: 'Search'.tl,
            // search_outlined is too thin to read at 35px; use the filled glyph
            // for both states so the icon is always clearly visible.
            icon: Icons.search,
            activeIcon: Icons.search,
          ),
          PaneItemEntry(
            label: 'Settings'.tl,
            icon: Icons.settings_outlined,
            activeIcon: Icons.settings,
          ),
        ],
        onPageChanged: (i) {
          setState(() {
            index = i;
          });
        },
        pageBuilder: (index) {
          return _pages[index];
        },
      ),
    );
  }
}
