import 'package:flutter/material.dart';
import 'package:venera/utils/translations.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/components/window_frame.dart';
import 'package:venera/components/glass.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(AppTranslation.init);
  testWidgets(
    'Windows title bar, maximize, fullscreen and restore keep the entire page reachable',
    (tester) async {
      const channel = MethodChannel('window_manager');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async => false);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      const page = Key('page');
      final taps = <Offset>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(extensions: const [GlassTheme(GlassStyle.clear)]),
          builder: (_, child) => WindowFrame(child!),
          home: WindowReaderViewport(
            child: GestureDetector(
              key: page,
              behavior: HitTestBehavior.opaque,
              onTapUp: (e) => taps.add(e.localPosition),
              child: const SizedBox.expand(),
            ),
          ),
        ),
      );
      final finder = find.byKey(page);
      for (final (size, visible) in [
        (const Size(900, 640), true),
        (const Size(1440, 900), true),
        (const Size(1440, 900), false),
        (const Size(900, 640), true),
      ]) {
        tester.view.physicalSize = size;
        WindowFrame.of(tester.element(finder)).setWindowFrame(visible);
        await tester.pumpAndSettle();
        final top = visible ? 46.0 : 0.0;
        final rect = tester.getRect(finder);
        expect(rect, Rect.fromLTRB(0, top, size.width, size.height));
        final media = MediaQuery.of(tester.element(finder));
        expect(media.size, rect.size);
        expect(media.padding.top, 0);
        await tester.tapAt(Offset(20, top + 1));
        await tester.pump();
        expect(taps.last, const Offset(20, 1));
      }
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );
}
