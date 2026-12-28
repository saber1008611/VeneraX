import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/features/webdav_library/webdav_library_cache.dart';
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

  test('switching folders reuses order until the listing is refreshed', () async {
    final store = FakeLibraryStore({
      '/root/': [
        for (var i = 25; i > 0; i--)
          RemoteEntry(
            name: 'Book $i.cbz',
            path: '/root/Book $i.cbz',
            isDirectory: false,
            size: i,
          ),
      ],
      '/other/': [
        const RemoteEntry(name: 'Other', path: '/other/Other/', isDirectory: true),
      ],
    });
    final engine = engineFor(store);
    final first = (await engine.loadComicsInRoot('/root/', 1)).data.first;
    await engine.loadComicsInRoot('/other/', 1);
    final again = await engine.loadComicsInRoot('/root/', 1);
    expect(again.data.first, same(first));
    expect(again.data.first.title, 'Book 1');
    expect(store.requests, ['/root/', '/other/']);
    store.files['/root/'] = [
      const RemoteEntry(name: 'New', path: '/root/New/', isDirectory: true),
    ];
    await engine.synchronize(force: true);
    final fresh = await engine.loadComicsInRoot('/root/', 1);
    expect(fresh.data.single.title, 'New');
  });

  test('indexed grid skips snapshots but preserves roots, order and full reads', () async {
    WebDavLibrarySource.liveModeOverride = false;
    final cache = WebDavLibraryCache.instance;
    const key = 'remote-library:live-test';
    const snapshot = {
      'formatVersion': webDavLibrarySnapshotFormatVersion,
      'pages': ['a.jpg', 'b.jpg'],
    };
    cache.setLastSuccessfulSync(key, DateTime.now().millisecondsSinceEpoch);
    for (var i = 1; i <= 3; i++) {
      cache.upsertSnapshot(key, WebDavLibraryCachedComic(
        id: 'book-$i',
        sortIndex: 4 - i,
        title: 'Book $i',
        author: 'Author',
        tags: ['tag-$i'],
        cover: 'cover-$i',
        snapshot: snapshot,
        remoteETag: null,
        remoteModifiedAt: null,
      ));
    }
    cache.addPageMemberships(key, {'book-1': '/root/', 'book-2': '/root/'});
    cache.addPageMemberships(key, {'book-2': '/other/', 'book-3': '/other/'});
    final grid = cache.page(
      key, page: 1, pageSize: 10, roots: ['/root/', '/other/'],
      includeSnapshot: false,
    );
    expect(grid.map((c) => c.id), ['book-3', 'book-2', 'book-1']);
    expect(grid.every((c) => c.snapshot == null), isTrue);
    expect(cache.page(key, page: 1, pageSize: 1).single.snapshot, snapshot);
    expect(cache.find(key, 'book-2')!.snapshot, snapshot);
    final engine = engineFor(FakeLibraryStore({}));
    final result = await engine.loadComicsInRoot('/root/', 1);
    expect(result.data.map((c) => c.id), ['book-2', 'book-1']);
    expect(result.data.first.cover, 'cover-2');
    expect(result.data.first.tags, ['tag-2']);
  });

  test('indexed counts exclude live-only and provisional rows after changes', () {
    final cache = WebDavLibraryCache.instance;
    const key = 'library';
    const roots = ['/books/'];
    cache.addPageMemberships(key, {'live': roots.first});
    cache.replaceRootDirectoryIndex(
      key,
      const WebDavLibraryRootIndex(
        rootPath: '/other/',
        directories: [WebDavLibraryRemoteDirectory(id: 'blank', sortIndex: 1)],
      ),
    );
    expect(cache.count(key), 0);
    expect(cache.count(key, roots: roots), 0);
    cache.upsertSnapshot(
      key,
      const WebDavLibraryCachedComic(
        id: 'live',
        sortIndex: 2,
        title: 'Ready',
        author: '',
        tags: [],
        cover: '',
        snapshot: {'formatVersion': webDavLibrarySnapshotFormatVersion},
        remoteETag: null,
        remoteModifiedAt: null,
      ),
    );
    expect(cache.count(key, roots: roots), 1);
    cache.addPageMemberships(key, {'live': '/other/'});
    expect(cache.count(key, roots: ['/books/', '/other/']), 1);
    expect(cache.count(key), 1);
    cache.invalidateSnapshots(key);
    expect(cache.count(key, roots: roots), 0);
    expect(cache.page(key, roots: roots, page: 1, pageSize: 20), isEmpty);
  });

  test('live membership dedup respects library, root and index replacement', () {
    final cache = WebDavLibraryCache.instance;
    const page = {'book': '/books/'};
    cache.addPageMemberships('a', page);
    cache.addPageMemberships('a', page);
    cache.addPageMemberships('b', page);
    expect(cache.rootOfComic('a', 'book'), '/books/');
    expect(cache.rootOfComic('b', 'book'), '/books/');
    cache.replaceRootDirectoryIndex(
      'a',
      const WebDavLibraryRootIndex(rootPath: '/books/', directories: []),
    );
    expect(cache.rootOfComic('a', 'book'), isNull);
    cache.addPageMemberships('a', page);
    expect(cache.rootOfComic('a', 'book'), '/books/');
  });

  test('same virtual path in two libraries resolves each natural cover', () async {
    FakeLibraryStore files(List<String> names) => FakeLibraryStore({
      '/root/': [
        const RemoteEntry(name: 'Book', path: '/root/Book/', isDirectory: true),
      ],
      '/root/Book/': [
        for (final name in names)
          RemoteEntry(name: name, path: '/root/Book/$name', isDirectory: false),
      ],
    });
    final a = engineFor(files(['10.jpg', '.0.png', '2.jpg', '1.txt']));
    final b = WebDavLibraryEngine(
      library: const RemoteLibrary(
        id: 'another',
        sourceKey: 'remote_library_another',
        accountId: 'fake-account',
        directories: ['/root/'],
        name: 'Another',
        autoRefresh: false,
      ),
      store: files(['cover.png', '00.jpg', 'cover.jpg']),
    );
    Future<String> cover(WebDavLibraryEngine engine) async {
      final book = (await engine.loadComicsInRoot('/root/', 1)).data.single;
      final config = await engine.create().getThumbnailLoadingConfig!(
        book.cover, book.id,
      );
      return config['url'] as String;
    }
    expect(await cover(a), 'https://fake.invalid/root/Book/2.jpg');
    expect(await cover(b), 'https://fake.invalid/root/Book/cover.jpg');
    expect(await cover(a), 'https://fake.invalid/root/Book/2.jpg');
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
