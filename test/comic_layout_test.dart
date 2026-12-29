import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/appdata.dart';

void main() {
  testWidgets(
    'grid, horizontal strip and inline covers resize together on live changes',
    (tester) async {
      const grid = Key('grid');
      const strip = Key('strip');
      const row = Key('row');
      final oldCount = appdata.settings['comicGridColumns'];
      final oldScale = appdata.settings['comicTileScale'];
      addTearDown(() {
        appdata.settings['comicGridColumns'] = oldCount;
        appdata.settings['comicTileScale'] = oldScale;
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ComicLayoutScope(
              child: SizedBox(
                width: 360,
                child: SingleChildScrollView(
                  child: Column(
                    children: [
                      Builder(
                        builder: (context) => GridView.builder(
                          shrinkWrap: true,
                          itemCount: 1,
                          gridDelegate: SliverGridDelegateWithComics.of(
                            context,
                          ),
                          itemBuilder: (_, _) => const ComicCoverFrame(
                            title: 'grid',
                            child: SizedBox(key: grid),
                          ),
                        ),
                      ),
                      ComicCoverStrip(
                        itemCount: 1,
                        itemBuilder: (_, _) => const ComicCoverFrame(
                          title: 'strip',
                          child: SizedBox(key: strip),
                        ),
                      ),
                      const ComicCoverRow(
                        cover: SizedBox(key: row),
                        children: [],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      for (final count in [2, 5, 10]) {
        for (final scale in [0.5, 1.0, 1.5]) {
          appdata.settings['comicGridColumns'] = count;
          appdata.settings['comicTileScale'] = scale;
          await tester.pumpAndSettle();
          final width = 360 / count - 12;
          for (final key in [grid, strip, row]) {
            final size = tester.getSize(find.byKey(key));
            expect(size.width, closeTo(width, 0.01));
            expect(
              size.height,
              closeTo(width * (1.48 + (scale - 1) * 0.6), 0.01),
            );
          }
          expect(tester.takeException(), isNull);
        }
      }
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.windows,
    }),
  );
}
