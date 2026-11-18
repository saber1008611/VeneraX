import 'dart:typed_data';
import 'dart:ui' show Size;

/// Reads the pixel size out of an encoded image header.
///
/// Pure Dart on purpose: the reader learns the size of a preloaded page while
/// it is still scrolling, and constructing a `ui.ImageDescriptor` for that
/// costs a buffer copy plus engine work on the UI isolate. The formats below
/// cover what comic sources actually serve.
class ImageHeaderSize {
  const ImageHeaderSize._();

  static Size? parse(Uint8List bytes) {
    if (bytes.length < 16) return null;
    final size = _png(bytes) ??
        _jpeg(bytes) ??
        _webp(bytes) ??
        _gif(bytes) ??
        _bmp(bytes) ??
        _isobmff(bytes);
    if (size == null || size.width <= 0 || size.height <= 0) return null;
    return size;
  }

  static int _be16(Uint8List b, int i) => (b[i] << 8) | b[i + 1];
  static int _le16(Uint8List b, int i) => b[i] | (b[i + 1] << 8);
  static int _le24(Uint8List b, int i) =>
      b[i] | (b[i + 1] << 8) | (b[i + 2] << 16);
  static int _le32(Uint8List b, int i) =>
      b[i] | (b[i + 1] << 8) | (b[i + 2] << 16) | (b[i + 3] << 24);
  static int _be32(Uint8List b, int i) =>
      (b[i] << 24) | (b[i + 1] << 16) | (b[i + 2] << 8) | b[i + 3];

  static bool _tag(Uint8List b, int i, String tag) {
    if (i + tag.length > b.length) return false;
    for (var k = 0; k < tag.length; k++) {
      if (b[i + k] != tag.codeUnitAt(k)) return false;
    }
    return true;
  }

  static Size? _png(Uint8List b) {
    if (b.length < 24 || !_tag(b, 12, 'IHDR')) return null;
    return Size(_be32(b, 16).toDouble(), _be32(b, 20).toDouble());
  }

  static Size? _jpeg(Uint8List b) {
    if (b[0] != 0xFF || b[1] != 0xD8) return null;
    var i = 2;
    while (i + 9 < b.length) {
      if (b[i] != 0xFF) {
        i++;
        continue;
      }
      final marker = b[i + 1];
      if (marker == 0xD8 ||
          marker == 0x01 ||
          (marker >= 0xD0 && marker <= 0xD7)) {
        i += 2;
        continue;
      }
      if (marker == 0xDA || marker == 0xD9) break;
      final length = _be16(b, i + 2);
      if (length < 2) break;
      final isSof = marker >= 0xC0 &&
          marker <= 0xCF &&
          marker != 0xC4 &&
          marker != 0xC8 &&
          marker != 0xCC;
      if (isSof) {
        return Size(_be16(b, i + 7).toDouble(), _be16(b, i + 5).toDouble());
      }
      i += 2 + length;
    }
    return null;
  }

  static Size? _webp(Uint8List b) {
    if (b.length < 30 || !_tag(b, 0, 'RIFF') || !_tag(b, 8, 'WEBP')) {
      return null;
    }
    if (_tag(b, 12, 'VP8 ')) {
      if (b[23] != 0x9D || b[24] != 0x01 || b[25] != 0x2A) return null;
      return Size(
        (_le16(b, 26) & 0x3FFF).toDouble(),
        (_le16(b, 28) & 0x3FFF).toDouble(),
      );
    }
    if (_tag(b, 12, 'VP8L')) {
      if (b[20] != 0x2F) return null;
      final b1 = b[21];
      final b2 = b[22];
      final b3 = b[23];
      final b4 = b[24];
      return Size(
        (1 + (b1 | ((b2 & 0x3F) << 8))).toDouble(),
        (1 + (((b2 >> 6) & 0x3) | (b3 << 2) | ((b4 & 0xF) << 10))).toDouble(),
      );
    }
    if (_tag(b, 12, 'VP8X')) {
      return Size(
        (1 + _le24(b, 24)).toDouble(),
        (1 + _le24(b, 27)).toDouble(),
      );
    }
    return null;
  }

  static Size? _gif(Uint8List b) {
    if (!_tag(b, 0, 'GIF8')) return null;
    return Size(_le16(b, 6).toDouble(), _le16(b, 8).toDouble());
  }

  static Size? _bmp(Uint8List b) {
    if (!_tag(b, 0, 'BM') || b.length < 26) return null;
    final width = _le32(b, 18).abs();
    final height = _le32(b, 22).abs();
    return Size(width.toDouble(), height.toDouble());
  }

  /// AVIF/HEIF stores the display size in an `ispe` box.
  static Size? _isobmff(Uint8List b) {
    final limit = b.length < 4096 ? b.length : 4096;
    for (var i = 4; i + 16 <= limit; i++) {
      if (!_tag(b, i, 'ispe')) continue;
      return Size(_be32(b, i + 8).toDouble(), _be32(b, i + 12).toDouble());
    }
    return null;
  }
}
