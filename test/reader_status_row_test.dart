import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/image_enhance/acnet_upscaler.dart';
import 'package:venera/pages/reader/reader.dart';
import 'package:venera/utils/translations.dart';

class _Worker extends Fake implements AcnetUpscaler {
  @override
  final revision = ValueNotifier<int>(0);
  @override
  bool isEnabled = true;
  @override
  int activePage = 27;
  @override
  double activeProgress = .36;
  @override
  int queuedCount = 12;
  @override
  int sessionProcessed = 3;
  @override
  int sessionBatch = 16;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(AppTranslation.init);
  for (final width in [320.0, 800.0]) {
    testWidgets('reader status shares one line at $width', (tester) async {
      final language = appdata.settings['language'];
      appdata.settings['language'] = 'zh-CN';
      addTearDown(() => appdata.settings['language'] = language);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 750);
      addTearDown(tester.view.reset);
      const channel = MethodChannel('dev.fluttercommunity.plus/battery');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'getBatteryLevel') return 89;
        return 'discharging';
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final worker = _Worker();
      addTearDown(worker.revision.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Stack(
            children: [
              ReaderStatusRow(
                page: const Text('Chapter 3 : 27/99'),
                clock: true,
                translation: const ReaderTranslationPill(label: '翻译完成'),
                upscaler: worker,
              ),
            ],
          ),
        ),
      );
      await tester.pump();
      final label = find.textContaining('增强中');
      final clock = find.textContaining(RegExp(r'^\d\d:\d\d$'));
      final battery = find.text('89%');
      final page = find.text('Chapter 3 : 27/99');
      expect(find.text('增强中 36%'), findsOneWidget);
      final translation = find.text('翻译完成');
      expect(translation, findsOneWidget);
      expect(
        tester.getTopRight(translation).dx,
        lessThanOrEqualTo(tester.getTopLeft(label).dx),
      );
      for (final item in [page, translation, label, battery]) {
        expect(
          tester.getCenter(item).dy,
          closeTo(tester.getCenter(clock).dy, 1),
        );
      }
      expect(
        tester.getTopRight(page).dx,
        lessThan(tester.getTopLeft(label).dx),
      );
      expect(
        tester.getTopRight(label).dx,
        lessThan(tester.getTopLeft(clock).dx),
      );
      expect(tester.getTopRight(battery).dx, lessThan(width));
      expect(find.byType(BackdropFilter), findsNothing);
      final before = tester.getCenter(clock);
      final pill = find.byKey(const ValueKey('reader-enhancement-label'));
      final bounds = tester.getRect(pill);
      worker.activeProgress = 1;
      worker.revision.value++;
      await tester.pump();
      expect(find.textContaining('100%'), findsOneWidget);
      expect(tester.getRect(pill), bounds);
      worker.activePage = -1;
      worker.revision.value++;
      await tester.pump();
      expect(find.text('待处理 12'), findsOneWidget);
      expect(tester.getRect(pill), bounds);
      worker.queuedCount = 0;
      worker.revision.value++;
      await tester.pump();
      expect(find.byIcon(Icons.auto_awesome_rounded), findsNothing);
      expect(tester.getCenter(clock), before);
      expect(tester.takeException(), isNull);
    });
  }
}
