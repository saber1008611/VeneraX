import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app_page_route.dart';
import 'package:venera/foundation/appdata.dart';

void main() {
  test('only clear and off remain, retired glass styles use clear', () {
    expect(GlassStyle.values, [GlassStyle.clear, GlassStyle.off]);
    for (final old in ['full', 'mist', 'frost']) {
      expect(GlassStyle.parse(old), GlassStyle.clear);
    }
    expect(GlassStyle.parse('off'), GlassStyle.off);
  });

  for (final position in ['left', 'center', 'right']) {
    for (final width in [320.0, 800.0]) {
      testWidgets(
        'last item clears $position bar, pagination and filter at $width',
        (tester) async {
          final original = appdata.settings['floatingBarPosition'];
          appdata.settings['floatingBarPosition'] = position;
          addTearDown(() => appdata.settings['floatingBarPosition'] = original);
          tester.view.physicalSize = Size(width, 760);
          tester.view.devicePixelRatio = 1;
          tester.view.padding = const FakeViewPadding(bottom: 24);
          addTearDown(tester.view.reset);
          final navigator = GlobalKey<NavigatorState>();
          const last = ValueKey('last');
          const filter = ValueKey('filter');
          const chip = ValueKey('page-chip');
          const bar = ValueKey('floating-bar');
          const owner = Object();
          Widget list(BuildContext context) => Stack(
            children: [
              const Positioned.fill(
                child: SmoothCustomScrollView(
                  slivers: [
                    SliverToBoxAdapter(child: SizedBox(height: 1200)),
                    SliverToBoxAdapter(child: SizedBox(key: last, height: 64)),
                  ],
                ),
              ),
              NaviPane.pageChip(
                context,
                const SizedBox(key: chip, width: 96, height: 40),
              ),
            ],
          );
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(
                extensions: const [GlassTheme(GlassStyle.clear)],
              ),
              home: NaviPane(
                paneItems: List.generate(
                  5,
                  (i) => PaneItemEntry(
                    label: 'item $i',
                    icon: Icons.home,
                    activeIcon: Icons.home,
                    hasPageChip: true,
                  ),
                ),
                initialPage: 0,
                onPageChanged: (_) {},
                observer: NaviObserver(),
                navigatorKey: navigator,
                pageBuilder: (_) => Builder(builder: list),
              ),
            ),
          );
          await tester.pumpAndSettle();
          Future<void> check() async {
            await tester.drag(
              find.byType(CustomScrollView),
              const Offset(0, -1350),
            );
            await tester.pumpAndSettle();
            final lastRect = tester.getRect(find.byKey(last));
            final chipRect = tester.getRect(find.byKey(chip));
            final stackRect = tester.getRect(find.byKey(bar));
            expect(lastRect.bottom, lessThanOrEqualTo(stackRect.top - 11));
            expect(lastRect.bottom, lessThanOrEqualTo(chipRect.top - 11));
            expect(stackRect.bottom, closeTo(760 - 24 - 16, .1));
            expect(chipRect.left, greaterThanOrEqualTo(0));
            expect(chipRect.right, lessThanOrEqualTo(width));
            if (position == 'left') expect(stackRect.left, closeTo(16, .1));
            if (position == 'center') {
              expect(stackRect.center.dx, closeTo(width / 2, .1));
            }
            if (position == 'right') {
              expect(stackRect.right, closeTo(width - 16, .1));
            }
            if (find.byKey(filter).evaluate().isNotEmpty) {
              expect(
                chipRect.overlaps(tester.getRect(find.byKey(filter))),
                isFalse,
              );
            }
            expect(
              chipRect.overlaps(
                tester.getRect(find.byType(GlassSurface).first),
              ),
              isFalse,
            );
          }

          await check();
          final shell = tester.state<NaviPaneState>(find.byType(NaviPane));
          shell.takeFloatingContent(
            owner: owner,
            trailing: const SizedBox.square(dimension: 55, key: filter),
          );
          await tester.pump();
          await tester.pumpAndSettle();
          await check();
          shell.clearFloatingContent(owner);
          navigator.currentState!.push(
            AppPageRoute<void>(
              builder: (_) => Builder(builder: list),
              keepsShellBar: true,
            ),
          );
          await tester.pumpAndSettle();
          await check();
          navigator.currentState!.push(
            AppPageRoute<void>(
              builder: (context) => Builder(
                builder: (context) =>
                    Text('inset ${NaviPane.scrollBottom(context)}'),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.byKey(bar), findsNothing);
          expect(find.text('inset 24.0'), findsOneWidget);
        },
      );
    }
  }

  testWidgets(
    'legacy full setting uses clear glass and pauses blur during a fling',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(extensions: [GlassTheme(GlassStyle.parse('full'))]),
          home: GlassMotion(
            child: Stack(
              children: [
                ListView(children: const [SizedBox(height: 4000)]),
                const GlassSurface(
                  floating: true,
                  child: SizedBox.square(dimension: 50),
                ),
                const GlassSurface(
                  suspendBlur: true,
                  child: SizedBox.square(dimension: 40),
                ),
                const GlassSurface(
                  blur: false,
                  child: SizedBox.square(dimension: 30),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.fling(find.byType(ListView), const Offset(0, -380), 1700);
      await tester.pump(const Duration(milliseconds: 40));
      final filters = tester.widgetList<BackdropFilter>(
        find.byType(BackdropFilter),
      );
      expect(GlassStyle.parse('full'), GlassStyle.clear);
      expect(filters, hasLength(2));
      expect(filters.every((filter) => !filter.enabled), isTrue);
      await tester.pumpAndSettle();
    },
  );

  testWidgets('the floating bar releases its blur while scrolling', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(extensions: const [GlassTheme(GlassStyle.clear)]),
        home: NaviPane(
          initialPage: 0,
          onPageChanged: (_) {},
          observer: NaviObserver(),
          navigatorKey: GlobalKey<NavigatorState>(),
          paneItems: const [
            PaneItemEntry(
              label: 'Home',
              icon: Icons.home,
              activeIcon: Icons.home,
            ),
          ],
          pageBuilder: (_) =>
              ListView(children: const [SizedBox(height: 4000)]),
        ),
      ),
    );
    await tester.pumpAndSettle();
    bool live() =>
        tester.widget<BackdropFilter>(find.byType(BackdropFilter)).enabled;
    expect(live(), isTrue);
    final drag = await tester.startGesture(const Offset(200, 450));
    await drag.moveBy(const Offset(0, -120));
    await tester.pump();
    await drag.moveBy(const Offset(0, -80));
    await tester.pump();
    expect(live(), isFalse);
    await drag.up();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 250));
    expect(live(), isTrue);
  });

  testWidgets('sidebar suppresses backdrop during drag and ballistic motion', (
    tester,
  ) async {
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        theme: ThemeData(extensions: const [GlassTheme(GlassStyle.clear)]),
        home: const Scaffold(),
      ),
    );
    navigator.currentState!.push(
      SideBarRoute<void>(
        const SmoothCustomScrollView(
          preciseDrag: true,
          slivers: [SliverToBoxAdapter(child: SizedBox(height: 6000))],
        ),
        width: 400,
      ),
    );
    await tester.pumpAndSettle();
    bool live() =>
        tester.widget<BackdropFilter>(find.byType(BackdropFilter)).enabled;
    expect(live(), isTrue);
    final scroll = tester.state<ScrollableState>(find.byType(Scrollable));
    await tester.fling(find.byType(Scrollable), const Offset(0, -230), 1800);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(scroll.position.pixels, greaterThan(200));
    expect(scroll.position.isScrollingNotifier.value, isTrue);
    expect(live(), isFalse);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 260));
    expect(live(), isTrue);
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('cards share one backdrop and high contrast disables blur', (
    tester,
  ) async {
    for (final highContrast in [false, true]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(extensions: const [GlassTheme(GlassStyle.clear)]),
          home: MediaQuery(
            data: MediaQueryData(highContrast: highContrast),
            child: GlassPanel(
              radius: BorderRadius.zero,
              child: ListView(
                children: List.generate(
                  8,
                  (_) => const GlassSurface(
                    blur: false,
                    child: SizedBox(height: 45),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      expect(
        tester.widget<BackdropFilter>(find.byType(BackdropFilter)).enabled,
        !highContrast,
      );
    }
  });
}
