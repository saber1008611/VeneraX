import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/components/components.dart';

const _items = [
  PaneItemEntry(
    label: 'Home',
    icon: Icons.home_outlined,
    activeIcon: Icons.home,
  ),
  PaneItemEntry(
    label: 'Explore',
    icon: Icons.explore_outlined,
    activeIcon: Icons.explore,
  ),
];

Future<void> _pumpShell(WidgetTester tester) async {
  tester.view.physicalSize = const Size(480, 720);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: NaviPane(
        initialPage: 0,
        onPageChanged: (_) {},
        paneItems: _items,
        pageBuilder: (index) => Center(child: Text('Pane $index')),
        observer: NaviObserver(),
        navigatorKey: GlobalKey<NavigatorState>(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('system back switches from a pane back to the home content', (
    tester,
  ) async {
    await _pumpShell(tester);

    await tester.tap(find.byTooltip('Explore'));
    await tester.pumpAndSettle();
    expect(find.text('Pane 1'), findsOneWidget);
    expect(find.text('Pane 0'), findsNothing);

    final handled = await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(handled, isTrue);
    // The bar and the pane must move together: the old code only changed the
    // highlighted bar item and left the previous pane on screen.
    expect(
      tester.state<NaviPaneState>(find.byType(NaviPane)).currentPage,
      0,
    );
    expect(find.text('Pane 0'), findsOneWidget);
    expect(find.text('Pane 1'), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('system back on the home pane exits the app', (tester) async {
    final calls = <MethodCall>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    await _pumpShell(tester);

    final handled = await tester.binding.handlePopRoute();
    await tester.idle();

    expect(handled, isTrue);
    expect(
      calls.map((call) => call.method),
      contains('SystemNavigator.pop'),
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
