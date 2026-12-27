import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/image_translation/translation_config.dart';
import 'package:venera/foundation/image_translation/translation_engine.dart';
import 'package:venera/foundation/image_translation/translation_types.dart';
import 'package:venera/foundation/image_translation/translation_service.dart';
import 'package:venera/foundation/image_translation/translation_worker.dart';
import 'package:venera/foundation/image_translation/translation_pipeline.dart';

// Optional Windows integration test with genuine OCR and GGUF weights.
// VENERA_TEST_DATA points to a data directory containing translation_models/.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final data = Platform.environment['VENERA_TEST_DATA'];
  test(
    'offline OCR, translation, lettering',
    () async {
      App.dataPath = Directory(data!).absolute.path;
      appdata.settings['imageTranslationEngine'] = 'hy';
      appdata.settings['imageTranslationOcr'] = 'balanced';
      appdata.settings['imageTranslationTarget'] = 'zh';
      appdata.settings['imageTranslationProviders'] = [];
      await (FontLoader('comic')..addFont(
            File(
              'C:/Windows/Fonts/YuGothB.ttc',
            ).readAsBytes().then((v) => ByteData.view(v.buffer)),
          ))
          .load();
      final p = PageTranslationPipeline();
      try {
        for (final source in ['ja', 'en']) {
          appdata.settings['imageTranslationSource'] = 'auto';
          final config = TranslationConfig.global;
          expect(config.offline, true);
          expect(ImageTranslationService.ready(config), true);
          final text = source == 'ja' ? '明日も学校に行くの？' : 'Where are you going?';
          final r = ui.PictureRecorder();
          final c = ui.Canvas(r);
          c.drawColor(const ui.Color(0xffffffff), ui.BlendMode.src);
          final builder =
              ui.ParagraphBuilder(
                  ui.ParagraphStyle(fontFamily: 'comic', fontSize: 42),
                )
                ..pushStyle(ui.TextStyle(color: const ui.Color(0xff101010)))
                ..addText(text);
          final line = builder.build()
            ..layout(const ui.ParagraphConstraints(width: 750));
          c.drawParagraph(line, const ui.Offset(55, 200));
          final img = await r.endRecording().toImage(800, 520);
          final b = (await img.toByteData(
            format: ui.ImageByteFormat.png,
          ))!.buffer.asUint8List();
          final sw = Stopwatch()..start();
          final result = await p.analyzePage(
            b,
            sourceLang: config.sourceLang,
            config: config,
          );
          debugPrint(
            'RESULT $source ${sw.elapsedMilliseconds}ms ${result.regions.map((s) => s.text)}',
          );
          expect(result.regions.first.text, matches(RegExp('[一-龥]')));
          final out = await p.renderPage(b, result.regions, mode: config.mode);
          expect(out, isNotEmpty);
          img.dispose();
          line.dispose();
        }
        // Cancel the reader during native decoding. The download already
        // waiting behind it must still use the same model successfully.
        var closed = false;
        final reader = TranslationEngine.translate(
          ['こんにちは。', '今日はいい天気です。', '学校に行ってきます。', '帰りましょう。'],
          TranslationConfig.global,
          sourceLang: 'ja',
          shouldCancel: () => closed,
          progress: (done, total) {
            if (done > 0 && !closed) {
              closed = true;
              TranslationEngine.cancelStoppedGeneration();
            }
          },
        );
        final canceled = expectLater(reader, throwsA(isA<PipelineCanceled>()));
        final steps = <int>[];
        final batch = await TranslationEngine.translate(
          ['こんにちは。', '明日も学校に行くの？', 'ちょっと待って！'],
          TranslationConfig.global,
          sourceLang: 'ja',
          progress: (done, total) => steps.add(done),
        );
        await canceled;
        expect(closed, isTrue);
        expect(batch.texts, hasLength(3));
        expect(steps.last, 3);
        debugPrint('Translated ${batch.texts} progress $steps');
      } finally {
        await TranslationEngine.release();
        await p.release();
        await Future.delayed(const Duration(milliseconds: 280));
        TranslationWorker.instance.dispose();
      }
    },
    skip: !Platform.isWindows || data == null,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
