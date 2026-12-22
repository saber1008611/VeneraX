import 'dart:convert';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_saf/flutter_saf.dart';
import 'package:path/path.dart' as p;
import 'package:venera/features/comic_storage/remote_zip.dart';
import 'package:venera/utils/cbz.dart';
import 'package:venera/utils/io.dart';

import 'app.dart';
import 'comic_type.dart';
import 'local.dart';

String downloadHash(String value) =>
    sha256.convert(utf8.encode(value)).toString();

bool safeDownloadName(String s) =>
    s.isNotEmpty &&
    s != '.' &&
    s != '..' &&
    !s.endsWith('.') &&
    s == s.trim() &&
    !RegExp(r'[/\\:\x00-\x1f]').hasMatch(s);

String downloadName(String raw) {
  final value = raw
      .replaceAll(RegExp(r'[\x00-\x1f/\\:<>?"*|%]'), '_')
      .trim()
      .replaceAll(RegExp(r'[. ]+$'), '');
  final short = String.fromCharCodes(
    value.runes.take(50),
  ).trim().replaceAll(RegExp(r'[. ]+$'), '');
  return short.isEmpty ? 'Comic' : short;
}

Future<String> cbzDigest(File file) async {
  if (file is AndroidFile) {
    return (await sha256.bind(readFileChunked(file)).first).toString();
  }
  final path = file.path;
  return Isolate.run(
    () async => (await sha256.bind(File(path).openRead()).first).toString(),
  );
}

class PackedChapter {
  final String chapter;
  final String fileName;
  final String digest;
  final List<File> pages;
  PackedChapter(this.chapter, this.fileName, this.digest, this.pages);
}

class PackedDownload {
  final LocalComic comic;
  final List<PackedChapter> chapters;
  final LocalComic original;
  PackedDownload(this.comic, this.chapters, this.original);

  // Never recursively remove a book directory. It can contain older chapters,
  // manually supplied artwork or files from an interrupted download.
  Future<void> cleanStaging() async {
    for (final chapter in chapters) {
      final parents = chapter.pages.map((e) => p.dirname(e.path)).toSet();
      for (final page in chapter.pages) {
        await page.deleteIgnoreError();
      }
      for (final dir in parents) {
        if (dir != original.baseDir) await Directory(dir).deleteIgnoreError();
      }
    }
    if (comic.isSingleCbz) {
      if (original.cover.startsWith('cover.') &&
          safeDownloadName(original.cover)) {
        await original.coverFile.deleteIgnoreError();
      }
      await Directory(original.baseDir).deleteIgnoreError();
    }
  }
}

extension DownloadLayout on LocalComic {
  bool get isSingleCbz =>
      comicType != ComicType.local &&
      directory.endsWith('.cbz') &&
      safeDownloadName(directory);
  File get singlePreview => File(
    p.join(
      App.dataPath,
      'download_previews',
      '${downloadHash(jsonEncode([comicType.value, id, directory]))}.jpg',
    ),
  );
  File? cbzFile(String chapter) {
    if (isSingleCbz) {
      return chapters == null || downloadedChapters.contains(chapter)
          ? File(baseDir)
          : null;
    }
    if (comicType == ComicType.local || chapter.isEmpty) return null;
    final dir = Directory(baseDir);
    if (!dir.existsSync()) return null;
    final tail = DownloadCbz.suffix(chapter);
    return dir
        .listSync(followLinks: false)
        .whereType<File>()
        .where((file) => file.name.endsWith(tail))
        .firstOrNull;
  }
}

/// CBZ contains the original encoded images, sorted and zero-padded. Reading
/// uses the ZIP directory and exact file ranges, never an entire book buffer.
abstract final class DownloadCbz {
  static String suffix(String chapter) =>
      ' [${downloadHash(chapter).substring(0, 12)}].cbz';

