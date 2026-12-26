import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/image_translation/translation_config.dart';
import 'package:venera/foundation/image_translation/translation_engine.dart';
import 'package:venera/foundation/image_translation/translation_models.dart';
import 'package:venera/foundation/image_translation/translation_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  setUp(() {
    temp = Directory.systemTemp.createTempSync('venera-translation-');
    App.dataPath = temp.path;
    appdata.settings['imageTranslationSource'] = 'ja';
    appdata.settings['imageTranslationTarget'] = 'zh';
    appdata.settings['imageTranslationProviders'] = [];
    appdata.settings['imageTranslationOcr'] = 'balanced';
    appdata.settings[TranslationConfig.engineKey] = 'hy';
    TranslationModels.invalidateReadyCache();
  });
  tearDown(() {
    temp.deleteSync(recursive: true);
  });

  void install(ModelComponent model) {
    Directory(model.directory).createSync(recursive: true);
    for (final file in model.files) {
      File(model.filePath(file.name)).writeAsBytesSync([1]);
    }
    if (model.marker)
      File(model.filePath(ModelComponent.markerName)).createSync();
    TranslationModels.invalidateReadyCache();
  }

  test(
    'OCR alone cannot translate, offline needs no provider and reuses installed manga OCR',
    () {
      install(TranslationModels.detector);
      install(TranslationModels.ocrJa);
      final local = TranslationConfig.global;
      expect(ImageTranslationService.ready(local), false);
      install(TranslationModels.hy);
      expect(ImageTranslationService.ready(local), true);
      appdata.settings[TranslationConfig.engineKey] = 'api';
      expect(ImageTranslationService.ready(TranslationConfig.global), false);
      expect(local.cachePrefix, isNot(TranslationConfig.global.cachePrefix));
      expect(
        TranslationEngine.translate(['hello'], local, sourceLang: 'en'),
        throwsStateError,
      );
    },
  );
  test('fast recognizer supports both languages and respects manga mode', () {
    install(TranslationModels.hy);
    install(TranslationModels.fastOcr);
    expect(ImageTranslationService.ready(TranslationConfig.global), true);
    expect(TranslationModels.workerPaths('en').engines.first, 'v6');
    expect(TranslationModels.workerPaths('ja').engines.first, 'v6');
    install(TranslationModels.ocrJa);
    expect(TranslationModels.workerPaths('ja').engines.first, 'ja');
    appdata.settings['imageTranslationOcr'] = 'fast';
    expect(TranslationModels.workerPaths('ja').engines.first, 'v6');
    expect(TranslationModels.workerPaths('auto').preferFast, true);
    expect(TranslationModels.isReadyFor('ko'), false);
  });
  test('dialogue stays aligned and batches are bounded', () {
    final lines = List.generate(17, (i) => 'line $i');
    final groups = HyTranslator.groups(lines).toList();
    expect(groups.map((e) => e.length), [8, 8, 1]);
    expect(groups.expand((e) => e), lines);
    expect(HyTranslator.aligned('hello\nworld', 2), ['hello', 'world']);
    expect(HyTranslator.aligned('merged', 2), isNull);
    expect(HyTranslator.aligned(' ', 1), isNull);
  });
}
