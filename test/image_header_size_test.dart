import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' show Size;

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/image_header_size.dart';

void main() {
  Uint8List bytes(String base64) => base64Decode(base64);

  test('reads PNG size', () {
    expect(
      ImageHeaderSize.parse(bytes(
        'iVBORw0KGgoAAAANSUhEUgAAAAMAAAAFCAIAAAAPE8H1AAAAE0lEQVR4nGOsCNBgAAMmCEWQBQAufAD6MAvAugAAAABJRU5ErkJggg==',
      )),
      const Size(3, 5),
    );
  });

  test('reads JPEG size', () {
    expect(
      ImageHeaderSize.parse(bytes(
        '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/2wBDAQkJCQwLDBgNDRgyIRwhMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjL/wAARCAALAAcDASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwDlqKKK8c9Q/9k=',
      )),
      const Size(7, 11),
    );
  });

  test('reads lossy WebP size', () {
    expect(
      ImageHeaderSize.parse(bytes(
        'UklGRkAAAABXRUJQVlA4IDQAAADQAgCdASoNABEAPm0skkWkIqGYBABABsSgB2AAEDYAAP7vKUf/rUyMfWQ//UREFJGAAAAA',
      )),
      const Size(13, 17),
    );
  });

  test('reads lossless WebP size', () {
    expect(
      ImageHeaderSize.parse(bytes(
        'UklGRh4AAABXRUJQVlA4TBEAAAAvDAAEAAdQqOIVpf+BiOh/AAA=',
      )),
      const Size(13, 17),
    );
  });

  test('reads GIF size', () {
    expect(
      ImageHeaderSize.parse(bytes(
        'R0lGODdhEwAXAIEAAHhQKAAAAAAAAAAAACwAAAAAEwAXAEAIJAABCBxIsKDBgwgTKlzIsKHDhxAjSpxIsaLFixgzatzIsaPAgAA7',
      )),
      const Size(19, 23),
    );
  });

  test('reads BMP size', () {
    expect(
      ImageHeaderSize.parse(bytes(
        'Qk1OAAAAAAAAADYAAAAoAAAAAgAAAAMAAAABABgAAAAAABgAAADEDgAAxA4AAAAAAAAAAAAAKFB4KFB4AAAoUHgoUHgAAChQeChQeAAA',
      )),
      const Size(2, 3),
    );
  });

  test('returns null for data that is not an image header', () {
    expect(ImageHeaderSize.parse(Uint8List.fromList(List.filled(64, 0))), isNull);
  });
}
