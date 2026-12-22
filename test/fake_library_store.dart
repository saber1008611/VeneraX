import 'package:venera/network/remote_storage/remote_storage.dart';

class FakeLibraryStore extends RemoteFileStore {
  FakeLibraryStore(this.files);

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
  Future<void> cancelAll() async {}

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
