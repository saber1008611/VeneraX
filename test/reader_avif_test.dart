import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/image_provider/reader_avif.dart';
import 'package:venera/foundation/image_provider/reader_image.dart';

void main() {
  test('all static AVIF reader pages use the local decoder while preserving fallback rules', () {
    const url = 'https://example.org/page.avif';
    const page = ReaderImageProvider(url, 'bilimanga', '1', '2', 0);
    const hitomi = ReaderImageProvider(url, 'hitomi', '1', '2', 0);
    const other = ReaderImageProvider(url, 'other', '1', '2', 0);
    expect(page.useReaderAvif, isTrue);
    expect(page.fallbackUrl, isNull);
    expect(hitomi.useReaderAvif, isTrue);
    expect(hitomi.fallbackUrl, url);
    expect(other.useReaderAvif, isTrue);
    expect(other.fallbackUrl, url);
    final header = Uint8List(32)..setRange(4, 12, 'ftypavif'.codeUnits);
    expect(isReaderAvif(header), isTrue);
    header[11] = 0x73;
    expect(isReaderAvif(header), isFalse);
    expect(isReaderAvif(Uint8List(10)), isFalse);
  });
}
