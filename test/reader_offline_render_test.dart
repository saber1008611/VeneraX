import 'package:venera/foundation/download_cbz.dart';
import 'package:venera/foundation/comic_details_cache.dart';
import 'package:venera/foundation/download_uploads.dart';
import 'package:venera/network/remote_storage/remote_storage.dart';
import 'package:archive/archive.dart';
import 'package:venera/components/components.dart';
import 'package:venera/pages/translated_comics_page.dart';
import 'package:venera/network/download.dart';
import 'package:venera/foundation/image_translation/pre_translation_tasks.dart';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/cache_manager.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/favorites.dart';
import 'package:venera/foundation/history.dart';
import 'package:flutter/services.dart';
import 'package:venera/foundation/image_translation/translation_config.dart';
import 'package:venera/foundation/image_translation/translation_engine.dart';
import 'package:venera/foundation/image_translation/translation_models.dart';
import 'package:venera/foundation/image_translation/translation_pipeline.dart';
import 'package:venera/foundation/image_translation/translation_service.dart';
import 'package:venera/foundation/image_translation/translation_store.dart';
import 'package:venera/foundation/image_translation/translation_worker.dart';
import 'package:venera/foundation/js_engine.dart';
import 'package:venera/foundation/local.dart';
import 'package:venera/foundation/res.dart';
import 'package:venera/pages/reader/reader.dart';
import 'package:venera/utils/translations.dart';
import 'package:venera/utils/opencc.dart';

const _sourceKey = 'continuous_chapter_jump_test';
const _chapters = ComicChapters({'ep1': 'Test'});

class _PageFile implements File {
  _PageFile(this.path, this.bytes);

  @override
  final String path;
  final Uint8List bytes;

  @override
  Future<bool> exists() async => true;

