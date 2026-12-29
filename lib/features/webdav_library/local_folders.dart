import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_saf/flutter_saf.dart';
import 'package:path/path.dart' as p;
import 'package:venera/features/comic_storage/comic_storage.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/network/remote_storage/remote_storage.dart';
import 'package:venera/utils/io.dart';

import 'remote_archive_comic.dart';

/// Only this device knows the granted directory. Neither the local path nor
/// a SAF grant belongs in a cloud account, synchronized setting or comic ID.
class LocalFolders {
  static final entries = ValueNotifier<List<LocalFolderStore>>(const []);
  static String get _file => p.join(App.dataPath, 'local-folders.json');

  static Future<void> restore() async {
    final file = File(_file);
    if (!await file.exists()) {
      entries.value = const [];
      return;
    }
    final paths = (jsonDecode(await file.readAsString()) as List)
        .whereType<String>();
    entries.value = List.unmodifiable(
      paths.where((s) => s.isNotEmpty).toSet().map(LocalFolderStore.new),
    );
  }

  static Future<void> _save(List<LocalFolderStore> folders) async {
    await writeStringAtomic(
      _file,
      jsonEncode(folders.map((f) => f.root).toList()),
    );
    entries.value = List.unmodifiable(folders);
  }

  static Future<LocalFolderStore> add(String directory) async {
    final path = directory.startsWith('android://')
        ? directory
        : await Directory(directory).resolveSymbolicLinks();
    final folder = LocalFolderStore(path);
    for (final current in entries.value) {
      if (current.library.id == folder.library.id) return current;
    }
    await folder.test();
    await _save([...entries.value, folder]);
    return folder;
  }

  static Future<void> remove(LocalFolderStore folder) => _save(
    entries.value.where((f) => f.library.id != folder.library.id).toList(),
  );
}

/// A read-only adapter. Lists just one level and never copies an archive to
/// open it. All chapter discovery, detail loading and thumbnail scheduling
/// stay in the same engine as a cloud folder.
class LocalFolderStore implements RemoteFileStore {
  LocalFolderStore(this.root);
  final String root;
  bool get _saf => root.startsWith('android://');
  late final String name = _saf
      ? root.split('/').last.split(':').where((s) => s.isNotEmpty).lastOrNull ??
            root
      : p.basename(root);
  late final String _id =
      'local_${sha256.convert(utf8.encode(Platform.isWindows ? root.toLowerCase() : root))}';
  late final RemoteLibrary library = RemoteLibrary(
    id: _id,
    sourceKey: 'remote_library_$_id',
    accountId: _id,
    directories: const ['/'],
    name: name,
    autoRefresh: false,
  );
  @override
  late final StorageAccount account = StorageAccount(
    id: _id,
    backend: StorageBackend.local,
    driver: 'folder',
    name: name,
    authorization: const {},
  );

  // Give loose pages at the selected root their own virtual book. The
  // reserved segment is never interpreted as an absolute filesystem path.
  String get _pages => '@local-$_id';
  String displayName(String entry) => entry == _pages ? name : entry;

  Future<String> _resolve(String path) async {
    final parts = path.split('/').where((part) => part.isNotEmpty).toList();
    if (parts.isNotEmpty && parts.first == _pages) parts.removeAt(0);
    if (parts.any(
      (value) =>
          value == '.' ||
          value == '..' ||
          value.contains('\\') ||
          value.contains('\x00') ||
          (Platform.isWindows && value.contains(':')),
    )) {
      throw const FileSystemException('Invalid library path');
    }
    if (_saf) return [root, ...parts].join('/');
    final target = p.joinAll([root, ...parts]);
    final real = await File(target).resolveSymbolicLinks();
    if (!p.equals(root, real) && !p.isWithin(root, real)) {
      throw const FileSystemException('Outside selected folder');
    }
    return real;
  }

  Future<Directory> _directory(String path) async {
    final target = await _resolve(path);
    if (!_saf) return Directory(target);
    return await AndroidDirectory.fromPath(target) ??
        (throw FileSystemException('Folder access unavailable', root));
  }

  Future<File> _file(String path) async {
    final target = await _resolve(path);
    if (!_saf) return File(target);
    return await AndroidFile.fromPath(target) ??
        (throw FileSystemException('File unavailable', path));
  }

  @override
  Future<void> test() async {
    final dir = await _directory('/');
    if (!await dir.exists()) {
      throw FileSystemException('Folder unavailable', root);
    }
  }

  @override
  Future<List<RemoteEntry>> list(String directory) async {
    final dir = await _directory(directory);
    final result = <RemoteEntry>[];
    final loose = directory == '/$_pages/';
    var hasPages = false;
    await for (final item in dir.list(followLinks: false)) {
      if (item is Link) continue;
      final title = _saf ? item.path.split('/').last : p.basename(item.path);
      if (isIgnoredComicStorageEntry(title)) continue;
      if (loose && (item is Directory || !isComicImageFileName(title))) {
        continue;
      }
      if (directory == '/' && item is File && isComicImageFileName(title)) {
        hasPages = hasPages || !isNamedComicCover(title);
        continue;
      }
      final path = '$directory$title';
      // Root archives get stat'ed by the engine on first cover/open only.
      // Chapter discovery needs sizes when it builds a multi-volume work.
      if (directory != '/' && item is File && isRemoteComicArchive(title)) {
        result.add(await _entry(item, title, path));
      } else {
        result.add(
          RemoteEntry(name: title, path: path, isDirectory: item is Directory),
        );
      }
    }
    if (hasPages && !result.any((e) => e.name == _pages)) {
      result.add(
        RemoteEntry(name: _pages, path: '/$_pages/', isDirectory: true),
      );
    }
    return result;
  }

  Future<RemoteEntry> _entry(File file, String name, String path) async {
    final info = _saf ? null : await file.stat();
    return RemoteEntry(
      name: name,
      path: path,
      isDirectory: false,
      size: info?.size ?? await file.length(),
      modifiedAt: info?.modified.millisecondsSinceEpoch,
    );
  }

  @override
  Future<RemoteEntry> stat(String path) async =>
      _entry(await _file(path), path.split('/').last, path);

  Future<Uint8List> bytes(String path) async =>
      (await _file(path)).readAsBytes();

  Future<Uint8List> range(String path, int start, int length) async {
    final reader = await (await _file(path)).open();
    try {
      await reader.setPosition(start);
      final result = await reader.read(length);
      if (result.length != length) {
        throw const FileSystemException('Short local archive read');
      }
      return result;
    } finally {
      await reader.close();
    }
  }

  @override
  Future<RemoteTextFile> readText(String path) async =>
      RemoteTextFile(content: utf8.decode(await bytes(path)));
  Never _unsupported() => throw UnsupportedError('Read-only local library');
  @override
  Future<RemoteLink> link(String path) => _unsupported();
  @override
  Future<RemoteWriteResult> writeText(
    String path,
    String content, {
    bool createOnly = false,
    String? ifMatch,
    int? ifUnmodifiedSince,
  }) => _unsupported();
  @override
  Future<void> upload(
    String localPath,
    String remotePath, {
    void Function(RemoteTransferProgress)? onProgress,
  }) => _unsupported();
  @override
  Future<void> download(
    String remotePath,
    String localPath, {
    void Function(RemoteTransferProgress)? onProgress,
  }) => _unsupported();
  @override
  Future<void> mkdir(String path) => _unsupported();
  @override
  Future<void> delete(String path) => _unsupported();
  @override
  Future<void> cancel(String taskId) async {}
  @override
  Future<void> cancelAll() async {}
}
