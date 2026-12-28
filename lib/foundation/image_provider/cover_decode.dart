import 'dart:math' as math;
import 'dart:ui' show ImmutableBuffer, TargetImageSize;

import 'package:flutter/material.dart';
import 'package:venera/foundation/cache_manager.dart';
import 'package:venera/foundation/download_cbz.dart';

import 'avif_fallback.dart';
import 'base_image_provider.dart';
import 'cloud_grid_cover.dart';
import 'cover_activity.dart';

abstract interface class GridCover {
  ImageProvider forCover(int width, int height);
}

/// Use the same crop-aware decode for grid thumbnails regardless of source.
/// The provider retains its original disk identity and recovery behaviour.
mixin CoverDecode<T extends BaseImageProvider<T>> on BaseImageProvider<T>
    implements GridCover {
  (int, int)? get coverPixels;
  T withCoverSize((int, int)? size);
  bool get cloudGrid => false;

  // Track layout sizes, never URLs or individual comics. Resizing a desktop
  // window can produce many sizes, so only retain recent layouts.
  static final _coverSizes = <(int, int)>{};

  @override
  T forCover(int width, int height) {
    final size = (width, height);
    if (_coverSizes.lastOrNull != size) {
      _coverSizes.remove(size);
      _coverSizes.add(size);
      if (_coverSizes.length > 64) _coverSizes.remove(_coverSizes.first);
    }
    return withCoverSize(size);
  }

  static final _decodes = CoverFrameBudget();

  /// Opt in only when the provider's regular lookup uses a cover file.
  /// Page favorites and unresolved history items have their own precedence.
  String? get gridCoverUrl => null;

  @override
  Future<ImmutableBuffer?>? loadGridBuffer() {
    if (coverPixels == null) return null;
    final url = gridCoverUrl;
    if (url == null || url.isEmpty || url.startsWith(DownloadCbz.prefix)) {
      return null;
    }
    if (AvifFallbackRegistry.instance.hasFailed(url)) return null;
    return _openGridFile(url);
  }

  Future<ImmutableBuffer?> _openGridFile(String url) async {
    try {
      String? path;
      if (url.startsWith('file://')) {
        path = url.substring(7);
      } else {
        final manager = CacheManager.instance;
        if (manager == null) return null;
        final key = diskCacheKey;
        if (cloudGrid) {
          path = (await manager.findCache(CloudGridCover.smallKey(key)))?.path;
        }
        path ??= (await manager.findCache(key))?.path;
      }
      if (path == null) return null;
      // As in Flutter's FileImage, avoid a full Dart byte array followed by
      // a second copy into ImmutableBuffer for every cached tile.
      final buffer = await ImmutableBuffer.fromFilePath(path);
      if (buffer.length > 0) return buffer;
      buffer.dispose();
    } on Exception {
      // A cache clear, rename, or inaccessible path can race a lookup.
      // Re-enter the normal loader, which can refresh or scan for a cover.
    }
    return null;
  }

  @override
  Future<void>? waitForDecodeSlot() =>
      coverPixels == null ? null : _decodes.acquire();

  @override
  bool get enableResize => coverPixels != null;

  @override
  TargetImageSize decodeTargetSize(int width, int height) {
    final box = coverPixels;
    if (box == null ||
        width <= 0 ||
        height <= 0 ||
        box.$1 <= 0 ||
        box.$2 <= 0) {
      return super.decodeTargetSize(width, height);
    }
    // BoxFit.cover crops the longer dimension. A width-only resize leaves
    // landscape covers blurry. Limit pathological strips to four tile areas.
    final fill = math.max(box.$1 / width, box.$2 / height);
    final limit = math.sqrt(4 * box.$1 * box.$2 / (width * height));
    final scale = math.min(1.0, math.min(fill, limit));
    if (cloudGrid && width * height * scale * scale > CloudGridCover.pixels) {
      return CloudGridCover.size(width, height);
    }
    return TargetImageSize(
      width: math.max(1, (width * scale).round()),
      height: math.max(1, (height * scale).round()),
    );
  }

  @override
  Future<void> evictCorruptedCache() async {
    if (coverPixels != null &&
        cloudGrid &&
        await CloudGridCover.evictIfPresent(diskCacheKey)) {
      return;
    }
    await super.evictCorruptedCache();
  }

  @override
  Future<bool> evict({
    ImageCache? cache,
    ImageConfiguration configuration = ImageConfiguration.empty,
  }) async {
    cache ??= PaintingBinding.instance.imageCache;
    var removed = cache.evict(this);
    if (coverPixels == null) {
      for (final box in _coverSizes) {
        removed = cache.evict(withCoverSize(box)) || removed;
      }
    }
    return removed;
  }
}
