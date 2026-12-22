import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/features/comic_storage/remote_pdf.dart';
import 'package:venera/features/comic_storage/remote_zip.dart';
import 'package:venera/features/webdav_library/remote_archive_comic.dart';
import 'package:venera/network/remote_storage/remote_range_cache.dart';

import 'fixtures/pdf_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'archive readers share immutable ranges and isolate writable clients',
    () async {
      final cache = RemoteRangeCache();
      final block = Uint8List.fromList([10, 11, 12, 13, 14]);
      var requests = 0;
      Future<Uint8List> read(int at, int size, {bool readOnly = true}) =>
          cache.read(
            'sample',
            at,
            size,
            readOnly: readOnly,
            load: (_, _) async {
              requests++;
              return block;
            },
          );

      final pending = read(30, 5);
      final middle = await read(31, 2);
      final full = await pending;
      expect(middle, [11, 12]);
      expect(middle.buffer.lengthInBytes, 5);
      expect(() => middle[0] = 0, throwsUnsupportedError);
      expect(() => full.buffer.asUint8List()[1] = 0, throwsUnsupportedError);
      final writable = await read(31, 2, readOnly: false);
      writable[0] = 0;
      final hit = await read(31, 2);
      expect(hit, [11, 12]);
      expect(() => hit[0] = 0, throwsUnsupportedError);
      expect(requests, 1);
    },
  );

  for (final ext in ['mobi', 'azw', 'azw3', 'prc']) {
    test(
      '$ext joins only consecutive small records and shares the read',
      () async {
        final archive = RemoteArchiveComic(
          path: 'sample.$ext',
          size: 1024 * 1024,
          mobiPages: const [
            '100:200',
            '300:100',
            '400:50',
            '450:20',
            '600:600000',
          ],
        );
        expect(archive.isMobi, isTrue);
        final cache = RemoteRangeCache();
        var reads = 0;
        final records = [(100, 200), (300, 100), (400, 50)];
        await Future.wait(
          records.map((record) async {
            final w = archive.mobiWindow(record);
            expect(w, (100, 350));
            final data = await cache.read(
              'test',
              w.$1,
              w.$2,
              load: (_, _) async {
                reads++;
                return Uint8List.fromList(List.generate(w.$2, (i) => w.$1 + i));
              },
            );
            expect(data[record.$1 - w.$1], record.$1 % 256);
          }),
        );
        expect(reads, 1);
        expect(archive.mobiWindow((450, 20)), (450, 20));
        expect(archive.mobiWindow((600, 600000)), (600, 600000));
      },
    );
  }

  test('ZIP/CBZ/EPUB read large image in one range including header', () async {
    final random = Random(4);
    final image = Uint8List.fromList(
      List.generate(2400000, (_) => random.nextInt(256)),
    );
    final zip = ZipEncoder().encodeBytes(
      Archive()
        ..addFile(ArchiveFile.bytes('1.jpg', image))
        ..addFile(ArchiveFile.bytes('2.jpg', image)),
    );
    final reads = <(int, int)>[];
    Future<Uint8List> read(int at, int length) async {
      reads.add((at, length));
      return Uint8List.sublistView(zip, at, at + length).asUnmodifiableView();
    }

    final index = await RemoteZipIndex.read(fileSize: zip.length, read: read);
    final entry = index.entryNamed('1.jpg')!;
    reads.clear();
    final data = await index.readEntry(entry, read);
    expect(reads, [(0, entry.compressedSize + 30 + 4096)]);
    expect(data.length, image.length);
    expect(getCrc32(data), getCrc32(image));
  });

  test(
    'PDF page can wait for an uncached content stream during LoadPage',
    () async {
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => Directory.systemTemp.path,
      );
      addTearDown(() async {
        await RemotePdfReader.releaseSessions();
        messenger.setMockMethodCallHandler(channel, null);
      });
      final source = ascii.decode(pdfFixture(pageCount: 1));
      final content = source.indexOf('4 0 obj');
      final xref = source.indexOf('xref\n');
      const gap = 2 * 1024 * 1024;
      final file = ascii.encode(
        source.substring(0, content) +
            ' ' * gap +
            source.substring(content, xref) +
            ' ' * gap +
            source
                .substring(xref)
                .replaceFirst(
                  '$content'.padLeft(10, '0'),
                  '${content + gap}'.padLeft(10, '0'),
                )
                .replaceFirst(
                  'startxref\n$xref',
                  'startxref\n${xref + gap * 2}',
                ),
      );
      var requestedContent = false;
      Future<Uint8List> read(int offset, int length) async {
        await Future<void>.delayed(const Duration(milliseconds: 2));
        if (offset <= content + gap && offset + length > content + gap) {
          requestedContent = true;
        }
        return Uint8List.sublistView(file, offset, offset + length);
      }

      await RemotePdfReader.inspect(
        size: file.length,
        read: read,
        sourceName: 'sparse.pdf',
      );
      expect(requestedContent, isFalse);
      final jpeg = await RemotePdfReader.renderPage(
        size: file.length,
        read: read,
        sourceName: 'sparse.pdf',
        pageNumber: 1,
      );
      expect(requestedContent, isTrue);
      expect(jpeg.take(2), [0xff, 0xd8]);
    },
    skip:
        !Platform.isWindows ||
        !(Platform.environment['PATH'] ?? '')
            .split(';')
            .any((dir) => File('$dir/pdfium.dll').existsSync()),
  );

  test(
    'incremental PDF reads sparse xrefs within the streaming budget',
    () async {
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => Directory.systemTemp.path,
      );
      addTearDown(() async {
        await RemotePdfReader.releaseSessions();
        messenger.setMockMethodCallHandler(channel, null);
      });
      const gap = 512 * 1024;
      final original = ascii.decode(pdfFixture(pageCount: 1));
      final pieces = <int, List<int>>{0: ascii.encode(original)};
      var previous = original.indexOf('xref\n');
      for (var i = 1; i <= 200; i++) {
        final offset = gap * i + 512;
        pieces[offset] = ascii.encode(
          'xref\ntrailer\n<</Size 5 /Root 1 0 R /Prev $previous>>\n'
          'startxref\n$offset\n%%EOF\n',
        );
        previous = offset;
      }
      final size = previous + pieces[previous]!.length;
      var bytes = 0;
      Future<Uint8List> read(int offset, int length) async {
        bytes += length;
        final output = Uint8List(length);
        for (final entry in pieces.entries) {
          final start = max(offset, entry.key);
          final end = min(offset + length, entry.key + entry.value.length);
          if (end > start) {
            output.setRange(
              start - offset,
              end - offset,
              entry.value,
              start - entry.key,
            );
          }
        }
        return output;
      }

      final index = await RemotePdfReader.inspect(
        size: size,
        read: read,
        sourceName: 'incremental.pdf',
      );
      expect(index.pageCount, 1);
      expect(bytes, lessThan(5 * 1024 * 1024));
      final jpeg = await RemotePdfReader.renderPage(
        size: size,
        read: read,
        sourceName: 'incremental.pdf',
        pageNumber: 1,
      );
      expect(jpeg.take(2), [0xff, 0xd8]);
    },
    skip:
        !Platform.isWindows ||
        !(Platform.environment['PATH'] ?? '')
            .split(';')
            .any((dir) => File('$dir/pdfium.dll').existsSync()),
  );

  test(
    'large non-linearized PDF reuses ranges across page turns',
    () async {
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => Directory.systemTemp.path,
      );
      addTearDown(() async {
        await RemotePdfReader.releaseSessions();
        messenger.setMockMethodCallHandler(channel, null);
      });
      // A sparse virtual file. The 70 MiB gap has no page data.
      final source = ascii.decode(pdfFixture(pageCount: 2));
      final xref = source.indexOf('xref\n');
      const gap = 70 * 1024 * 1024;
      final start = ascii.encode(source.substring(0, xref));
      final end = ascii.encode(
        source
            .substring(xref)
            .replaceFirst('startxref\n$xref', 'startxref\n${xref + gap}'),
      );
      final size = start.length + gap + end.length;
      var total = 0;
      Future<Uint8List> read(int at, int length) async {
        total += length;
        expect(total, lessThan(2 * 1024 * 1024));
        final result = Uint8List(length);
        if (at < start.length) {
          result.setRange(0, min(length, start.length - at), start, at);
        }
        final tail = size - end.length;
        if (at + length > tail) {
          result.setRange(max(0, tail - at), length, end, max(0, at - tail));
        }
        return result;
      }

      final index = await RemotePdfReader.inspect(
        size: size,
        read: read,
        sourceName: 'test.pdf',
      );
      expect(index.pageCount, 2);
      final first = total;
      for (final number in [1, 2, 1]) {
        final jpeg = await RemotePdfReader.renderPage(
          size: size,
          read: read,
          sourceName: 'test.pdf',
          pageNumber: number,
        );
        expect(jpeg.take(2), [0xff, 0xd8]);
      }
      expect(total, first);
    },
    skip:
        !Platform.isWindows ||
        !(Platform.environment['PATH'] ?? '')
            .split(';')
            .any((dir) => File('$dir/pdfium.dll').existsSync()),
  );
}
