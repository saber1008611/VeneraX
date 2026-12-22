import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_saf/flutter_saf.dart';
import 'package:path/path.dart' as p;
import 'package:venera/network/download_webdav.dart';
import 'package:venera/utils/cbz.dart';
import 'package:venera/utils/io.dart';
import 'package:venera/utils/pdf.dart';

import 'app.dart';
import 'download_cbz.dart';
import 'download_uploads.dart';
import 'local.dart';

enum WebDavFormat { cbz, pdf }

/// One explicitly confirmed batch. It never changes the user's auto-upload
/// preferences and cannot follow a configuration change to a different server.
class LocalWebDavExport {
  LocalWebDavExport(this.uploads, this.destination, this.format);
  final DownloadUploads uploads;
  final String destination;
  final WebDavFormat format;
  bool _cancelled = false;
  DownloadWebDav? _client;

  bool get allowed =>
      !_cancelled && !uploads.blocked && destination == uploads.destinationKey;

  void cancel() {
    _cancelled = true;
    _client?.abort();
  }

  static const _changed = UploadError('Local files changed or unavailable');

  void _check(LocalComic book, String root) {
    if (!allowed) throw const UploadError('Upload stopped');
    final manager = LocalManager();
    final current = manager.find(book.id, book.comicType);
    if (current == null ||
        manager.path != root ||
        root.isEmpty ||
        !safeDownloadName(book.directory) ||
        current.directory != book.directory ||
        current.createdAt.millisecondsSinceEpoch !=
            book.createdAt.millisecondsSinceEpoch ||
        current.title != book.title ||
        current.cover != book.cover ||
        !listEquals(current.downloadedChapters, book.downloadedChapters) ||
        jsonEncode(current.chapters) != jsonEncode(book.chapters)) {
      throw _changed;
    }
    if (DownloadCbz.inUse(book) ||
        manager.isDownloading(book.id, book.comicType) ||
        uploads.jobs.any(
          (job) =>
              job.record['id'] == book.id &&
              job.record['type'] == book.comicType.value,
        )) {
      throw const UploadError('Comic in use or queued for upload');
    }
  }

  // Only files actually represented by the export are candidates for removal.
  // Refuse external imports, symlinks and unsafe chapter paths.
  Future<void> _validate(File file, String root) async {
    if (!p.isWithin(root, file.path) || await file.length() <= 0) {
      throw _changed;
    }
    if (file is AndroidFile) return;
    final realRoot = await Directory(root).resolveSymbolicLinks();
    final expected = p.join(realRoot, p.relative(file.path, from: root));
    if (!p.equals(await file.resolveSymbolicLinks(), expected) ||
        await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file) {
      throw _changed;
    }
  }

  Future<List<List<File>>> _sources(
    LocalComic book,
    List<String> chapters,
    String root,
  ) async {
    final groups = <List<File>>[];
    for (final id in chapters) {
      if (book.hasChapters &&
          !safeDownloadName(LocalManager.getChapterDirectoryName(id))) {
        throw _changed;
      }
      final archive = book.cbzFile(id);
      final files = archive == null
          ? (await LocalManager().getImagesForComic(book, id)).map((path) {
              final page = File(path.replaceFirst('file://', ''));
              if (!CBZ.isImageName(page.name)) throw _changed;
              return page;
            }).toList()
          : [archive];
      if (files.isEmpty) throw _changed;
      for (final file in files) {
        await _validate(file, root);
      }
      groups.add(files);
    }
    return groups;
  }

