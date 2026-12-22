import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/features/webdav_library/webdav_library_source.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/network/remote_storage/remote_storage.dart';

import 'fake_library_store.dart';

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

  WebDavLibraryEngine engineFor(FakeLibraryStore store) => WebDavLibraryEngine(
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
    final store = FakeLibraryStore({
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

  test('an explicit open retries an empty root and keeps nonempty hits', () async {
    final store = FakeLibraryStore({'/root/': []});
    final engine = engineFor(store);
    expect((await engine.loadComicsInRoot('/root/', 1)).data, isEmpty);
    store.files['/root/'] = [
      const RemoteEntry(
        name: 'Book.cbz', path: '/root/Book.cbz', isDirectory: false, size: 123,
      ),
    ];
    for (var i = 0; i < 2; i++) {
      final result = await engine.loadComicsInRoot('/root/', 1, recheckEmpty: true);
      expect(result.data.single.title, 'Book');
    }
    expect(store.requests, ['/root/', '/root/']);
  });

  test('cloud pages reuse the sorted listing only for the same root', () async {
    final store = FakeLibraryStore({
      '/root/': [
        for (var i = 42; i >= 1; i--)
          RemoteEntry(name: 'Book $i', path: '/root/Book $i/', isDirectory: true),
      ],
    });
    final engine = engineFor(store);
    final first = await engine.loadComicsInRoot('/root/', 1);
    final middle = await engine.loadComicsInRoot('/root/', 2);
    final last = await engine.loadComicsInRoot('/root/', 3);
    expect(first.subData, 3);
    expect((await engine.nextComic(first.data.last.id))?.title, 'Book 21');
    expect(await engine.nextComic(last.data.last.id), isNull);
    expect(middle.data.first.title, 'Book 21');
    expect(last.data, hasLength(2));
    expect(last.data.last.title, 'Book 42');
    final again = await engine.loadComicsInRoot('/root/', 1);
    expect(again.data.first, same(first.data.first));
    expect(store.requests, ['/root/']);
    expect((await engine.loadComicsInRoot('/other/', 1)).data, isEmpty);
  });

  test('continuation follows mixed formats and skips empty roots without wrapping', () async {
    const formats = ['zip', 'cbz', 'epub', 'pdf', 'mobi', 'azw', 'azw3', 'prc'];
    final store = FakeLibraryStore({
      '/root/': [
        const RemoteEntry(name: '0', path: '/root/0/', isDirectory: true),
        for (final (i, ext) in formats.indexed)
          RemoteEntry(
            name: '${i + 1}.$ext',
            path: '/root/${i + 1}.$ext',
            isDirectory: false,
            size: 100,
          ),
      ],
      '/next/': [
        const RemoteEntry(name: 'Last', path: '/next/Last/', isDirectory: true),
      ],
    });
    final engine = WebDavLibraryEngine(
      library: const RemoteLibrary(
        id: 'multi', sourceKey: 'remote_library_multi', accountId: 'fake-account',
        directories: ['/root/', '/empty/', '/next/'],
        name: 'Multi', autoRefresh: false,
      ),
      store: store,
    );
    final listing = (await engine.loadComicsInRoot('/root/', 1)).data;
    expect(listing, hasLength(formats.length + 1));
    for (var i = 1; i < listing.length; i++) {
      expect((await engine.nextComic(listing[i - 1].id))?.id, listing[i].id);
    }
    final last = await engine.nextComic(listing.last.id);
    expect(last?.title, 'Last');
    expect(await engine.nextComic(last!.id), isNull);
    expect(store.requests, ['/root/', '/empty/', '/next/']);
  });

  test('opening a directory aggregates its archives into volumes', () async {
    final store = FakeLibraryStore({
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
    final store = FakeLibraryStore({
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
    final store = FakeLibraryStore({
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
    final store = FakeLibraryStore({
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