  @override
  Future<Uint8List> readAsBytes() async => bytes;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _PlatformFiles extends IOOverrides {
  _PlatformFiles(this.bytes);
  final Uint8List bytes;
  @override
  File createFile(String path) => path == 'file://reader-bubble.png'
      ? _PageFile(path, bytes)
      : super.createFile(path);
}

ComicSource _source() => ComicSource(
  'Chapter jump test',
  _sourceKey,
  null,
  null,
  null,
  null,
  const [],
  null,
  null,
  null,
  null,
  (id, ep) async {
    return Res(['file://reader-bubble.png']);
  },
  null,
  null,
  '',
  '',
  '1.0.0',
  null,
  null,
  null,
  null,
  null,
  null,
  null,
  null,
  null,
  null,
  null,
  null,
  false,
  false,
  null,
  null,
);

// Live frames let native inference, file reads and reader updates run in the
// same clock. Only the sample comic and the model directory are supplied.
void main() {
  final data = Platform.environment['VENERA_TEST_DATA'];
  if (!Platform.isWindows || data == null) {
    test('live reader needs VENERA_TEST_DATA', () {}, skip: true);
    return;
  }
  LiveTestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late Uint8List bytes;
  final source = _source();
  setUpAll(() async {
    temp = Directory.systemTemp.createTempSync('reader-offline-test-');
    App.dataPath = temp.path;
    App.cachePath = '${temp.path}/cache';
    await appdata.init();
    await AppTranslation.init();
    await OpenCC.init();
    await CacheManager().ready;
    await JsEngine().init();
    await ComicSourceManager().init();
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    await LocalManager().init();
    debugDefaultTargetPlatformOverride = null;
    await HistoryManager().init();
    await LocalFavoritesManager().init();
    await TranslationStore().init();
    ComicSourceManager().add(source);
    for (final component in [TranslationModels.hy, TranslationModels.fastOcr]) {
      final dest = Directory(component.directory)..createSync(recursive: true);
      for (final name in [...component.files.map((f) => f.name), 'verified']) {
        final file = File('$data/translation_models/${component.id}/$name');
        await file.copy('${dest.path}/$name');
      }
    }
    appdata.settings['language'] = 'en-US';
    appdata.settings['imageTranslationEngine'] = 'api';
    appdata.settings['imageTranslationProviders'] = [];
    appdata.settings['imageTranslationOcr'] = 'fast';
    appdata.settings['imageTranslationSource'] = 'auto';
    appdata.settings['imageTranslationTarget'] = 'zh';
    appdata.settings['adaptiveReading'] = false;
    appdata.settings['showChapterComments'] = false;
    appdata.settings['enableContinuousChapterReading'] = false;
    appdata.settings['enableClockAndBatteryInfoInReader'] = false;
    appdata.settings['enableTurnPageByVolumeKey'] = false;
    appdata.settings['enablePageAnimation'] = false;
    appdata.settings['autoRemoveFromReadLater'] = false;
    appdata.settings['limitImageWidth'] = false;
    appdata.settings['showPageNumberInReader'] = false;
    appdata.settings['readerPageSpacing'] = 0.0;
    await (FontLoader('comic')..addFont(
          File(
            'C:/Windows/Fonts/YuGothB.ttc',
          ).readAsBytes().then((v) => ByteData.view(v.buffer)),
        ))
        .load();
    await (FontLoader('Microsoft YaHei')..addFont(
          File(
            'C:/Windows/Fonts/msyh.ttc',
          ).readAsBytes().then((v) => ByteData.view(v.buffer)),
        ))
        .load();
    final r = ui.PictureRecorder();
    final c = ui.Canvas(r);
    c.drawColor(const ui.Color(0xffd4deed), ui.BlendMode.src);
    c.drawOval(
      const Rect.fromLTWH(30, 140, 740, 310),
      Paint()..color = Colors.white,
    );
    c.drawOval(
      const Rect.fromLTWH(30, 140, 740, 310),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4,
    );
    final b =
        ui.ParagraphBuilder(
            ui.ParagraphStyle(fontFamily: 'comic', fontSize: 42),
          )
          ..pushStyle(ui.TextStyle(color: Colors.black))
          ..addText('明日も学校に行くの？');
    final line = b.build()..layout(const ui.ParagraphConstraints(width: 660));
    c.drawParagraph(line, const ui.Offset(185, 264));
    final picture = r.endRecording();
    final img = await picture.toImage(800, 600);
    bytes = (await img.toByteData(
      format: ui.ImageByteFormat.png,
    ))!.buffer.asUint8List();
    img.dispose();
    picture.dispose();
    line.dispose();
  });
  tearDownAll(() async {
    await TranslationEngine.release();
    TranslationWorker.instance.dispose();
    await appdata.saveData(false);
    ComicDetailsCache().close();
    TranslationStore().close();
    LocalFavoritesManager().close();
    HistoryManager().close();
    LocalManager().close();
    JsEngine().dispose();
    await CacheManager.instance?.close();
    CacheManager.instance = null;
    await temp.delete(recursive: true);
  });
  testWidgets('reader paints the finished translation without turning pages', (
    tester,
  ) async {
    HttpOverrides.global = null;
    final dav = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final uploads = DownloadUploads.instance;
    final account = StorageAccount(
      id: 'dav',
      backend: StorageBackend.webdav,
      driver: 'webdav',
      name: 'local',
      authorization: {
        'url': 'http://127.0.0.1:${dav.port}/dav',
        'user': 'local',
        'password': 'test',
      },
    );
    appdata.settings[remoteStorageAccountsSetting] = [account.toJson()];
    final files = <String, List<int>>{};
    final methods = <String>[];
    dav.listen((req) async {
      final path = req.uri.path;
      final response = req.response;
      methods.add(req.method);
      switch (req.method) {
        case 'HEAD':
          response.statusCode = files.containsKey(path) ? 200 : 404;
        case 'MKCOL':
          response.statusCode = 201;
        case 'PUT':
          files[path] = await req.expand((e) => e).toList();
          response.statusCode = 201;
        case 'GET':
          response.add(files[path]!);
        default:
          response.statusCode = 405;
      }
      await response.close();
    });
    uploads
      ..configure(account, '/books/')
      ..enable(true)
      ..setDeletion(true);
    final endpoint = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    int requests = 0;
    endpoint.listen((r) {
      requests++;
      r.response.statusCode = 401;
      r.response.close();
    });
    appdata.settings['imageTranslationProviders'] = [
      {
        'id': 'dummy',
        'name': 'dummy',
        'url': 'http://127.0.0.1:${endpoint.port}/v1',
        'key': 'dummy',
        'model': 'test',
      },
    ];
    IOOverrides.global = _PlatformFiles(bytes);
    try {
      for (final mode in ['galleryLeftToRight', 'continuousTopToBottom']) {
        appdata.settings['readerMode'] = mode;
        appdata.settings['enableReaderAcnetUpscale'] = false;
        final cid = 'test-$mode';
        expect(
          ImageTranslationService.isEnabledForComic(cid, _sourceKey),
          isFalse,
        );
        final history = History.fromMap({
          'id': cid,
          'type': source.intKey,
          'title': 'Test',
          'ep': 1,
          'page': 1,
        });
        const boundary = ValueKey('reader-result');
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: App.rootNavigatorKey,
            home: Scaffold(
              body: RepaintBoundary(
                key: boundary,
                child: Reader(
                  type: ComicType(source.intKey),
                  cid: cid,
                  name: 'Test',
                  chapters: _chapters,
                  history: history,
                  initialChapter: 1,
                  initialPage: 1,
                  author: '',
                  tags: const [],
                ),
              ),
            ),
          ),
        );
        Future<void> frames(int n) async {
          for (var i = 0; i < n; i++) {
            await tester.pump(const Duration(milliseconds: 80));
          }
        }

        Future<Uint8List> shot(String stage) async {
          final paint = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(boundary),
          );
          final image = await paint.toImage();
          final pixels = (await image.toByteData())!.buffer.asUint8List();
          final png = (await image.toByteData(
            format: ui.ImageByteFormat.png,
          ))!.buffer.asUint8List();
          await File('build/$mode-$stage.png').writeAsBytes(png);
          image.dispose();
          return pixels;
        }

        await frames(8);
        final original = await shot('before');
        final dynamic scaffold = tester.state(
          find.byWidgetPredicate(
            (w) => w.runtimeType.toString() == '_ReaderScaffold',
          ),
        );
        scaffold.openOrClose();
        await frames(5);
        final toggle = find.byKey(const ValueKey('reader-local-translation'));
        final compare = find.byKey(
          const ValueKey('reader-compare-translation'),
        );
        expect(tester.widget<Switch>(toggle).value, isFalse);
        await tester.tap(toggle);
        await frames(4);
        expect(tester.widget<Switch>(toggle).value, isTrue);
        expect(compare, findsOneWidget);
        scaffold.openOrClose();
        await frames(5);
        expect(appdata.settings['imageTranslationEngine'], 'api');
        final key = ImageTranslationService.cacheKeyFor(
          _sourceKey,
          cid,
          'ep1',
          1,
        );
        final service = ImageTranslationService.instance;
        final config = TranslationConfig.of(cid, _sourceKey);
        expect(config.offline, isTrue);
        for (var i = 0; i < 170; i++) {
          await frames(1);
          if (await service.findTranslated(key, config.mode) != null ||
              service.errorOf(key, config.mode) != null) {
            break;
          }
        }
        await frames(7);
        final result = await shot('after');
        final translated = await service.findTranslated(key, config.mode);
        debugPrint(
          'CHECK $mode $key ${service.statusOf(key, config.mode)} ${service.errorOf(key, config.mode)} ${translated?.path} ${TranslationStore().get(key)?.map((e) => e.text)}',
        );
        expect(translated, isNotNull);
        await translated!.copy('build/$mode-cache.png');
        expect(service.isTranslated(key, config.mode), isTrue);
        expect(
          listEquals(
            original.sublist(800 * 250 * 4, 800 * 346 * 4),
            result.sublist(800 * 250 * 4, 800 * 346 * 4),
          ),
          isFalse,
        );
        final ocr = await PageTranslationPipeline().ocrPage(
          await File('build/$mode-after.png').readAsBytes(),
          sourceLang: 'zh',
          targetLang: 'en',
        );
        final readback = ocr.pending.map((b) => b.text).join();
        debugPrint('SCREEN $mode $readback');
        expect(readback, contains('学校'));
        expect(readback, contains('明天'));
        scaffold.openOrClose();
        await frames(5);
        await tester.tap(compare);
        await frames(6);
        final peek = await shot('original');
        List<int> bubble(Uint8List pixels) =>
            pixels.sublist(800 * 250 * 4, 800 * 346 * 4);
        expect(
          listEquals(bubble(peek), bubble(original)),
          isTrue,
          reason: 'show original',
        );
        await tester.tap(compare);
        await frames(6);
        final restored = await shot('restored');
        expect(
          listEquals(bubble(restored), bubble(result)),
          isTrue,
          reason: 'restore translation',
        );
        await tester.tap(toggle);
        await frames(6);
        expect(tester.widget<Switch>(toggle).value, isFalse);
        final stopped = await shot('disabled');
        expect(
          listEquals(bubble(stopped), bubble(original)),
          isTrue,
          reason: 'disable local',
        );
        expect(requests, 0);
        await tester.pumpWidget(const SizedBox());
        await frames(2);
      }
      final dir = Directory('${LocalManager().path}/sample');
      final chapter = Directory('${dir.path}/ch2')..createSync(recursive: true);
      final cover = File('${dir.path}/cover.png')..writeAsBytesSync(bytes);
      File('${chapter.path}/0.png').writeAsBytesSync(bytes);
      final download =
          ImagesDownloadTask(
              source: source,
              comicId: 'dl',
              chapters: ['ch2'],
              comic: ComicDetails.fromJson({
                'title': 'Download',
                'sourceKey': _sourceKey,
                'comicId': 'dl',
                'cover': '',
                'tags': {},
                'chapters': {'ch1': 'First', 'ch2': 'Second'},
              }),
            )
            ..path = dir.path
            ..translateAfterDownload = true;
      final saved = download.toJson()..['cover'] = cover.path;
      final resumed = DownloadTask.fromJson(saved)!;
      expect(resumed.translateAfterDownload, isTrue);
      await LocalManager().completePackedTask(resumed, {'ch2': 1}, () => true);
      expect(uploads.jobs.single.record['delete'], isTrue);
      expect(uploads.active, isNull);
      expect(methods, isEmpty);
      uploads.setBlocked(true);
      for (int i = 0; i < 200; i++) {
        await tester.pump(const Duration(milliseconds: 80));
        if (PreTranslationTaskManager.instance.runningTaskFor(
              'dl',
              _sourceKey,
            ) ==
            null) {
          break;
        }
      }
      final scopes = storedTranslationScopes(_sourceKey, 'dl');
      debugPrint('DOWNLOAD $scopes');
      expect(scopes.keys, ['ch2']);
      final dlkey = ImageTranslationService.cacheKeyFor(
        _sourceKey,
        'dl',
        'ch2',
        1,
      );
      expect(
        TranslationStore().get(dlkey)!.map((e) => e.text).join(),
        contains('明天'),
      );
      ImageTranslationService.setLocalEnabled('dl', _sourceKey, false);
      Future<void> waitFrames(int n) async {
        for (var i = 0; i < n; i++) {
          await tester.pump(const Duration(milliseconds: 80));
        }
      }

      Future<void> readLibrary(String stage) async {
        const library = ValueKey('library');
        await tester.pumpWidget(
          RepaintBoundary(
            key: library,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              navigatorKey: App.rootNavigatorKey,
              home: const TranslatedComicsPage(),
            ),
          ),
        );
        await waitFrames(6);
        await tester.tap(find.byType(ComicTile).first);
        await waitFrames(16);
        expect(find.byType(Reader), findsOneWidget);
        expect(tester.widget<Reader>(find.byType(Reader)).cid, 'dl');
        if (stage == 'after') {
          expect(tester.widget<Reader>(find.byType(Reader)).initialChapter, 2);
        }
        final screen = await tester
            .renderObject<RenderRepaintBoundary>(find.byKey(library))
            .toImage();
        final png = (await screen.toByteData(
          format: ui.ImageByteFormat.png,
        ))!.buffer.asUint8List();
        screen.dispose();
        await File('build/library-$stage.png').writeAsBytes(png);
        final ocr = await PageTranslationPipeline().ocrPage(
          png,
          sourceLang: 'zh',
          targetLang: 'en',
        );
        final readback = ocr.pending.map((b) => b.text).join();
        debugPrint('LIBRARY $stage $readback');
        expect(readback, contains('明天'));
        expect(requests, 0);
        App.rootNavigatorKey.currentState!.pop();
        await waitFrames(4);
        expect(find.byType(Reader), findsNothing);
        await tester.pumpWidget(const SizedBox());
        await waitFrames(3);
      }

