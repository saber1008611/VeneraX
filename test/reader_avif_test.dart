import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/image_provider/reader_avif.dart';
import 'package:venera/foundation/image_provider/reader_image.dart';

void main() {
  test('only static AVIF pages from BiliManga use the local decoder', () {
    const url = 'https://example.org/page.avif';
    const page = ReaderImageProvider(url, 'bilimanga', '1', '2', 0);
    const other = ReaderImageProvider(url, 'other', '1', '2', 0);
    expect(page.useReaderAvif, isTrue);
    expect(page.fallbackUrl, isNull);
    expect(other.useReaderAvif, isFalse);
    expect(other.fallbackUrl, url);
    final header = Uint8List(32)..setRange(4, 12, 'ftypavif'.codeUnits);
    expect(isReaderAvif(header), isTrue);
    header[11] = 0x73;
    expect(isReaderAvif(header), isFalse);
    expect(isReaderAvif(Uint8List(10)), isFalse);
  });
}
