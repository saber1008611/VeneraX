import 'dart:io';
import 'package:flutter/foundation.dart';
import 'dart:ui' as ui;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/image_translation/translation_config.dart';
import 'package:venera/foundation/image_translation/translation_engine.dart';
import 'package:venera/foundation/image_translation/translation_models.dart';
import 'package:venera/foundation/image_translation/translation_types.dart';
import 'package:venera/foundation/image_translation/translation_worker.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final data = Platform.environment['VENERA_COMPARE_OCR'];
  test(
    'compare recognition with known text, then translate the originals',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      App.dataPath = data!;
      appdata.settings['imageTranslationEngine'] = 'hy';
      appdata.settings['imageTranslationTarget'] = 'zh';
      appdata.settings['imageTranslationOcrWorkers'] = 1;
      await (FontLoader('sample')..addFont(
            File(
              'C:/Windows/Fonts/YuGothB.ttc',
            ).readAsBytes().then((v) => ByteData.view(v.buffer)),
          ))
          .load();
      const samples = [
        '先輩、ちょっと待って！',
        '昨日のことは秘密だよ',
        '別に怒ってないから',
        '異世界に転生したんだ',
        'DON’T GET ME WRONG!',
        'Leave it to me, boss!',
      ];
      try {
        for (final (i, text) in samples.indexed) {
          final vertical = i == 1 || i == 2;
          final r = ui.PictureRecorder();
          final c = ui.Canvas(r)
            ..drawColor(const ui.Color(0xffffffff), ui.BlendMode.src);
          final b =
              ui.ParagraphBuilder(
                  ui.ParagraphStyle(
                    fontFamily: 'sample',
                    fontSize: 36,
                    height: 1.12,
                  ),
                )
                ..pushStyle(ui.TextStyle(color: const ui.Color(0xff101010)))
                ..addText(vertical ? text.split('').join('\n') : text);
          final p = b.build()
            ..layout(const ui.ParagraphConstraints(width: 680));
          c.drawParagraph(
            p,
            ui.Offset(vertical ? 340 : 44, vertical ? 36 : 210),
          );
          final pic = r.endRecording();
          final img = await pic.toImage(740, 520);
          final pixels = (await img.toByteData())!.buffer.asUint8List();
          img.dispose();
          pic.dispose();
          p.dispose();
          for (final mode in [
            'fast',
            'balanced',
            i < 4 ? 'manga' : 'english',
          ]) {
            appdata.settings['imageTranslationOcr'] = mode;
            final sw = Stopwatch()..start();
            final lang = i < 4 ? 'ja' : 'en';
            final blocks = await TranslationWorker.instance.ocrPage(
              RgbaImage(740, 520, Uint8List.fromList(pixels)),
              sourceLang: lang,
              paths: TranslationModels.workerPaths(lang),
            );
            print(
              'OCR $mode $text => ${blocks.map((e) => e.text).join("|")} ${sw.elapsedMilliseconds}ms',
            );
            expect(blocks, isNotEmpty);
          }
        }
        for (final lang in ['ja', 'en']) {
          final lines = lang == 'ja'
              ? samples.take(4).toList()
              : samples.skip(4).toList();
          final result = await TranslationEngine.translate(
            lines,
            TranslationConfig.global,
            sourceLang: lang,
          );
          print('MT $lang ${result.texts}');
          expect(result.texts.length, lines.length);
        }
      } finally {
        debugDefaultTargetPlatformOverride = null;
        TranslationWorker.instance.dispose();
        await TranslationEngine.release();
      }
    },
    skip: !Platform.isWindows || data == null,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
