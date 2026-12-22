import 'dart:io';
import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/download_cbz.dart';
import 'package:venera/foundation/local.dart';

void main() {
  late Directory root;
  setUp(() {
    root = Directory.systemTemp.createTempSync('download-cbz-');
    App.dataPath = root.path;
    App.cachePath = '${root.path}/cache';
    LocalManager().path = root.path;
  });
  tearDown(() => root.delete(recursive: true));
  LocalComic sample({Map<String, String>? chapters}) {
    final comic = LocalComic(
      id: 'm',
      title: '标题 & <test>',
      subtitle: '',
      tags: [],
      directory: '标题',
      chapters: chapters == null ? null : ComicChapters(chapters),
      cover: 'cover.jpg',
      comicType: const ComicType(5),
      downloadedChapters: chapters?.keys.toList() ?? [],
      createdAt: DateTime.now(),
    );
    Directory(comic.baseDir).createSync();
    comic.coverFile.writeAsBytesSync([4, 3, 2]);
    for (final key in chapters?.keys ?? ['']) {
      final dir = Directory('${comic.baseDir}/$key')
        ..createSync(recursive: true);
      for (var i = 11; i >= 0; i--) {
        File('${dir.path}/$i.jpg').writeAsBytesSync([i, 0, 3]);
      }
    }
    return comic;
  }

  test(
    'single with one explicit chapter: retry, verify, clean, direct read and export',
    () async {
      final c = sample(chapters: {'a': '第一话'});
      final packed = await DownloadCbz.pack(c, {'a': 12});
      final again = await DownloadCbz.pack(c, {'a': 12});
      expect(again.chapters.first.digest, packed.chapters.first.digest);
      await packed.cleanStaging();
      expect(Directory(c.baseDir).existsSync(), isFalse);
      expect(packed.comic.coverFile.readAsBytesSync(), [4, 3, 2]);
      final bytes = File(packed.comic.baseDir).readAsBytesSync();
      final zip = ZipDecoder().decodeBytes(bytes);
      expect(zip.length, 13);
      expect(zip.first.name, '00001.jpg');
      expect(zip.last.name, 'ComicInfo.xml');
      final images = await LocalManager().getImagesForComic(
        packed.comic,
        1,
        direct: true,
      );
      for (var i = 0; i < 12; i++) {
        expect(await DownloadCbz.read(images[i]), [i, 0, 3]);
      }
      final exported = await LocalManager().getImagesForComic(packed.comic, 1);
      expect(File(exported.last.substring(7)).readAsBytesSync(), [11, 0, 3]);
    },
  );

  test('two chapters, unrelated local files survive', () async {
    final c = sample(chapters: {'a': '同名', 'b': '同名'});
    final other = File('${c.baseDir}/a/notes.txt')..writeAsStringSync('keep');
    final packed = await DownloadCbz.pack(c, {'a': 12, 'b': 12});
    await packed.cleanStaging();
    expect(c.cbzFile('a')!.path, isNot(c.cbzFile('b')!.path));
    expect(other.readAsStringSync(), 'keep');
    expect(
      await LocalManager().getImagesForComic(c, 'b', direct: true),
      hasLength(12),
    );
  });

  test('missing pages and conflicting file retain source', () async {
    final c = sample();
    await expectLater(DownloadCbz.pack(c, {'': 13}), throwsFormatException);
    final file = File('${c.baseDir}.cbz')..writeAsStringSync('keep');
    await expectLater(
      DownloadCbz.pack(c, {'': 12}),
      throwsA(isA<FileSystemException>()),
    );
    expect(file.readAsStringSync(), 'keep');
    expect(File('${c.baseDir}/0.jpg').existsSync(), isTrue);
  });
}
