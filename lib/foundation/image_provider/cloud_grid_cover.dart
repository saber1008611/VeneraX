import 'dart:async';
import 'dart:collection';
import 'dart:io' show FileSystemException;
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:venera/foundation/cache_manager.dart';
import 'package:venera/foundation/cover_store.dart';
import 'package:venera/network/images.dart';
import 'avif_fallback.dart';

/// Visible grid misses always go first. A background batch must not
/// serialize the user's grid requests or inherit a waiter's caller zone.
class CoverQueue {
  final _waiting = Queue<void Function()>();
  final _background = Queue<void Function()>();
  int _running = 0;
  static const parallelism = 4;

  Future<T> run<T>(Future<T> Function() load, {bool background = false}) {
    final result = Completer<T>();
    final start = Zone.current.bindCallback(load);
    (background ? _background : _waiting).add(() async {
      try {
        result.complete(await start());
      } catch (error, stack) {
        result.completeError(error, stack);
      } finally {
        _running--;
        _pump();
      }
    });
    _pump();
    return result.future;
  }

  void _pump() {
    while (_running < parallelism) {
      final next = _waiting.isNotEmpty ? _waiting : _background;
      if (next.isEmpty) break;
      _running++;
      next.removeFirst()();
    }
  }
}

abstract final class CloudGridCover {
  static final queue = CoverQueue();
  // A slow archive or a cold network request must not hold up local hits.
  static final _disk = CoverQueue();
  static final _pending = <String, Future<Uint8List>>{};
  static const pixels = 256 * 384;
  static bool supports(String? source, String url) =>
      source == 'webdav_library' ||
      source?.startsWith('remote_library_') == true ||
      url.startsWith('webdav-cover:') ||
      url.startsWith('remote-zip:') ||
      url.startsWith('remote-work-image:');

  static String smallKey(String key) => CoverStore.gridKey(key);

  static Future<bool> evictIfPresent(String key) async {
    final small = smallKey(key);
    if (await CacheManager().findCache(small) == null) return false;
    await CacheManager().delete(small);
    return true;
  }

  static ui.TargetImageSize size(int width, int height) {
    final scale = math.min(1.0, math.sqrt(pixels / (width * height)));
    return ui.TargetImageSize(
      width: math.max(1, (width * scale).round()),
      height: math.max(1, (height * scale).round()),
    );
  }

  static Future<Uint8List> _read(
    String url,
    String? source,
    String? id, {
    bool batch = false,
  }) async {
    await for (final chunk in ImageDownloader.loadThumbnail(
      url,
      source,
      id,
      !batch,
      false,
    )) {
      final bytes = chunk.imageBytes;
      if (bytes != null && bytes.isNotEmpty) return bytes;
    }
    throw StateError('Cover not found');
  }

  static Future<Uint8List> load(String url, String? source, String? id) {
    final key = smallKey(ImageDownloader.thumbnailCacheKey(url, source, id));
    final manager = CacheManager();
    final generation = manager.coverGeneration;
    final requestKey = '$generation:$key';
    return _pending.putIfAbsent(
      requestKey,
      () => _disk
          .run<Uint8List?>(() async {
            // A normal visit stores the original. Neither that hit nor a
            // prepared thumbnail should wait behind remote archive reads.
            final effective = AvifFallbackRegistry.instance.applyFallback(url);
            final original = ImageDownloader.thumbnailCacheKey(
              effective,
              source,
              id,
            );
            for (final candidate in [key, original]) {
              final file = await manager.findCache(candidate);
              if (file == null) continue;
              try {
                return await file.readAsBytes();
              } on FileSystemException {
                // A manual clear can remove the file after lookup.
              }
            }
            return null;
          })
          .then<Uint8List>(
            (cached) =>
                cached ??
                queue.run(
                  () => _read(
                    url,
                    source,
                    id,
                    batch: generation != manager.coverGeneration,
                  ),
                ),
          )
          .whenComplete(() {
            _pending.remove(requestKey);
          }),
    );
  }

  /// Prepare only the first cover frame. The reader and details continue
  /// using their normal full-size keys. Process at most one page at a time.
  /// Returns true only for a newly stored cover. A regular grid visit can
  /// have cached just the original. Skip it without decoding it again.
  static Future<bool> prepare(
    String url,
    String source,
    String id, {
    bool Function()? shouldStop,
  }) => queue.run(() async {
    if (shouldStop?.call() == true) return false;
    final key = smallKey(ImageDownloader.thumbnailCacheKey(url, source, id));
    final manager = CacheManager();
    final generation = manager.coverGeneration;
    final effectiveUrl = AvifFallbackRegistry.instance.applyFallback(url);
    final originalKey = ImageDownloader.thumbnailCacheKey(
      effectiveUrl,
      source,
      id,
    );
    for (final candidate in [key, originalKey]) {
      if (await manager.findCache(candidate) != null) return false;
    }
    if (shouldStop?.call() == true) return false;
    final original = await _read(url, source, id, batch: true);
    if (shouldStop?.call() == true) return false;
    final buffer = await ui.ImmutableBuffer.fromUint8List(original);
    final codec = await ui.instantiateImageCodecWithSize(
      buffer,
      getTargetSize: size,
    );
    try {
      final frame = await codec.getNextFrame();
      try {
        final bytes = await frame.image.toByteData(
          format: ui.ImageByteFormat.png,
        );
        if (bytes == null) throw StateError('Cannot encode thumbnail');
        if (generation != manager.coverGeneration ||
            shouldStop?.call() == true) {
          return false;
        }
        await manager.writeCache(key, Uint8List.sublistView(bytes));
        return true;
      } finally {
        frame.image.dispose();
      }
    } finally {
      codec.dispose();
    }
  }, background: true);
}
