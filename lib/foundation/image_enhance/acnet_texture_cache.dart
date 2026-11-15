import 'dart:collection';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:venera/foundation/log.dart';

/// Holds a few enhanced pages as images the engine already has on the GPU.
///
/// Flutter uploads an image the first time it is painted, and one 3.7 MP page
/// is a ~15 MB upload: on a 144 Hz panel that is more than the 6.9 ms frame
/// budget on its own, and it is the stutter that survived every scheduling fix
/// (the CPU was already idle — `build90` stays at 1 ms while `raster90` spikes
/// to 20~27 ms exactly when a new page is painted for the first time).
///
/// Rendering a page once while the view is idle moves that work out of the
/// frame; the reader then paints an image whose texture already exists.
class AcnetTextureCache {
  AcnetTextureCache({this.capacity = 3});

  /// How many pages stay resident. One page is ~15 MB of texture, so this is
  /// the entire memory trade: three pages is about a screen and a half of
  /// lookahead.
  final int capacity;

  final LinkedHashMap<String, ui.Image> _images = LinkedHashMap();
  final Set<String> _running = {};

  /// A paintable copy of the warmed page, or null when it is not warm.
  ///
  /// The copy shares the underlying texture, so the image cache disposing it
  /// (on eviction) cannot free the copy kept here.
  ui.Image? take(String key) {
    final image = _images.remove(key);
    if (image == null) return null;
    _images[key] = image; // re-insert to refresh recency
    try {
      return image.clone();
    } catch (_) {
      return null;
    }
  }

  bool isWarm(String key) => _images.containsKey(key);

  /// Decodes [file] and renders it once so the engine allocates the texture
  /// now rather than inside a frame that has no time left.
  Future<bool> warm(String key, File file) async {
    if (_images.containsKey(key) || !_running.add(key)) return false;
    ui.Image? source;
    ui.Image? warmed;
    try {
      final data = await file.readAsBytes();
      final codec = await ui.instantiateImageCodec(data);
      final frame = await codec.getNextFrame();
      codec.dispose();
      source = frame.image;
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawImage(source, ui.Offset.zero, ui.Paint());
      final picture = recorder.endRecording();
      warmed = await picture.toImage(source.width, source.height);
      picture.dispose();
      _store(key, warmed);
      warmed = null; // ownership moved into the cache
      return true;
    } catch (e) {
      Log.warning('AcnetTexture', 'Warm failed: $e');
      return false;
    } finally {
      source?.dispose();
      warmed?.dispose();
      _running.remove(key);
    }
  }

  void _store(String key, ui.Image image) {
    _images.remove(key)?.dispose();
    _images[key] = image;
    while (_images.length > capacity) {
      final oldest = _images.keys.first;
      _images.remove(oldest)?.dispose();
    }
  }

  void clear() {
    for (final image in _images.values) {
      image.dispose();
    }
    _images.clear();
  }
}
