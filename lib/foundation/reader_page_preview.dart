import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:venera/foundation/image_provider/reader_image.dart';
import 'package:venera/foundation/reader_raw_texture.dart';

/// A small cache of screen-width previews for pages that are still waiting on
/// their full decode/texture upload.
///
/// The reader already keeps the raw page on screen while an enhanced copy is
/// prepared, so this is deliberately only a fallback for the first paint of a
/// cold page. It mirrors mihon-webdav's PagePreviewCache idea: decode the page
/// at a fraction of the display width, keep a short LRU, and let the full page
/// replace it as soon as it is ready.
class ReaderPagePreviewCache {
  ReaderPagePreviewCache._();

  static final ReaderPagePreviewCache instance = ReaderPagePreviewCache._();

  /// The preview is only visible for a few frames. Six entries is enough to
  /// cover the pages the sliver builds around the viewport without reserving
  /// tens of megabytes for pages the reader has already passed.
  static const int maxEntries = 6;

  /// Cap a single preview at 1.2 MP. A normal 1500x2340 page becomes roughly
  /// 900x1404; a long strip gives up some width so it does not occupy several
  /// megabytes per entry.
  static const int maxPixels = 1200000;

  final _entries = <String, ui.Image>{};
  final _pending = <String, Future<ui.Image?>>{};
  int _generation = 0;

  /// Returns the cached image and marks it as recently used. Callers that keep
  /// the image beyond the current call must clone it; eviction disposes the
  /// cache's own handle.
  ui.Image? lookup(String key) {
    final image = _entries.remove(key);
    if (image == null) return null;
    _entries[key] = image;
    return image;
  }

  /// Loads a preview from the page's cached encoded file. Concurrent requests
  /// for the same page share one decode. Each caller receives its own clone and
  /// owns that handle.
  Future<ui.Image?> load(
    ReaderImageProvider provider, {
    required int targetWidth,
  }) {
    final key = provider.key;
    final cached = lookup(key);
    if (cached != null) return Future.value(cached.clone());

    final pending = _pending[key];
    if (pending != null) return pending.then((image) => image?.clone());

    late final Future<ui.Image?> future;
    future = _load(provider, targetWidth, _generation).whenComplete(() {
      if (identical(_pending[key], future)) _pending.remove(key);
    });
    _pending[key] = future;
    return future.then((image) => image?.clone());
  }

  Future<ui.Image?> _load(
    ReaderImageProvider provider,
    int targetWidth,
    int generation,
  ) async {
    final path = await resolveReaderRawFile(provider, download: false);
    if (path == null) return null;

    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    try {
      buffer = await ui.ImmutableBuffer.fromUint8List(
        await File(path).readAsBytes(),
      );
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      if (descriptor.width <= 0 || descriptor.height <= 0) return null;

      final aspect = descriptor.height / descriptor.width;
      final maxByPixels = math.sqrt(maxPixels / aspect).floor();
      final width = math.min(targetWidth, math.max(48, maxByPixels));
      codec = await descriptor.instantiateCodec(targetWidth: width);
      final frame = await codec.getNextFrame();
      final image = frame.image;
      if (generation != _generation) {
        image.dispose();
        return null;
      }
      _put(provider.key, image);
      return image;
    } catch (_) {
      // A preview is optional. A malformed/unsupported page must fall through
      // to the normal loading state, not break the reader.
      return null;
    } finally {
      codec?.dispose();
      descriptor?.dispose();
      buffer?.dispose();
    }
  }

  void _put(String key, ui.Image image) {
    final replaced = _entries.remove(key);
    if (replaced != null) _retire(replaced);
    _entries[key] = image;
    while (_entries.length > maxEntries) {
      final oldest = _entries.keys.first;
      final image = _entries.remove(oldest);
      if (image != null) _retire(image);
    }
  }

  /// A pending [load] may be about to clone this handle. Retire it after the
  /// current microtask queue instead of synchronously, so that clone cannot be
  /// handed a disposed image when the reader closes mid-decode.
  void _retire(ui.Image image) {
    scheduleMicrotask(image.dispose);
  }

  /// Drops every preview and invalidates in-flight decodes. The reader calls
  /// this when its session changes so a reused image key cannot show old pixels.
  void clear() {
    _generation++;
    for (final image in _entries.values) {
      _retire(image);
    }
    _entries.clear();
    _pending.clear();
  }
}
