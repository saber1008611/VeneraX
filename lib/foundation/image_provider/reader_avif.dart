import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_avif_platform_interface/flutter_avif_platform_interface.dart';
import '../image_header_size.dart';

/// The reader's static BiliManga pages have no equivalent WebP on the CDN.
/// Keep the original bytes in the cache and decode to RGBA locally.
bool isReaderAvif(Uint8List b) =>
    b.length >= 32 &&
    b[4] == 0x66 &&
    b[5] == 0x74 &&
    b[6] == 0x79 &&
    b[7] == 0x70 &&
    b[8] == 0x61 &&
    b[9] == 0x76 &&
    b[10] == 0x69 &&
    b[11] == 0x66;

Future<ui.Codec?> decodeReaderAvif(
  Uint8List bytes,
  ui.TargetImageSize Function(int, int)? resize,
) async {
  if ((!Platform.isWindows && !Platform.isAndroid) || !isReaderAvif(bytes)) {
    return null;
  }
  final size = ImageHeaderSize.parse(bytes);
  if (size == null || size.width * size.height > 32 * 1024 * 1024) {
    return null;
  }
  final frame = await FlutterAvifPlatform.api
      .decodeSingleFrameImage(avifBytes: bytes)
      .timeout(const Duration(seconds: 15));
  final w = frame.width, h = frame.height;
  if (w <= 0 || h <= 0 || frame.data.length != w * h * 4) {
    throw const FormatException('Invalid AVIF frame');
  }
  final raw = frame.data;
  final buffer = await ui.ImmutableBuffer.fromUint8List(
    raw is Uint8List ? raw : Uint8List.fromList(raw),
  );
  ui.ImageDescriptor? descriptor;
  try {
    descriptor = ui.ImageDescriptor.raw(
      buffer,
      width: w,
      height: h,
      pixelFormat: ui.PixelFormat.rgba8888,
    );
    final target = resize?.call(w, h);
    final codec = await descriptor.instantiateCodec(
      targetWidth: target?.width,
      targetHeight: target?.height,
    );
    return _RawPageCodec(codec, descriptor, buffer);
  } catch (_) {
    descriptor?.dispose();
    buffer.dispose();
    rethrow;
  }
}

// A raw descriptor still borrows the backing pixels until getNextFrame runs.
class _RawPageCodec implements ui.Codec {
  _RawPageCodec(this._codec, this._descriptor, this._buffer);
  final ui.Codec _codec;
  final ui.ImageDescriptor _descriptor;
  final ui.ImmutableBuffer _buffer;

  @override
  int get frameCount => 1;
  @override
  int get repetitionCount => 0;
  @override
  Future<ui.FrameInfo> getNextFrame() => _codec.getNextFrame();
  @override
  void dispose() {
    _codec.dispose();
    _descriptor.dispose();
    _buffer.dispose();
  }
}
