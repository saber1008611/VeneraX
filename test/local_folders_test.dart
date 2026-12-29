import 'dart:io';

import 'package:archive/archive.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/features/webdav_library/local_folders.dart';
import 'package:venera/features/webdav_library/webdav_library_source.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/features/webdav_library/remote_library_runtime.dart';
import 'package:venera/network/remote_storage/remote_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late Directory root;
  setUp(() {
    temp = Directory.systemTemp.createTempSync('local-library-');
    App.dataPath = temp.path;
    App.cachePath = temp.path;
    root = Directory('${temp.path}/漫画')..createSync();
    WebDavLibrarySource.liveModeOverride = false;
    WebDavLibrarySource.coverPrefetchEnabled = false;
    WebDavLibrarySource.resetCacheForTesting();
  });
  tearDown(() {
    LocalFolders.entries.value = const [];
    WebDavLibrarySource.liveModeOverride = null;
    WebDavLibrarySource.resetCacheForTesting();
    temp.deleteSync(recursive: true);
  });

  test(
    'folder resolves for the reader without registering a cloud account or a Discover source',
    () async {
      final sources = ComicSourceManager();
      final previous = ComicSourceManager.runtimeSourceProvider;
      ComicSourceManager.runtimeSourceProvider = remoteLibraryComicSources;
      LocalFolders.entries.addListener(sources.refreshRuntimeSources);
      addTearDown(() {
        LocalFolders.entries.removeListener(sources.refreshRuntimeSources);
        ComicSourceManager.runtimeSourceProvider = previous;
        sources.refreshRuntimeSources();
      });
      final folder = await LocalFolders.add(root.path);
      final key = folder.library.sourceKey;
      expect(ComicSource.find(key), isNotNull);
      expect(
        sources.scriptSources.where((source) => source.key == key),
        isEmpty,
      );
      expect(
        RemoteComicLibraryRegistry.read().where(
          (item) => item.sourceKey == key,
        ),
        isEmpty,
      );
      expect(
        RemoteStorageAccounts.instance.account(folder.library.accountId),
        isNull,
      );
      expect(WebDavLibraryEngines.find(key), isNotNull);
      await LocalFolders.remove(folder);
      expect(WebDavLibraryEngines.find(key), isNull);
      expect(ComicSource.find(key), isNull);
    },
  );

  test(
    'folder survives restart, deduplicates and never deletes original files',
    () async {
      final page = File('${root.path}/01.jpg')..writeAsBytesSync([1, 2, 3]);
      final folder = await LocalFolders.add(root.path);
      await LocalFolders.add('${root.path}/.');
      expect(LocalFolders.entries.value, hasLength(1));
      LocalFolders.entries.value = const [];
      await LocalFolders.restore();
      final restored = LocalFolders.entries.value.single;
      expect(restored.library.sourceKey, folder.library.sourceKey);
      expect(await restored.range('/01.jpg', 1, 2), [2, 3]);
      await expectLater(
        restored.bytes('/../local-folders.json'),
        throwsA(isA<FileSystemException>()),
      );
      final engine = WebDavLibraryEngine(
        library: restored.library,
        store: restored,
      );
      final result = await engine.loadComicsInRoot('/', 1);
      expect(result.error, isFalse, reason: result.errorMessage);
      expect(result.data, hasLength(1));
      final book = result.data.single;
      expect(book.title, folder.name);
      final details = await engine.create().loadComicInfo!(book.id);
      expect(details.error, isFalse, reason: details.errorMessage);
      expect(details.data.title, folder.name);
      await LocalFolders.remove(restored);
      await LocalFolders.restore();
      expect(LocalFolders.entries.value, isEmpty);
      expect(page.readAsBytesSync(), [1, 2, 3]);
    },
  );

  test(
    'CBZ entries use the shared range reader for cover and page bytes',
    () async {
      final bytes = ZipEncoder().encodeBytes(
        Archive()
          ..addFile(ArchiveFile.bytes('1.jpg', [1, 2, 3]))
          ..addFile(ArchiveFile.bytes('2.jpg', [4, 5, 6])),
      );
      File('${root.path}/book.cbz').writeAsBytesSync(bytes);
      final store = await LocalFolders.add(root.path);
      final engine = WebDavLibraryEngine(library: store.library, store: store);
      final source = engine.create();
      final book = (await engine.loadComicsInRoot('/', 1)).data.single;
      final cover = await source.getThumbnailLoadingConfig!(
        book.cover,
        book.id,
      );
      expect(await cover['loadBytes'](CancelToken()), [1, 2, 3]);
      final pages = await source.loadComicPages!(book.id, null);
      expect(pages.error, isFalse, reason: pages.errorMessage);
      expect(pages.data, hasLength(2));
      final second = await source.getImageLoadingConfig!(
        pages.data.last,
        book.id,
        '',
      );
      expect(await second['loadBytes'](CancelToken()), [4, 5, 6]);
    },
  );

  test(
    'local folder uses library listing, details, thumbnail and reader paths',
    () async {
      final series = Directory('${root.path}/Series')..createSync();
      File('${series.path}/01.jpg').writeAsBytesSync([1, 2, 3]);
      File('${series.path}/02.jpg').writeAsBytesSync([4, 5, 6]);
      final store = await LocalFolders.add(root.path);
      final engine = WebDavLibraryEngine(library: store.library, store: store);
      final source = engine.create();
      final result = await engine.loadComicsInRoot('/', 1);
      expect(result.error, isFalse, reason: result.errorMessage);
      final book = result.data.single;
      expect(book.title, 'Series');
      final details = await source.loadComicInfo!(book.id);
      expect(details.error, isFalse, reason: details.errorMessage);
      final pages = await source.loadComicPages!(book.id, null);
      expect(pages.error, isFalse, reason: pages.errorMessage);
      expect(pages.data, hasLength(2));
      final cover = await source.getThumbnailLoadingConfig!(
        book.cover,
        book.id,
      );
      expect(await cover['loadBytes'](CancelToken()), [1, 2, 3]);
    },
  );
}
