import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Verifies the layout used for a merged double-page spread: the spread is
/// allowed to grow past the column width (up to 300%) without overflowing the
/// scroll view, and shrinks below it (down to 20%) instead of staying full
/// width.
Widget _spread({required double factor, required Axis axis}) {
  return MaterialApp(
    home: Scaffold(
      body: ListView(
        scrollDirection: axis == Axis.vertical ? Axis.vertical : Axis.horizontal,
        children: [
          Container(
            key: const Key("entry"),
            color: Colors.white,
            child: LayoutBuilder(
              builder: (context, constraints) {
                const page = SizedBox(key: Key("page"), width: 100, height: 100);
                if (axis == Axis.vertical) {
                  return UnconstrainedBox(
                    constrainedAxis: Axis.vertical,
                    alignment: Alignment.center,
                    clipBehavior: Clip.hardEdge,
                    child: SizedBox(
                      width: constraints.maxWidth * factor,
                      child: const Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(child: page),
                          Expanded(child: page),
                        ],
                      ),
                    ),
                  );
                }
                final height = constraints.maxHeight;
                return UnconstrainedBox(
                  constrainedAxis: Axis.horizontal,
                  alignment: Alignment.center,
                  clipBehavior: Clip.hardEdge,
                  child: SizedBox(
                    height: height.isFinite ? height * factor : null,
                    child: const Column(
                      children: [
                        Expanded(child: page),
                        Expanded(child: page),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    ),
  );
}

Future<Size> _entrySize(WidgetTester tester) async {
  final box = tester.renderObject<RenderBox>(find.byKey(const Key("entry")));
  return Size(box.size.width, box.size.height);
}

void main() {
  testWidgets('vertical spread fills the column at 100%', (tester) async {
    await tester.pumpWidget(_spread(factor: 1.0, axis: Axis.vertical));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final size = await _entrySize(tester);
    expect(size.width, 800);
  });

  testWidgets('vertical spread shrinks to 20%', (tester) async {
    await tester.pumpWidget(_spread(factor: 0.2, axis: Axis.vertical));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final size = await _entrySize(tester);
    // The entry keeps the column width; the spread itself is narrower.
    expect(size.width, 800);
    final page = tester.getSize(find.byKey(const Key("page")).first);
    expect(page.width, closeTo(800 * 0.2 / 2, 0.5));
  });

  testWidgets('vertical spread zooms to 300% without overflow', (tester) async {
    await tester.pumpWidget(_spread(factor: 3.0, axis: Axis.vertical));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final page = tester.getSize(find.byKey(const Key("page")).first);
    expect(page.width, closeTo(800 * 3.0 / 2, 0.5));
    // Taller than the 100px placeholder because it scales with the width.
    final size = await _entrySize(tester);
    expect(size.width, 800);
  });

  testWidgets('horizontal spread scales with height', (tester) async {
    await tester.pumpWidget(_spread(factor: 2.0, axis: Axis.horizontal));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final page = tester.getSize(find.byKey(const Key("page")).first);
    expect(page.height, closeTo(600 * 2.0 / 2, 0.5));
  });
}