  static Future<PackedDownload> pack(
    LocalComic comic,
    Map<String, int>? expected,
  ) async {
    if (!safeDownloadName(comic.directory) ||
        comic.comicType == ComicType.local) {
      throw const FormatException('Invalid download directory');
    }
    final root = Directory(comic.baseDir);
    if (root is! AndroidDirectory &&
        await FileSystemEntity.type(root.path, followLinks: false) !=
            FileSystemEntityType.directory) {
      throw const FileSystemException('Unsafe book directory');
    }
    final single = (comic.chapters?.length ?? 1) <= 1;
    final keys = comic.chapters == null
        ? ['']
        : comic.downloadedChapters.toSet().toList();
    if (keys.isEmpty) throw const FormatException('No downloaded chapters');
    final chapters = <PackedChapter>[];
    final cover = comic.cover;
    if (cover.isNotEmpty && !safeDownloadName(cover)) {
      throw const FormatException('Invalid cover');
    }
    final singleName = '${comic.directory}.cbz';
    final ids = comic.chapters?.ids.toList() ?? const <String>[];
    final orders = {for (var i = 0; i < ids.length; i++) ids[i]: i + 1};
    final existing = <String, String>{};
    if (!single) {
      await for (final item in root.list(followLinks: false)) {
        final length = suffix('').length;
        if (item is File &&
            item.name.endsWith('].cbz') &&
            item.name.length > length) {
          existing[item.name.substring(item.name.length - length)] = item.path;
        }
      }
    }
    final folders = <String>{};
    for (final id in ids) {
      if (!folders.add(
        LocalManager.getChapterDirectoryName(id).toLowerCase(),
      )) {
        throw const FormatException('Ambiguous chapter directory');
      }
    }
    for (final chapter in keys) {
      final sub = LocalManager.getChapterDirectoryName(chapter);
      if (comic.chapters != null &&
          (!safeDownloadName(sub) || !orders.containsKey(chapter))) {
        throw const FormatException('Ambiguous chapter directory');
      }
      final folder = chapter.isEmpty ? root : Directory(p.join(root.path, sub));
      if (folder is! AndroidDirectory &&
          await FileSystemEntity.type(folder.path, followLinks: false) !=
              FileSystemEntityType.directory) {
        throw const FileSystemException('Unsafe chapter directory');
      }
      final pages = <File>[];
      await for (final entry in folder.list(
        followLinks: false,
        recursive: expected == null,
      )) {
        if (entry is! File ||
            !CBZ.isImageName(entry.name) ||
            entry.name.startsWith('cover.')) {
          continue;
        }
        if (expected != null &&
            !RegExp(r'^\d+\.[a-zA-Z0-9]+$').hasMatch(entry.name)) {
          continue;
        }
        pages.add(entry);
      }
      pages.sort((a, b) => CBZ.naturalCompare(a.path, b.path));
      if (pages.isEmpty ||
          expected != null &&
              (expected[chapter] != pages.length ||
                  pages.asMap().entries.any(
                    (e) => int.tryParse(e.value.basenameWithoutExt) != e.key,
                  ))) {
        throw const FormatException('Incomplete downloaded pages');
      }
      final order = orders[chapter] ?? 1;
      final title = comic.chapters?[chapter] ?? comic.title;
      final name = single
          ? singleName
          : '${order.toString().padLeft(4, '0')} - ${downloadName(title)}${suffix(chapter)}';
      final output = File(p.join(single ? root.parent.path : root.path, name));
      final xml =
          '<ComicInfo><Series>${const HtmlEscape().convert(comic.title)}</Series>'
          '<Title>${const HtmlEscape().convert(title)}</Title><Number>$order</Number>'
          '<PageCount>${pages.length}</PageCount></ComicInfo>';
      final prior = existing[suffix(chapter)];
      if (prior != null && !p.equals(prior, output.path)) {
        throw const FileSystemException('Chapter already exists');
      }
      final digest = await _write(output, pages, xml);
      chapters.add(PackedChapter(chapter, name, digest, pages));
    }
    final previous = LocalManager().isInitialized
        ? LocalManager().find(comic.id, comic.comicType)
        : null;
    final stored = LocalComic(
      id: comic.id,
      title: comic.title,
      subtitle: comic.subtitle,
      tags: comic.tags,
      directory: single ? singleName : comic.directory,
      chapters: comic.chapters,
      cover: single ? 'cover.jpg' : cover,
      comicType: comic.comicType,
      downloadedChapters: comic.downloadedChapters,
      createdAt: previous?.createdAt ?? comic.createdAt,
      description: comic.description,
    );
    if (!single) return PackedDownload(stored, chapters, comic);
    final preview = stored.singlePreview;
    await preview.parent.create(recursive: true);
    final source = cover.isNotEmpty && await comic.coverFile.exists()
        ? comic.coverFile
        : chapters.first.pages.first;
    await source.copyMem(preview.path);
    return PackedDownload(stored, chapters, comic);
  }

  static Future<String> _write(
    File output,
    List<File> pages,
    String xml,
  ) async {
    final saf = output is AndroidFile;
    await Directory(App.cachePath).create(recursive: true);
    final work = await (saf ? Directory(App.cachePath) : output.parent)
        .createTemp('cbz-');
    final staged = File(p.join(work.path, 'archive.part'));
    final paths = <String>[];
    try {
      for (final page in pages) {
        if (saf) {
          final copy = p.join(work.path, '${paths.length}.${page.extension}');
          await page.copyMem(copy);
          paths.add(copy);
        } else {
          paths.add(page.path);
        }
      }
      final digest = await encodeVerified(paths, staged.path, xml);
      // A restart after publishing but before committing to SQLite can reuse
      // an identical CBZ. Never overwrite a different existing local file.
      if (await output.exists()) {
        if (await cbzDigest(output) == digest) return digest;
        throw const FileSystemException('CBZ already exists');
      }
      if (!saf) {
        await staged.rename(output.path);
        return digest;
      }
      final partPath =
          '${output.path}.${DateTime.now().microsecondsSinceEpoch}.part';
      final part = File(partPath);
      try {
        await part.create();
        final handle = await part.open(mode: FileMode.write);
        try {
          await for (final bytes in readFileChunked(
            staged,
            expectedLength: await staged.length(),
          )) {
            await handle.writeFrom(bytes);
          }
          await handle.flush();
        } finally {
          await handle.close();
        }
        if (await cbzDigest(part) != digest ||
            await File(output.path).exists()) {
          throw const FileSystemException('Unable to verify CBZ');
        }
        await part.rename(output.path);
        if (await cbzDigest(File(output.path)) != digest) {
          throw const FileSystemException('Incomplete CBZ');
        }
        return digest;
      } finally {
        await File(partPath).deleteIgnoreError();
      }
    } finally {
      await work.deleteIgnoreError(recursive: true);
    }
  }

