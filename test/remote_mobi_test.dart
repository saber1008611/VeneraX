import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/features/comic_storage/remote_mobi.dart';
import 'package:venera/features/comic_storage/remote_zip.dart';

/// Builds a minimal PalmDB/MOBI file: record 0 header, two JPEG records and a
/// trailing FLIS resource record.
Uint8List buildMobi({String title = 'Test Book', String author = 'Tester'}) {
  final titleBytes = utf8.encode(title);
  final authorBytes = utf8.encode(author);
  const record0Length = 400;
  final record0 = Uint8List(record0Length);
  record0[0] = 0;
  record0[1] = 1; // PalmDOC compression
  record0[12] = 0; // not encrypted
  record0.setRange(16, 20, ascii.encode('MOBI'));
  _u32(record0, 20, 116); // MOBI header length -> EXTH at 16 + 116
  record0.setRange(60, 64, ascii.encode('BOOK'));
  _u32(record0, 84, 200); // full name offset in record 0
  _u32(record0, 88, titleBytes.length);
  record0.setRange(200, 200 + titleBytes.length, titleBytes);
  _u32(record0, 108, 1); // first image record index
  final exth = 132;
  record0.setRange(exth, exth + 4, ascii.encode('EXTH'));
  _u32(record0, exth + 4, 12 + 8 + authorBytes.length + 12);
  _u32(record0, exth + 8, 2);
  var at = exth + 12;
  _u32(record0, at, 100);
  _u32(record0, at + 4, 8 + authorBytes.length);
  record0.setRange(at + 8, at + 8 + authorBytes.length, authorBytes);
  at += 8 + authorBytes.length;
  _u32(record0, at, 201);
  _u32(record0, at + 4, 12);
  _u32(record0, at + 8, 1); // cover is the second image record

  final images = <Uint8List>[
    _jpeg(200),
    _jpeg(300),
  ];
  final records = <Uint8List>[
    record0,
    ...images,
    Uint8List.fromList([...ascii.encode('FLIS'), ...List.filled(32, 0)]),
  ];
  final headerLength = 78 + records.length * 8;
  final total =
      headerLength + records.fold<int>(0, (sum, record) => sum + record.length);
  final file = Uint8List(total);
  file.setRange(60, 64, ascii.encode('BOOK'));
  file.setRange(64, 68, ascii.encode('MOBI'));
  file[76] = (records.length >> 8) & 0xff;
  file[77] = records.length & 0xff;
  var offset = headerLength;
  for (var i = 0; i < records.length; i++) {
    _u32(file, 78 + i * 8, offset);
    file.setRange(offset, offset + records[i].length, records[i]);
    offset += records[i].length;
  }
  return file;
}

Uint8List _jpeg(int length) {
  final bytes = Uint8List(length);
  bytes[0] = 0xff;
  bytes[1] = 0xd8;
  bytes[2] = 0xff;
  return bytes;
}

void _u32(Uint8List bytes, int offset, int value) {
  bytes[offset] = (value >> 24) & 0xff;
  bytes[offset + 1] = (value >> 16) & 0xff;
  bytes[offset + 2] = (value >> 8) & 0xff;
  bytes[offset + 3] = value & 0xff;
}

ZipRangeRead readerFor(Uint8List file, {List<(int, int)>? calls}) =>
    (offset, length) async {
      calls?.add((offset, length));
      return Uint8List.sublistView(
        file,
        offset,
        (offset + length).clamp(0, file.length),
      );
    };

void main() {
  test('MOBI index reads the record table without the whole file', () async {
    final file = buildMobi();
    final calls = <(int, int)>[];
    final index = await RemoteMobiIndex.read(
      size: file.length,
      read: readerFor(file, calls: calls),
    );
    expect(index.pages, hasLength(2));
    expect(index.pages.first, '510:200');
    expect(index.pages.last, '710:300');
    expect(index.coverEntry, '710:300');
    expect(index.metadata.title, 'Test Book');
    expect(index.metadata.author, 'Tester');
    // Header, record table, record 0 plus the head and tail probes: the image
    // records themselves are never fetched.
    expect(calls, hasLength(5));
    expect(calls.map((call) => call.$1), isNot(contains(710)));
  });

  test('MOBI page keys round-trip to byte ranges', () {
    expect(RemoteMobiIndex.parsePage('1234:567'), (1234, 567));
    expect(RemoteMobiIndex.parsePage('0:10'), (0, 10));
    expect(RemoteMobiIndex.parsePage('bad'), isNull);
    expect(RemoteMobiIndex.parsePage('-1:10'), isNull);
    expect(RemoteMobiIndex.parsePage('1:0'), isNull);
  });

  test('Encrypted MOBI files are rejected', () async {
    final file = buildMobi();
    file[78 + 4 * 8 + 13] = 2; // encryption = 2 (DRM)
    expect(
      () => RemoteMobiIndex.read(size: file.length, read: readerFor(file)),
      throwsA(
        predicate(
          (error) =>
              error is FormatException &&
              error.message == 'Encrypted MOBI files are not supported',
        ),
      ),
    );
  });

  test('Files without a Kindle header are rejected', () async {
    final file = Uint8List(200);
    expect(
      () => RemoteMobiIndex.read(size: file.length, read: readerFor(file)),
      throwsA(isA<FormatException>()),
    );
  });
}
