import 'dart:async' show Completer, Future;
import 'dart:collection' show Queue;
import 'cover_decode.dart';
import 'cloud_grid_cover.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/cache_manager.dart';
import 'package:venera/foundation/local.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/network/images.dart';
import 'package:venera/utils/io.dart';
import 'base_image_provider.dart';
import 'avif_fallback.dart';
import 'cached_image.dart' as image_provider;

class CachedImageProvider
    extends BaseImageProvider<image_provider.CachedImageProvider> with CoverDecode<CachedImageProvider> {
  /// Image provider for normal image.
  ///
  /// [url] is the url of the image. Local file path is also supported.
  const CachedImageProvider(
    this.url, {
    this.headers,
    this.sourceKey,
    this.cid,
    this.fallbackToLocalCover = false,
    this.coverPixels,
    this.listCover,
  });

  final String url;

  // Non-null only on a details header. A list thumbnail can use a different
  // URL (or a virtual cloud key) from the cover returned by loadComicInfo.
  final String? listCover;

  final Map<String, String>? headers;

  final String? sourceKey;

  final String? cid;

  // Use local cover if network image fails to load.
  final bool fallbackToLocalCover;

  /// Physical size of a cropped grid cover. Details use the original key.
  @override
  final (int, int)? coverPixels;

  @override
  CachedImageProvider withCoverSize((int, int)? size) => _GridImageProvider(
    url,
    headers: headers,
    sourceKey: sourceKey,
    cid: cid,
    fallbackToLocalCover: fallbackToLocalCover,
    coverPixels: size,
    listCover: listCover,
  );

  static int loadingCount = 0;

  static const _kMaxLoadingCount = 8;
  static final _waiting = Queue<Completer<void>>();

  /// Discards both stored bytes and the decoded image for an explicit refresh.
  Future<void> refresh() async {
    if (!url.startsWith('file://')) {
      final effectiveUrl = AvifFallbackRegistry.instance.applyFallback(url);
      await CacheManager().delete(
        ImageDownloader.thumbnailCacheKey(effectiveUrl, sourceKey, cid),
      );
      if (effectiveUrl != url) await CacheManager().delete(diskCacheKey);
    }
    if (CloudGridCover.supports(sourceKey, url)) {
      await CacheManager().delete(CloudGridCover.smallKey(diskCacheKey));
    }
    await withCoverSize(null).evict();
    if (coverPixels != null) await evict();
  }

  /// 1x1 完全透明的 PNG。收藏/历史记录里可能留着封面为空的条目（例如云盘库
  /// 重扫前的旧记录），这时既没有地址可请求，也不该把它当成错误抛到界面上，
  /// 直接给一张透明占位图即可。
  static final Uint8List _emptyCoverPng = Uint8List.fromList(const <int>[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
    0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, //
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, //
    0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, //
    0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, //
    0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00, //
    0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, //
    0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, //
    0x42, 0x60, 0x82,
  ]);

  Iterable<String> get _detailKeys sync* {
    final originals = <String>{};
    final previews = <String>{};
    for (final value in {url, listCover}) {
      if (value == null || value.trim().isEmpty || value.startsWith('file://')) {
        continue;
      }
      final effective = AvifFallbackRegistry.instance.applyFallback(value);
      for (final address in {effective, value}) {
        final key = ImageDownloader.thumbnailCacheKey(address, sourceKey, cid);
        originals.add(key);
        if (CloudGridCover.supports(sourceKey, address)) {
          previews.add(CloudGridCover.smallKey(key));
        }
      }
    }
    yield* originals;
    yield* previews;
  }

  @override
  Future<void> evictCorruptedCache() async {
    if (listCover != null) {
      for (final key in _detailKeys) {
        if (await CacheManager().findCache(key) != null) {
          await CacheManager().delete(key);
          return;
        }
      }
    }
    await super.evictCorruptedCache();
  }

  @override
  Future<Uint8List> load(chunkEvents, checkStop) async {
    checkStop();
    if (url.trim().isEmpty) {
      return _emptyCoverPng;
    }
    if (coverPixels != null && !fallbackToLocalCover &&
        CloudGridCover.supports(sourceKey, url)) {
      final data = await CloudGridCover.load(url, sourceKey, cid);
      checkStop();
      return data;
    }
    // A full grid of slow network requests must never block a cached header.
    if (listCover != null && !url.startsWith('file://')) {
      for (final key in _detailKeys) {
        final file = await CacheManager().findCache(key);
        checkStop();
        if (file == null) continue;
        try {
          final bytes = await file.readAsBytes();
          checkStop();
          if (bytes.isNotEmpty) return bytes;
        } on FileSystemException {
          // A concurrent clear may remove the file between stat and read.
        }
      }
    }
    if (loadingCount < _kMaxLoadingCount) {
      loadingCount++;
    } else {
      final ready = Completer<void>();
      _waiting.addLast(ready);
      await ready.future;
    }
    try {
      checkStop();
      if (url.startsWith("file://")) {
        var file = File(url.substring(7));
        return await file.readAsBytes();
      }
      await for (var progress in ImageDownloader.loadThumbnail(
        url,
        sourceKey,
        cid,
        true,
        coverPixels == null,
      )) {
        checkStop();
        if (coverPixels == null) {
          chunkEvents.add(
            ImageChunkEvent(
              cumulativeBytesLoaded: progress.currentBytes,
              expectedTotalBytes: progress.totalBytes,
            ),
          );
        }
        if (progress.imageBytes != null) {
          return progress.imageBytes!;
        }
      }
      // 走到这里说明源主动跳过了这张图（空地址、或地址不是能直接请求的 URL），
      // 不是网络错误。给它一张透明占位图，别把「跳过」当成异常抛到界面上，
      // 否则收藏/历史里那些没有封面的旧条目会一直刷红字。
      Log.info("图片", "封面已跳过：$key");
      return _emptyCoverPng;
    } catch (e) {
      checkStop();
      if (fallbackToLocalCover && sourceKey != null && cid != null) {
        final localComic = LocalManager().find(
          cid!,
          ComicType.fromKey(sourceKey!),
        );
        if (localComic != null) {
          var file = localComic.coverFile;
          if (await file.exists()) {
            var data = await file.readAsBytes();
            if (data.isNotEmpty) {
              return data;
            }
          }
        }
      }
      if (url.startsWith('file://') && e is FileSystemException) {
        throw ImageLoadingPermanentException(e.toString());
      }
      rethrow;
    } finally {
      // Transfer this slot directly, including after cancellation or error.
      if (_waiting.isEmpty) {
        loadingCount--;
      } else {
        _waiting.removeFirst().complete();
      }
    }
  }

  @override
  Future<CachedImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture(this);
  }

  @override
  String get key {
    final original = url + (sourceKey ?? "") + (cid ?? "");
    if (listCover != null && listCover!.isNotEmpty && listCover != url) {
      return 'details:${listCover!.length}:$listCover:$original';
    }
    final box = coverPixels;
    return box == null ? original : 'grid:${box.$1}x${box.$2}:$original';
  }

  @override
  String get diskCacheKey =>
      ImageDownloader.thumbnailCacheKey(url, sourceKey, cid);

  @override
  bool get cloudGrid => CloudGridCover.supports(sourceKey, url);

  @override
  String? get fallbackUrl => url;

  @override
  String? get gridCoverUrl => listCover == null ? url : null;
}

// The cache checks the same provider repeatedly while it is queued, inserted
// and painted. Build its potentially long cloud key once per sized provider.
class _GridImageProvider extends CachedImageProvider {
  _GridImageProvider(
    super.url, {
    super.headers,
    super.sourceKey,
    super.cid,
    super.fallbackToLocalCover,
    super.coverPixels,
    super.listCover,
  });

  @override
  late final String key = super.key;
}