  static Future<String> encodeVerified(
    List<String> paths,
    String out,
    String xml, {
    String? metadata,
    String? cover,
  }) => Isolate.run(() async {
    final inputs = [...paths, ?cover];
    final zip = ZipFileEncoder()..create(out, level: ZipFileEncoder.store);
    try {
      for (var i = 0; i < inputs.length; i++) {
        final page = File(inputs[i]);
        if (await page.length() == 0) {
          throw const FormatException('Empty comic page');
        }
        final stream = InputFileStream(page.path);
        try {
          final entry =
              ArchiveFile.stream(
                  i == paths.length
                      ? 'cover${p.extension(page.path)}'
                      : '${(i + 1).toString().padLeft(5, '0')}${p.extension(page.path)}',
                  stream,
                )
                ..lastModTime = 315532800
                ..compression = CompressionType.none;
          zip.addArchiveFile(entry);
        } finally {
          await stream.close();
        }
      }
      final info = ArchiveFile.string('ComicInfo.xml', xml)
        ..lastModTime = 315532800;
      zip.addArchiveFile(info);
      if (metadata != null) {
        zip.addArchiveFile(ArchiveFile.string('metadata.json', metadata));
      }
    } finally {
      await zip.close();
    }
    final stream = InputFileStream(out);
    try {
      final archive = ZipDecoder().decodeStream(stream, verify: true);
      if (archive.length != inputs.length + (metadata == null ? 1 : 2)) {
        throw const FormatException('Incomplete CBZ');
      }
      for (var i = 0; i < inputs.length; i++) {
        final entry = archive[i];
        final digest = sha256.convert(entry.content);
        entry.clear();
        if (digest != await sha256.bind(File(inputs[i]).openRead()).first) {
          throw const FormatException('CBZ page verification failed');
        }
      }
    } finally {
      await stream.close();
    }
    return (await sha256.bind(File(out).openRead()).first).toString();
  });

  // Track routes individually so reading a different book does not block
  // cleanup, while an open reader can always request its next local page.
  static final readers = <Object, (String, ComicType) Function()>{};
  static bool inUse(LocalComic comic) =>
      readers.values.any((read) => read() == (comic.id, comic.comicType));

  static const prefix = 'venera-cbz:';
  static final _books = <String, (File, RemoteZipIndex)>{};
  static Future<Uint8List> _range(File f, int at, int count) async {
    final io = await f.open();
    try {
      await io.setPosition(at);
      return await io.read(count);
    } finally {
      await io.close();
    }
  }

  static Future<List<String>> pages(File file, {required bool direct}) async {
    final size = await file.length();
    final stamp = file is AndroidFile
        ? downloadHash(
            base64Encode(
              await _range(
                file,
                size > 256 ? size - 256 : 0,
                size > 256 ? 256 : size,
              ),
            ),
          )
        : (await file.lastModified()).millisecondsSinceEpoch;
    final key = downloadHash(jsonEncode([file.path, size, stamp]));
    final index =
        _books.remove(key)?.$2 ??
        await RemoteZipIndex.read(
          fileSize: size,
          read: (at, len) => _range(file, at, len),
        );
    _books[key] = (file, index);
    while (_books.length > 128) {
      _books.remove(_books.keys.first);
    }
    final result = <String>[];
    for (final page in index.entries.where((e) => CBZ.isImageName(e.name))) {
      if (!safeDownloadName(page.name)) {
        throw const FormatException('Invalid CBZ page');
      }
      final token = '$prefix$key/${page.name}';
      if (direct) {
        result.add(token);
        continue;
      }
      // Legacy export APIs require paths. Only materialize for those callers.
      final dest = File(p.join(App.cachePath, 'cbz-pages', key, page.name));
      if (!await dest.exists() ||
          await dest.length() != page.uncompressedSize) {
        await dest.parent.create(recursive: true);
        await dest.writeAsBytes(await read(token));
      }
      result.add('file://${dest.path}');
    }
    if (result.isEmpty) throw const FormatException('No comic pages');
    return result;
  }

  static Future<Uint8List> read(String token) async {
    final parts = token.substring(prefix.length).split('/');
    final book = _books[parts.first];
    if (book == null || parts.length != 2) {
      throw const FormatException('Unknown local chapter');
    }
    final entry = book.$2.entryNamed(parts.last);
    if (entry == null || !CBZ.isImageName(entry.name)) {
      throw const FormatException('Unknown local page');
    }
    return book.$2.readEntry(entry, (at, len) => _range(book.$1, at, len));
  }
}