  Future<void> move(
    LocalComic book, {
    void Function(double, bool)? progress,
  }) async {
    final manager = LocalManager();
    final root = manager.path;
    _check(book, root);
    final ids = book.hasChapters
        ? book.chapters!.ids.where(book.downloadedChapters.contains).toList()
        : [''];
    if (ids.isEmpty ||
        book.hasChapters && ids.length != book.downloadedChapters.length) {
      throw _changed;
    }
    final sources = await _sources(book, ids, root);
    final hashes = <String, String>{};
    final pages = <String>[];
    final chapters = <ComicChapter>[];
    await Directory(App.cachePath).create(recursive: true);
    final temp = await Directory(App.cachePath).createTemp('webdav-export-');
    try {
      for (var i = 0; i < ids.length; i++) {
        final start = pages.length + 1;
        for (final file in sources[i]) {
          if (!allowed) throw const UploadError('Upload stopped');
          if (hashes.containsKey(file.path)) throw _changed;
          hashes[file.path] = await cbzDigest(file);
          if (file.name.endsWith('.cbz')) {
            if (book.isSingleCbz && format == WebDavFormat.cbz) continue;
            for (final token in await DownloadCbz.pages(file, direct: true)) {
              if (!allowed) throw const UploadError('Upload stopped');
              final page = File(
                p.join(temp.path, '${pages.length}${p.extension(token)}'),
              );
              final bytes = await DownloadCbz.read(token);
              if (bytes.isEmpty) throw _changed;
              await page.writeAsBytes(bytes);
              pages.add(page.path);
            }
          } else if (file is AndroidFile) {
            final copy = File(
              p.join(temp.path, '${pages.length}${p.extension(file.path)}'),
            );
            await copyFileStreaming(file, copy);
            if (await cbzDigest(copy) != hashes[file.path]) throw _changed;
            pages.add(copy.path);
          } else {
            pages.add(file.path);
          }
        }
        if (book.hasChapters) {
          chapters.add(
            ComicChapter(
              title: book.chapters![ids[i]]!,
              start: start,
              end: pages.length,
            ),
          );
        }
      }
      String? cover;
      if (!book.isSingleCbz &&
          book.cover.startsWith('cover.') &&
          safeDownloadName(book.cover) &&
          CBZ.isImageName(book.cover) &&
          await book.coverFile.exists()) {
        final file = book.coverFile;
        await _validate(file, root);
        if (hashes.containsKey(file.path)) throw _changed;
        hashes[file.path] = await cbzDigest(file);
        cover = file.path;
        if (file is AndroidFile) {
          final copy = File(p.join(temp.path, book.cover));
          await copyFileStreaming(file, copy);
          if (await cbzDigest(copy) != hashes[file.path]) throw _changed;
          cover = copy.path;
        }
      }
      final name = '${downloadName(book.title)}.${format.name}';
      final original = book.isSingleCbz && format == WebDavFormat.cbz;
      final output = original
          ? File(book.baseDir)
          : File(p.join(temp.path, 'comic.${format.name}'));
      final String digest;
      if (original) {
        digest = hashes[output.path]!;
      } else if (format == WebDavFormat.pdf) {
        await createPdfFromComicIsolate(
          book,
          output.path,
          preparedPages: [?cover, ...pages],
        );
        digest = await cbzDigest(output);
      } else {
        final meta = ComicMetaData(
          title: book.title,
          author: book.subtitle,
          tags: book.tags,
          description: book.description,
          chapters: book.hasChapters ? chapters : null,
        );
        digest = await DownloadCbz.encodeVerified(
          pages,
          output.path,
          CBZ.buildComicInfoXml(meta),
          metadata: jsonEncode(meta),
          cover: cover,
        );
      }
      _check(book, root);
      final client = _client = uploads.clientFor(destination);
      await client.create(
        file: output,
        digest: digest,
        directory: uploads.directory,
        name: name,
        verify: true,
        allowed: () => allowed,
        progress: progress,
      );

      _check(book, root);
      final current = await _sources(book, ids, root);
      if (!listEquals([
        ...current.expand((e) => e).map((f) => f.path),
        if (cover != null) book.coverFile.path,
      ], hashes.keys.toList())) {
        throw _changed;
      }
      for (final entry in hashes.entries) {
        final file = File(entry.key);
        await _validate(file, root);
        if (await cbzDigest(file) != entry.value) throw _changed;
      }
      _check(book, root);
      final folders = <String>{};
      for (final path in hashes.keys) {
        final file = File(path);
        await file.delete();
        folders.add(file.parent.path);
      }
      if (book.isSingleCbz) {
        await book.singlePreview.deleteIgnoreError();
      } else {
        for (final path in {...folders, book.baseDir}) {
          // Never recursively remove a comic directory or user artwork.
          if (Directory(path) is! AndroidDirectory) {
            await Directory(path).deleteIgnoreError();
          }
        }
      }
      manager.deleteComic(book, false);
    } finally {
      _client = null;
      await temp.deleteIgnoreError(recursive: true);
    }
  }
}
