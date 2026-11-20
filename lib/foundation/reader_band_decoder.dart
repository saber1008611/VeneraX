import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';

/// Dart side of the native region decoder for very tall raw pages.
///
/// The reader normally turns a whole strip into one `ui.Image`. A 1200x20000
/// scan is 24 MP, so that decode and its texture upload happen on the frame the
/// page enters the viewport. The native side decodes one band at a time and
/// hands back RGBA; this class turns that into a small `ui.Image` that a
/// CustomPaint can draw at the band's place.
class ReaderBandDecoder {
  static const _channel = MethodChannel('venera/reader_bands');

  static final Map<String, Future<ui.Size?>> _opening = {};
  static final Map<String, ui.Size> _sizes = {};
  static final Map<String, int> _refs = {};

  static bool _available = true;

  static bool get isAvailable => _available;

  static Future<ui.Size?> open(String path) {
    final cached = _sizes[path];
    if (cached != null) {
      _refs[path] = (_refs[path] ?? 0) + 1;
      return Future.value(cached);
    }
    final existing = _opening[path];
    if (existing != null) {
      _refs[path] = (_refs[path] ?? 0) + 1;
      return existing;
    }
    final future = _channel
        .invokeMapMethod<String, dynamic>('open', {'path': path})
        .then((map) {
          if (map == null) {
            _available = false;
            return null;
          }
          final width = (map['width'] as num?)?.toDouble() ?? 0;
          final height = (map['height'] as num?)?.toDouble() ?? 0;
          if (width <= 0 || height <= 0) return null;
          final size = ui.Size(width, height);
          _sizes[path] = size;
          _refs[path] = (_refs[path] ?? 0) + 1;
          return size;
        })
        .catchError((Object _) {
          _available = false;
          return null;
        })
        .whenComplete(() => _opening.remove(path));
    _opening[path] = future;
    return future;
  }

  static Future<ui.Image?> decodeBand({
    required String path,
    required int left,
    required int top,
    required int right,
    required int bottom,
    required int targetWidth,
  }) async {
    if (!_available) return null;
    try {
      final map = await _channel.invokeMapMethod<String, dynamic>('decode', {
        'path': path,
        'left': left,
        'top': top,
        'right': right,
        'bottom': bottom,
        'targetWidth': targetWidth,
      });
      if (map == null) return null;
      final bytes = map['bytes'];
      final width = (map['width'] as num?)?.toInt() ?? 0;
      final height = (map['height'] as num?)?.toInt() ?? 0;
      final rowBytes = (map['rowBytes'] as num?)?.toInt() ?? 0;
      if (bytes is! Uint8List || width <= 0 || height <= 0) return null;
      final completer = Completer<ui.Image?>();
      ui.decodeImageFromPixels(
        bytes,
        width,
        height,
        ui.PixelFormat.rgba8888,
        (image) => completer.complete(image),
        rowBytes: rowBytes > 0 ? rowBytes : null,
      );
      return await completer.future;
    } catch (_) {
      return null;
    }
  }

  static Future<void> close(String path) async {
    final refs = (_refs[path] ?? 0) - 1;
    if (refs > 0) {
      _refs[path] = refs;
      return;
    }
    _refs.remove(path);
    _sizes.remove(path);
    try {
      await _channel.invokeMethod<void>('close', {'path': path});
    } catch (_) {}
  }
}
