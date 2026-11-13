import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'archive_metadata.dart';
import 'comic_file_rules.dart';
import 'remote_zip.dart';

/// Image pages of a MOBI/AZW3 book, indexed without downloading the book.
///
/// Kindle formats are PalmDB containers: a record table at the head of the file
/// points at every record, and the package header in record 0 points at the
/// first image record. Reading a page only fetches that one record, so a cloud
/// drive book opens after two small range reads.
class RemoteMobiIndex {
  RemoteMobiIndex._(this.metadata, List<String> pages, this.coverEntry)
    : pages = List.unmodifiable(pages);

  final ComicMetaData metadata;

  /// Page keys of the form `<offset>:<length>`, in reading order.
  final List<String> pages;
  final String coverEntry;

  static Future<RemoteMobiIndex> read({
    required int size,
    required ZipRangeRead read,
    String fallbackTitle = 'MOBI',
  }) async {
    if (size < 78) {
      throw const FormatException('MOBI file is too small');
    }
    final header = await read(0, 78);
    // The PalmDB header names the database type at offset 60.
    if (!_asLatin1(header, 60, 4).startsWith('BOOK')) {
      throw const FormatException('MOBI file is not a Kindle book');
    }
    final recordCount = _uint16(header, 76);
    if (recordCount < 2) {
      throw const FormatException('MOBI record table is missing');
    }
    final tableLength = recordCount * 8;
    if (tableLength > 1024 * 1024 || 78 + tableLength > size) {
      throw const FormatException('MOBI record table is invalid');
    }
    final table = await read(78, tableLength);
    final offsets = <int>[];
    for (var i = 0; i < recordCount; i++) {
      final offset = _uint32(table, i * 8);
      if (offset >= size || (offsets.isNotEmpty && offset <= offsets.last)) {
        throw const FormatException('MOBI record table is invalid');
      }
      offsets.add(offset);
    }
    int recordEnd(int index) => index + 1 < offsets.length
        ? offsets[index + 1]
        : size;
    int recordLength(int index) => recordEnd(index) - offsets[index];

    final first = await read(
      offsets[0],
      math.min(recordLength(0), 64 * 1024),
    );
    if (first.length < 16) {
      throw const FormatException('MOBI record 0 is truncated');
    }
    final encryption = _uint16(first, 12);
    if (encryption == 1 || encryption == 2) {
      throw const FormatException('Encrypted MOBI files are not supported');
    }
    final title = _title(first)?.trim();
    final author = _author(first);
    final firstImage = _uint32(first, 108);
    if (firstImage < 1 || firstImage >= recordCount) {
      throw const FormatException('MOBI book contains no image records');
    }
    // Kindle books put fonts and other resources around the images: the image
    // run and the resource records inside it are found from the head and the
    // tail of the file, in two range reads.
    final bounds = await _imageBounds(
      offsets: offsets,
      imageStart: firstImage,
      size: size,
      read: read,
    );
    if (bounds == null) {
      throw const FormatException('MOBI book contains no image records');
    }
    final imageStart = bounds.first;
    final imageEnd = bounds.last;
    final pages = <String>[
      for (var index = imageStart; index <= imageEnd; index++)
        if (!bounds.resources.contains(index))
          '${offsets[index]}:${recordLength(index)}',
    ];
    final coverOffset = _coverOffset(first);
    final preferred = coverOffset == null || coverOffset < 0
        ? imageStart
        : firstImage + coverOffset;
    final cover = preferred <= imageEnd && !bounds.resources.contains(preferred)
        ? preferred
        : imageStart;
    final resolvedTitle = title?.isNotEmpty == true
        ? title!
        : fallbackTitle.trim().isEmpty
        ? comicFileStem(fallbackTitle).isEmpty
              ? 'MOBI'
              : comicFileStem(fallbackTitle)
        : fallbackTitle;
    return RemoteMobiIndex._(
      ComicMetaData(
        title: resolvedTitle,
        author: author ?? '',
        tags: const [],
      ),
      pages,
      '${offsets[cover]}:${recordLength(cover)}',
    );
  }

  /// Splits a page key back into the byte range to fetch.
  static (int offset, int length)? parsePage(String page) {
    final separator = page.indexOf(':');
    if (separator <= 0) return null;
    final offset = int.tryParse(page.substring(0, separator));
    final length = int.tryParse(page.substring(separator + 1));
    if (offset == null || length == null || offset < 0 || length <= 0) {
      return null;
    }
    return (offset, length);
  }

