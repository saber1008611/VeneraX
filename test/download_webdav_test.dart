import 'dart:io';
import 'package:venera/foundation/image_translation/translation_store.dart';
import 'package:venera/foundation/image_translation/pre_translation_tasks.dart';
import 'dart:convert';
import 'dart:ui' as ui;
import 'package:archive/archive.dart';
import 'package:venera/foundation/local_webdav_export.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/download_cbz.dart';
import 'package:venera/foundation/download_uploads.dart';
import 'package:venera/foundation/js_engine.dart';
import 'package:venera/foundation/local.dart';
import 'package:venera/network/download_webdav.dart';
import 'package:venera/network/remote_storage/remote_storage.dart';
import 'package:venera/network/webdav.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late HttpServer server;
  late StorageAccount account;
  late DownloadWebDav client;
  late DownloadUploads queue;
  final calls = <String>[];
  final files = <String, List<int>>{};
  final dirs = <String>{};
  int? head;
  int? put;
  bool corrupt = false;
  bool interrupt = false;
  void Function()? onRead;
  setUpAll(() async {
    HttpOverrides.global = null;
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    root = Directory.systemTemp.createTempSync('cbz-webdav-');
    App.dataPath = root.path;
    App.cachePath = '${root.path}/cache';
    await appdata.init();
    await JsEngine().init();
    await ComicSourceManager().init();
    await LocalManager().init();
    await TranslationStore().init();
    LocalManager().path = root.path;
    debugDefaultTargetPlatformOverride = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final url = 'http://127.0.0.1:${server.port}/dav';
    account = StorageAccount(
      id: 'test',
      backend: StorageBackend.webdav,
      driver: 'webdav',
      name: 'local',
      authorization: {'url': url, 'user': 'user', 'password': 'test-secret'},
    );
    appdata.settings[remoteStorageAccountsSetting] = [account.toJson()];
    client = DownloadWebDav(
      WebDavEndpoint(url: url, user: 'user', password: 'test-secret'),
    );
    server.listen((req) async {
      final path = '/${req.uri.pathSegments.join('/')}';
      calls.add('${req.method} $path');
      final response = req.response;
      switch (req.method) {
        case 'HEAD':
          response.statusCode =
              head ??
              (dirs.contains(path) || files.containsKey(path) ? 200 : 404);
          if (head == 302) response.headers.set('Location', '/unexpected');
        case 'MKCOL':
          expect(req.headers.value('if-none-match'), '*');
          response.statusCode = dirs.add(path) ? 201 : 405;
        case 'PUT':
          expect(req.headers.value('if-none-match'), '*');
          final bytes = await req.expand((e) => e).toList();
          expect(bytes.length, req.contentLength);
          if (interrupt) {
            (await response.detachSocket(writeHeaders: false)).destroy();
            return;
          }
          response.statusCode = put ?? (files.containsKey(path) ? 412 : 201);
          if (response.statusCode == 201) files[path] = bytes;
        case 'GET':
          onRead?.call();
          final bytes = List.of(files[path]!);
          if (corrupt) bytes[0] ^= 1;
          response.add(bytes);
        default:
          fail('Unexpected method ${req.method}');
      }
      await response.close();
    });
  });
  setUp(() {
    calls.clear();
    files.clear();
    dirs.clear();
    head = put = null;
    corrupt = interrupt = false;
    onRead = null;
    queue = DownloadUploads()
      ..configure(account, '/漫画 库/')
      ..enable(true)
      ..setDeletion(true);
    expect(queue.enabled, isTrue);
  });
  tearDownAll(() async {
    TranslationStore().close();
    await server.close(force: true);
    try {
      await root.delete(recursive: true);
    } catch (_) {}
  });
  Future<PackedDownload> prepare(String name, {bool multi = false}) async {
    final comic = LocalComic(
      id: name,
      title: name,
      subtitle: '',
      tags: [],
      directory: name,
      chapters: multi ? const ComicChapters({'1': '第一话', '2': '第二话'}) : null,
      cover: 'cover.jpg',
      comicType: const ComicType(789),
      downloadedChapters: multi ? ['1', '2'] : [],
      createdAt: DateTime.now(),
    );
    Directory(comic.baseDir).createSync();
    comic.coverFile.writeAsBytesSync([3, 4]);
    final keys = multi ? ['1', '2'] : [''];
    for (final key in keys) {
      final folder = Directory('${comic.baseDir}/$key')
        ..createSync(recursive: true);
      File('${folder.path}/0.jpg').writeAsBytesSync([1, 2, 3]);
    }
    final packed = await DownloadCbz.pack(comic, {
      for (final key in keys) key: 1,
    });
    await LocalManager().add(packed.comic);
    await packed.cleanStaging();
    return packed;
  }

  LocalWebDavExport manual([WebDavFormat format = WebDavFormat.cbz]) =>
      LocalWebDavExport(queue, queue.destinationKey!, format);

  test(
    'manual CBZ merges chapters in order with auto upload disabled',
    () async {
      queue.enable(false);
      final book = (await prepare('手动多话', multi: true)).comic;
      final note = File('${book.baseDir}/notes.txt')..writeAsStringSync('keep');
      final paths = ['1', '2'].map((id) => book.cbzFile(id)!).toList();
      await manual().move(book);
      final archive = ZipDecoder().decodeBytes(files['/dav/漫画 库/手动多话.cbz']!);
      expect(archive.map((e) => e.name), [
        '00001.jpg',
        '00002.jpg',
        'cover.jpg',
        'ComicInfo.xml',
        'metadata.json',
      ]);
      expect(archive.first.content, [1, 2, 3]);
      expect(archive[2].content, [3, 4]);
      expect(book.coverFile.existsSync(), isFalse);
      expect(utf8.decode(archive.last.content), contains('第二话'));
      expect(paths.every((file) => !file.existsSync()), isTrue);
      expect(note.readAsStringSync(), 'keep');
      expect(LocalManager().find(book.id, book.comicType), isNull);
      expect(queue.enabled, isFalse);
    },
  );

  test(
    'manual PDF converts a real page, verifies it and removes original',
    () async {
      final recorder = ui.PictureRecorder();
      ui.Canvas(
        recorder,
      ).drawColor(const ui.Color(0xff123456), ui.BlendMode.src);
      final picture = recorder.endRecording();
      final image = await picture.toImage(2, 3);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      picture.dispose();
      final original = (await prepare('手动PDF')).comic;
      final file = File(original.baseDir);
      await DownloadCbz.encodeVerified(
        [
          (File(
            '${root.path}/page.png',
          )..writeAsBytesSync(png!.buffer.asUint8List())).path,
        ],
        file.path,
        '<ComicInfo/>',
      );
      await manual(WebDavFormat.pdf).move(original);
      final pdf = latin1.decode(files['/dav/漫画 库/手动PDF.pdf']!);
      expect(pdf, startsWith('%PDF-1.7'));
      expect(pdf, contains('/Count 1'));
      expect(pdf, endsWith('%%EOF\n'));
      expect(calls.last, 'GET /dav/漫画 库/手动PDF.pdf');
      expect(file.existsSync(), isFalse);
      expect(LocalManager().find(original.id, original.comicType), isNull);
    },
  );

  for (final mode in [
    'corrupt',
    'conflict',
    'changed',
    'cancel',
    'blocked',
    'retarget',
  ]) {
    test('manual upload keeps original on $mode', () async {
      final book = (await prepare('safe-$mode')).comic;
      final file = File(book.baseDir);
      final batch = manual();
      switch (mode) {
        case 'corrupt':
          corrupt = true;
        case 'conflict':
          head = 200;
        case 'changed':
          onRead = () => file.writeAsBytesSync([9]);
        case 'cancel':
          onRead = batch.cancel;
        case 'blocked':
          queue.setBlocked(true);
        case 'retarget':
          queue.configure(account, '/elsewhere/');
      }
      await expectLater(batch.move(book), throwsA(isA<UploadError>()));
      expect(file.existsSync(), isTrue);
      expect(LocalManager().find(book.id, book.comicType), isNotNull);
      if (mode == 'blocked' || mode == 'retarget') expect(calls, isEmpty);
    });
  }

  Future<void> finish(DownloadUploads q) async {
    final end = DateTime.now().add(const Duration(seconds: 12));
    while (q.active != null) {
      if (DateTime.now().isAfter(end)) fail('timeout $calls');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  test(
    'machine translation waits, rejects missing results and protects originals on corrupt readback',
    () async {
      final packed = await prepare('offline');
      final comic = packed.comic;
      final original = File(comic.baseDir);
      final tasks = PreTranslationTaskManager.instance;
      final task = PreTranslationTask(
        id: 'offline',
        cid: comic.id,
        sourceKey: comic.sourceKey,
        comicType: comic.comicType,
        title: comic.title,
        chapters: [PreTranslationChapter(eid: '0', title: comic.title)],
        createdAt: DateTime.now(),
        localOnly: true,
      );
      tasks.currentTasks.add(task);
      queue.enqueue(packed, translation: task);
      expect(queue.active, isNull);
      expect(calls, isEmpty);
      tasks.currentTasks.remove(task);
      tasks.clearHistory();
      await finish(queue);
      final job = queue.jobs.single;
      expect(job.error, 'Translation incomplete');
      expect(calls, isEmpty);
      expect(await original.exists(), isTrue);
      TranslationStore().put(job.record['scope'] + 'p1@', const []);
      corrupt = true;
      queue.retry(job);
      await finish(queue);
      expect(calls.last, startsWith('GET '));
      expect(job.error, isNotNull);
      expect(await cbzDigest(original), job.digest);
      expect(LocalManager().find(comic.id, comic.comicType), isNotNull);
    },
  );

  test(
    'single uploaded then verified and removed from local library',
    () async {
      final packed = await prepare('单话');
      final file = File(packed.comic.baseDir);
      final bytes = file.readAsBytesSync();
      queue.enqueue(packed);
      await finish(queue);
      expect(
        queue.jobs,
        isEmpty,
        reason: '${queue.jobs.firstOrNull?.error} $calls',
      );
      expect(calls, [
        'HEAD /dav/漫画 库/单话.cbz',
        'PUT /dav/漫画 库/单话.cbz',
        'GET /dav/漫画 库/单话.cbz',
      ]);
      expect(files.values.single, bytes);
      expect(file.existsSync(), isFalse);
      expect(LocalManager().find('单话', packed.comic.comicType), isNull);
    },
  );
  test(
    'one book directory, only verified chapter removed, other files retained',
    () async {
      final packed = await prepare('多话', multi: true);
      final comic = packed.comic;
      final other = File('${comic.baseDir}/notes.txt')
        ..writeAsStringSync('keep');
      final second = comic.cbzFile('2')!;
      files['/dav/漫画 库/多话/${packed.chapters.last.fileName}'] = [9];
      queue.enqueue(packed);
      await finish(queue);
      expect(calls.where((s) => s.startsWith('MKCOL')), [
        'MKCOL /dav/漫画 库/多话/',
      ]);
      expect(calls.where((s) => s.startsWith('PUT')), hasLength(1));
      expect(second.existsSync(), isTrue);
      expect(files.values.first, [9]);
      expect(other.readAsStringSync(), 'keep');
      expect(LocalManager().find('多话', comic.comicType)!.downloadedChapters, [
        '2',
      ]);
      expect(queue.jobs.single.error, 'Remote file already exists');
    },
  );
  for (final code in [200, 302, 401, 403, 405, 500]) {
    test('HEAD $code prevents write', () async {
      head = code;
      final packed = await prepare('head$code');
      queue.enqueue(packed);
      await finish(queue);
      expect(calls, hasLength(1));
      expect(File(packed.comic.baseDir).existsSync(), isTrue);
      expect(queue.jobs.single.error, isNotNull);
    });
  }
  for (final code in [200, 204, 301, 409, 412, 507]) {
    test('PUT $code never permits deletion', () async {
      put = code;
      final packed = await prepare('put$code');
      queue.enqueue(packed);
      await finish(queue);
      expect(calls, hasLength(2));
      expect(File(packed.comic.baseDir).existsSync(), isTrue);
      expect(queue.jobs.single.error, 'PUT $code');
    });
  }
  test('truncated connection cannot delete or repeat the PUT', () async {
    interrupt = true;
    final packed = await prepare('interrupt');
    queue.enqueue(packed);
    await finish(queue);
    expect(calls, hasLength(2));
    expect(File(packed.comic.baseDir).existsSync(), isTrue);
    expect(queue.jobs.single.error, isNotNull);
  });
  test('same length altered remote bytes keep the original', () async {
    corrupt = true;
    final packed = await prepare('corrupt');
    queue.enqueue(packed);
    await finish(queue);
    expect(queue.jobs.single.error, 'Verification failed');
    expect(File(packed.comic.baseDir).existsSync(), isTrue);
    queue.retry(queue.jobs.single);
    await finish(queue);
    expect(calls.where((e) => e.startsWith('PUT')), hasLength(1));
  });
  test('changing deletion setting during readback keeps local', () async {
    onRead = () => queue.setDeletion(false);
    final packed = await prepare('toggle');
    queue.enqueue(packed);
    await finish(queue);
    expect(queue.jobs, isEmpty);
    expect(File(packed.comic.baseDir).existsSync(), isTrue);
  });
  test('replaced local file preserved during verification', () async {
    final packed = await prepare('changed');
    final file = File(packed.comic.baseDir);
    onRead = () => file.writeAsStringSync('replacement');
    queue.enqueue(packed);
    await finish(queue);
    expect(file.readAsStringSync(), 'replacement');
    expect(queue.jobs.single.error, 'Local CBZ changed');
  });
  test('queue restore does not store secrets or redirect jobs', () async {
    final packed = await prepare('paused');
    queue
      ..setBlocked(true)
      ..enqueue(packed);
    expect(calls, isEmpty);
    expect(
      File('${root.path}/cbz_uploads.json').readAsStringSync(),
      isNot(contains('test-secret')),
    );
    final restored = DownloadUploads()
      ..setBlocked(true)
      ..restore();
    expect(restored.jobs, hasLength(1));
    restored
      ..configure(account, '/other/')
      ..enable(true)
      ..setBlocked(false);
    await finish(restored);
    expect(calls, isEmpty);
    expect(File(packed.comic.baseDir).existsSync(), isTrue);
  });
  test('reading this book preserves its copy', () async {
    final packed = await prepare('open');
    final owner = Object();
    DownloadCbz.readers[owner] = () =>
        (packed.comic.id, packed.comic.comicType);
    addTearDown(() => DownloadCbz.readers.remove(owner));
    queue.enqueue(packed);
    await finish(queue);
    expect(File(packed.comic.baseDir).existsSync(), isTrue);
    expect(queue.notice, 'Uploaded, local copy retained');
  });
  test('without auto-delete upload does not use extra download data', () async {
    final packed = await prepare('keep');
    queue
      ..setDeletion(false)
      ..enqueue(packed);
    await finish(queue);
    expect(calls.map((s) => s.split(' ').first), ['HEAD', 'PUT']);
    expect(File(packed.comic.baseDir).existsSync(), isTrue);
    expect(queue.jobs, isEmpty);
  });
  test('invalid segments fail before contact', () async {
    for (final target in ['/../', '/a\\b/', '/%2F/']) {
      await expectLater(
        client.create(
          file: File('none'),
          digest: '',
          directory: target,
          name: 'test.cbz',
          verify: true,
          allowed: () => true,
        ),
        throwsFormatException,
      );
    }
    expect(calls, isEmpty);
  });
}
