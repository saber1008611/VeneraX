import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/features/webdav_library/webdav_library_source.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/network/remote_storage/remote_file_store.dart';
import 'package:venera/network/remote_storage/remote_storage.dart';

class _FakeStore extends RemoteFileStore {
  _FakeStore(this.files);

  final Map<String, List<RemoteEntry>> files;
  final requests = <String>[];

  @override
  StorageAccount get account => const StorageAccount(
    id: 'fake-account',
    backend: StorageBackend.webdav,
    driver: 'webdav',
    name: 'Fake',
    authorization: {},
  );

  @override
  Future<void> test() async {}

  @override
  Future<List<RemoteEntry>> list(String directory) async {
    requests.add(directory);
    return files[directory] ?? const [];
  }

  @override
  Future<RemoteEntry> stat(String path) async {
    for (final entries in files.values) {
      for (final entry in entries) {
        if (entry.path == path) return entry;
      }
    }
    throw StateError('Missing remote file: $path');
  }

  @override
  Future<RemoteLink> link(String path) async =>
      RemoteLink(url: 'https://fake.invalid$path');

  @override
  Future<RemoteTextFile> readText(String path) async =>
      throw StateError('Missing metadata: $path');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late String previousDataPath;

  setUp(() {
    previousDataPath = App.dataPath;
    tempDir = Directory.systemTemp.createTempSync('venera-live-test-');
    App.dataPath = tempDir.path;
    WebDavLibrarySource.liveModeOverride = true;
    WebDavLibrarySource.coverPrefetchEnabled = false;
    WebDavLibrarySource.resetCacheForTesting();
  });

  tearDown(() {
    WebDavLibrarySource.liveModeOverride = null;
    WebDavLibrarySource.resetCacheForTesting();
    App.dataPath = previousDataPath;
    tempDir.deleteSync(recursive: true);
  });

  WebDavLibraryEngine engineFor(_FakeStore store) => WebDavLibraryEngine(
    library: const RemoteLibrary(
      id: 'live-test',
      sourceKey: 'remote_library_live_test',
      accountId: 'fake-account',
      directories: ['/root/'],
      name: 'Live test',
      autoRefresh: false,
    ),
    store: store,
  );

  test('live listing reads only the configured root and skips discovery', () async {
    final store = _FakeStore({
      '/root/': [
        const RemoteEntry(
          name: 'Series',
          path: '/root/Series/',
          isDirectory: true,
        ),
        const RemoteEntry(
          name: 'RootBook.zip',
          path: '/root/RootBook.zip',
          isDirectory: false,
          size: 100,
        ),
      ],
      '/root/Series/': [
        const RemoteEntry(
          name: 'Vol 1.cbz',
          path: '/root/Series/Vol 1.cbz',
          isDirectory: false,
          size: 100,
        ),
        const RemoteEntry(
          name: 'Vol 2.cbz',
          path: '/root/Series/Vol 2.cbz',
          isDirectory: false,
          size: 100,
        ),
      ],
    });
    final engine = engineFor(store);

    final first = await engine.loadComicsInRoot('/root/', 1);
    expect(first.error, isFalse);
    expect(first.data.map((comic) => comic.title), ['RootBook', 'Series']);
    expect(store.requests, ['/root/']);

    final second = await engine.loadComicsInRoot('/root/', 1);
    expect(second.data.map((comic) => comic.id), first.data.map((c) => c.id));
    expect(store.requests, ['/root/']);
  });

  test('opening a directory aggregates its archives into volumes', () async {
    final store = _FakeStore({
      '/root/': [
        const RemoteEntry(
          name: 'Series',
          path: '/root/Series/',
          isDirectory: true,
        ),
      ],
      '/root/Series/': [
        const RemoteEntry(
          name: 'Vol 1.cbz',
          path: '/root/Series/Vol 1.cbz',
          isDirectory: false,
          size: 100,
        ),
        const RemoteEntry(
          name: 'Vol 2.cbz',
          path: '/root/Series/Vol 2.cbz',
          isDirectory: false,
          size: 100,
        ),
      ],
    });
    final engine = engineFor(store);
    final listing = await engine.loadComicsInRoot('/root/', 1);
    final series = listing.data.single;

    final details = await engine.create().loadComicInfo!(series.id);
    expect(details.error, isFalse);
    expect(details.data.chapters, hasLength(2));
    expect(
      details.data.chapters!.allChapters.values,
      containsAll(['Vol 1', 'Vol 2']),
    );
    expect(store.requests, ['/root/', '/root/Series/']);
  });

  test('a directory with one archive is still readable as a volume', () async {
    final store = _FakeStore({
      '/root/': [
        const RemoteEntry(
          name: 'Single',
          path: '/root/Single/',
          isDirectory: true,
        ),
      ],
      '/root/Single/': [
        const RemoteEntry(
          name: 'Only.cbz',
          path: '/root/Single/Only.cbz',
          isDirectory: false,
          size: 100,
        ),
      ],
    });
    final engine = engineFor(store);
    final listing = await engine.loadComicsInRoot('/root/', 1);
    final comic = listing.data.single;

    final details = await engine.create().loadComicInfo!(comic.id);
    expect(details.error, isFalse);
    expect(details.data.chapters, hasLength(1));
    expect(details.data.chapters!.allChapters.values.single, 'Only');
  });

  test('archives in edition subdirectories keep their group', () async {
    final store = _FakeStore({
      '/root/': [
        const RemoteEntry(
          name: 'Series',
          path: '/root/Series/',
          isDirectory: true,
        ),
      ],
      '/root/Series/': [
        const RemoteEntry(
          name: 'JP',
          path: '/root/Series/JP/',
          isDirectory: true,
        ),
      ],
      '/root/Series/JP/': [
        const RemoteEntry(
          name: 'Vol 1.cbz',
          path: '/root/Series/JP/Vol 1.cbz',
          isDirectory: false,
          size: 100,
        ),
        const RemoteEntry(
          name: 'Vol 2.cbz',
          path: '/root/Series/JP/Vol 2.cbz',
          isDirectory: false,
          size: 100,
        ),
      ],
    });
    final engine = engineFor(store);
    final listing = await engine.loadComicsInRoot('/root/', 1);
    final details = await engine.create().loadComicInfo!(listing.data.single.id);

    expect(details.error, isFalse);
    expect(details.data.chapters!.isGrouped, isTrue);
    expect(details.data.chapters!.groups, ['JP']);
    expect(details.data.chapters!.allChapters, hasLength(2));
  });

  test('live covers resolve to the folder cover on demand', () async {
    final store = _FakeStore({
      '/root/': [
        const RemoteEntry(
          name: 'Covered',
          path: '/root/Covered/',
          isDirectory: true,
        ),
      ],
      '/root/Covered/': [
        const RemoteEntry(
          name: 'cover.jpg',
          path: '/root/Covered/cover.jpg',
          isDirectory: false,
          size: 100,
        ),
        const RemoteEntry(
          name: '001.jpg',
          path: '/root/Covered/001.jpg',
          isDirectory: false,
          size: 100,
        ),
      ],
    });
    final engine = engineFor(store);
    final source = engine.create();
    final listing = await engine.loadComicsInRoot('/root/', 1);
    final comic = listing.data.single;

    final config = await source.getThumbnailLoadingConfig!(comic.cover, comic.id);
    expect(config['url'], 'https://fake.invalid/root/Covered/cover.jpg');
  });
}