  /// Locates the run of image records. Kindle books place font records before
  /// the images and structural records (FLIS/FCIS/SRCS/DATP/RESC) after them,
  /// so the head and the tail of the image section are each located in one
  /// range read, and records examined there that are not images are dropped.
  static Future<({int first, int last, Set<int> resources})?> _imageBounds({
    required List<int> offsets,
    required int imageStart,
    required int size,
    required ZipRangeRead read,
  }) async {
    final resources = <int>{};
    int? first;
    final headStart = offsets[imageStart];
    final headWindow = math.min(512 * 1024, size - headStart);
    if (headWindow <= 0) return null;
    final head = await read(headStart, headWindow);
    for (var index = imageStart; index < offsets.length; index++) {
      final begin = offsets[index] - headStart;
      if (begin + 4 > head.length) break;
      if (_looksLikeImage(head, begin)) {
        first = index;
        break;
      }
      resources.add(index);
    }
    if (first == null) {
      // No image inside the head window: assume the header index is right.
      resources.clear();
      first = imageStart;
    }

    final tailWindow = math.min(1024 * 1024, size);
    final tailStart = size - tailWindow;
    final tail = await read(tailStart, tailWindow);
    int? last;
    for (var index = first; index < offsets.length; index++) {
      final begin = offsets[index] - tailStart;
      if (begin < 0) continue;
      if (begin + 4 > tail.length) break;
      if (_looksLikeImage(tail, begin)) {
        last = index;
      } else if (index > first) {
        resources.add(index);
      }
    }
    last ??= offsets.length - 1;
    if (last < first) return null;
    return (first: first, last: last, resources: resources);
  }

  static bool _looksLikeImage(Uint8List bytes, int at) {
    if (at + 4 > bytes.length) return false;
    final a = bytes[at];
    final b = bytes[at + 1];
    final c = bytes[at + 2];
    final d = bytes[at + 3];
    if (a == 0xff && b == 0xd8 && c == 0xff) return true; // JPEG
    if (a == 0x89 && b == 0x50 && c == 0x4e && d == 0x47) return true; // PNG
    if (a == 0x47 && b == 0x49 && c == 0x46 && d == 0x38) return true; // GIF
    if (a == 0x52 && b == 0x49 && c == 0x46 && d == 0x46) return true; // RIFF
    return false;
  }

  static String? _title(Uint8List record) {
    final offset = _uint32(record, 84);
    final length = _uint32(record, 88);
    if (offset <= 0 || length <= 0 || offset + length > record.length) {
      return null;
    }
    return _decodeText(record.sublist(offset, offset + length));
  }

  static String? _author(Uint8List record) {
    final value = _exth(record, 100);
    if (value == null) return null;
    final author = _decodeText(value).trim();
    return author.isEmpty ? null : author;
  }

  static int? _coverOffset(Uint8List record) {
    final value = _exth(record, 201);
    if (value == null || value.length < 4) return null;
    return _uint32(value, 0);
  }

  static Uint8List? _exth(Uint8List record, int type) {
    if (record.length < 24 || _asLatin1(record, 16, 4) != 'MOBI') return null;
    final headerLength = _uint32(record, 20);
    final start = 16 + headerLength;
    if (start + 12 > record.length ||
        _asLatin1(record, start, 4) != 'EXTH') {
      return null;
    }
    final count = _uint32(record, start + 8);
    var at = start + 12;
    for (var i = 0; i < count && at + 8 <= record.length; i++) {
      final tag = _uint32(record, at);
      final length = _uint32(record, at + 4);
      if (length < 8 || at + length > record.length) return null;
      if (tag == type) return record.sublist(at + 8, at + length);
      at += length;
    }
    return null;
  }

  static String _decodeText(Uint8List bytes) {
    try {
      return utf8.decode(bytes, allowMalformed: true);
    } on FormatException {
      return latin1.decode(bytes);
    }
  }

  static String _asLatin1(Uint8List bytes, int offset, int length) {
    if (offset + length > bytes.length) return '';
    return latin1.decode(bytes.sublist(offset, offset + length));
  }

  static int _uint16(Uint8List bytes, int offset) {
    if (offset + 2 > bytes.length) return 0;
    return (bytes[offset] << 8) | bytes[offset + 1];
  }

  static int _uint32(Uint8List bytes, int offset) {
    if (offset + 4 > bytes.length) return 0;
    return (bytes[offset] << 24) |
        (bytes[offset + 1] << 16) |
        (bytes[offset + 2] << 8) |
        bytes[offset + 3];
  }
}