      await readLibrary('after');
      expect(methods, isEmpty);
      final type = ComicType(source.intKey);
      final local = LocalManager().find('dl', type)!;
      final original = local.cbzFile('ch2')!;
      expect(await original.exists(), isTrue);
      uploads.setBlocked(false);
      for (int i = 0; i < 120 && uploads.active != null; i++) {
        await waitFrames(1);
      }
      debugPrint(
        'DAV $methods ${uploads.notice} ${uploads.jobs.map((j) => j.error)}',
      );
      expect(uploads.jobs, isEmpty);
      expect(methods, containsAllInOrder(['PUT', 'GET']));
      final zip = ZipDecoder().decodeBytes(files.values.single, verify: true);
      final page = zip.first.content;
      await File('build/webdav-after.png').writeAsBytes(page);
      final remote = await PageTranslationPipeline().ocrPage(
        page,
        sourceLang: 'zh',
        targetLang: 'en',
      );
      final remoteText = remote.pending.map((b) => b.text).join();
      debugPrint('WEB DAV IMAGE $remoteText');
      expect(remoteText, contains('明天'));
      expect(remoteText, contains('学校'));
      expect(await original.exists(), isFalse);
      expect(LocalManager().find('dl', type), isNull);
      final config = TranslationConfig.of('dl', _sourceKey);
      expect(
        await ImageTranslationService.instance.findTranslated(
          dlkey,
          config.mode,
        ),
        isNull,
      );
      await readLibrary('after-move');
      expect(requests, 0);
    } finally {
      IOOverrides.global = null;
      await endpoint.close(force: true);
      await dav.close(force: true);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
