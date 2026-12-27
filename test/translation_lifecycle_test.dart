import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/cache_manager.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/download_uploads.dart';
import 'package:venera/foundation/image_translation/pre_translation_tasks.dart';
import 'package:venera/foundation/image_translation/translation_config.dart';
import 'package:venera/foundation/image_translation/translation_engine.dart';
import 'package:venera/foundation/image_translation/translation_service.dart';
import 'package:venera/foundation/image_translation/translation_store.dart';
import 'package:venera/foundation/image_translation/translation_types.dart';
import 'package:venera/pages/translated_comics_page.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final manager = PreTranslationTaskManager.instance;
  final service = ImageTranslationService.instance;
  final uploads = DownloadUploads.instance;
  late Directory root;
  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('translation-lifecycle-');
    App.dataPath = root.path;
    App.cachePath = '${root.path}/temp';
    await TranslationStore().init();
    await CacheManager().ready;
  });
  tearDownAll(() async {
    await appdata.writeImplicitData();
    await CacheManager().close();
    TranslationStore().close();
    await root.delete(recursive: true);
  });
  setUp(() {
    manager.currentTasks.clear();
    manager.historyTasks.clear();
    uploads.jobs.clear();
    appdata.settings[TranslationConfig.engineKey] = 'hy';
    appdata.settings[TranslationConfig.localComicsKey] = {'id@src': true};
    appdata.implicitData['imageTranslationEnabledComics'] = {
      'id@src': true,
      'id@other': true,
    };
  });

  PreTranslationTask job(String name, {bool paused = false}) =>
      PreTranslationTask(
        cid: 'id',
        sourceKey: 'src',
        comicType: ComicType.fromKey('src'),
        title: 'Book',
        localOnly: true,
        id: name,
        createdAt: DateTime.now(),
        chapters: [
          PreTranslationChapter(eid: 'c', title: 'One', total: 12, done: 4),
        ],
        status: paused
            ? PreTranslationTaskStatus.paused
            : PreTranslationTaskStatus.running,
      );

  test(
    'pop cancels active and queued pages, rejects late images and keeps downloads',
    () async {
      final session = ReaderTranslationSession();
      final bg = job('download');
      manager.currentTasks.add(bg);
      final config = TranslationConfig.of('id', 'src');
      final chapter = ImageTranslationService.chapterIdentity(
        cid: 'id',
        sourceKey: 'src',
        eid: 'c',
        config: config,
      );
      void enqueue(int i) => service.schedule(
        '${chapter.scopePrefix}p$i@',
        'id',
        'src',
        Uint8List(0),
        config,
        () => fail('canceled task notified its image provider'),
        session: session,
        chapter: chapter,
      );
      for (int i = 1; i <= 5; i++) {
        enqueue(i);
        expect(
          service.statusOf('${chapter.scopePrefix}p$i@', config.mode),
          PageTranslationStatus.translating,
        );
      }
      session.close();
      session.close();
      enqueue(6);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      for (int i = 1; i <= 6; i++) {
        final key = '${chapter.scopePrefix}p$i@';
        expect(service.statusOf(key, config.mode), PageTranslationStatus.idle);
        expect(service.errorOf(key, config.mode), isNull);
        expect(TranslationStore().get(key), isNull);
      }
      expect(manager.currentTasks.single, same(bg));
      expect(bg.isRunning, isTrue);
    },
  );

  test('canceled generation never tries to open a model', () async {
    final engine = HyTranslator(path: 'does-not-exist.gguf');
    await expectLater(
      engine.translate(['hello'], 'zh', {}, null, shouldCancel: () => true),
      throwsA(isA<PipelineCanceled>()),
    );
    await engine.release();
  });

  test(
    'stop keeps completed pages and cancels only the linked upload',
    () async {
      final task = job('download');
      manager.currentTasks.add(task);
      final unrelated = CbzUpload({'translationTask': 'other'});
      uploads.jobs.addAll([
        CbzUpload({'translationTask': 'download', 'delete': true}),
        unrelated,
      ]);
      stopLibraryTranslation(task);
      expect(manager.currentTasks, isEmpty);
      expect(manager.historyTasks.single.done, 4);
      expect(uploads.jobs.single, same(unrelated));
      expect(ImageTranslationService.enabledComicKeys, contains('id@src'));
    },
  );

  test(
    'deletion waits for pending rendered pages and respects case and literal wildcard characters',
    () async {
      final cache = CacheManager();
      const prefix = 'pageTranslation@3@en>zh@src@Id_10%@';
      final neighbor = prefix.replaceFirst('Id_', 'id_');
      await cache.writeCache('${neighbor}0@p1@', [1, 2, 3]);
      final write = cache.writeCache('${prefix}0@p1@', [4, 5, 6]);
      expect(await cache.deleteByPrefix(prefix), 1);
      await write;
      expect(await cache.findCache('${prefix}0@p1@'), isNull);
      expect(await cache.findCache('${neighbor}0@p1@'), isNotNull);
    },
  );

  test(
    'delete clears local and API switches, paused jobs and multiple scopes for one source only',
    () async {
      final task = job('active');
      manager.currentTasks.addAll([task, job('paused', paused: true)]);
      manager.historyTasks.add(job('finished'));
      final separate = CbzUpload({
        'id': 'id',
        'type': ComicType.fromKey('src').value,
      });
      uploads.jobs.addAll([
        CbzUpload({'translationTask': 'paused'}),
        separate,
      ]);
      for (final source in ['src', 'other']) {
        for (final lang in ['ja', 'en']) {
          final chapter = TranslationChapterIdentity(
            scopePrefix: 'pageTranslation@3@$lang>zh@$source@id@c@',
            sourceKey: source,
            comicId: 'id',
            chapterId: 'c',
            sourceLang: lang,
            targetLang: 'zh',
          );
          TranslationStore().put(
            '${chapter.scopePrefix}p1@',
            const [],
            chapter: chapter,
          );
        }
      }
      await removeLibraryTranslation('id', 'src');
      expect(manager.currentTasks, isEmpty);
      expect(manager.historyTasks, isEmpty);
      expect(uploads.jobs.single, same(separate));
      expect(TranslationConfig.localChoice('id@src'), isNull);
      expect(ImageTranslationService.apiEnabled('id', 'src'), isFalse);
      expect(ImageTranslationService.enabledComicKeys, {'id@other'});
      expect(TranslationStore().chaptersFor('src', 'id'), isEmpty);
      expect(TranslationStore().chaptersFor('other', 'id'), hasLength(2));
      await removeLibraryTranslation('id', 'other');
      expect(ImageTranslationService.translatedComics, isEmpty);
    },
  );
}
