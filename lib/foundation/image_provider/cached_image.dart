import 'dart:async' show Future;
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
    extends BaseImageProvider<image_provider.CachedImageProvider> {
  /// Image provider for normal image.
  ///
  /// [url] is the url of the image. Local file path is also supported.
  const CachedImageProvider(
    this.url, {
    this.headers,
    this.sourceKey,
    this.cid,
    this.fallbackToLocalCover = false,
  });

  final String url;

  final Map<String, String>? headers;

  final String? sourceKey;

  final String? cid;

  // Use local cover if network image fails to load.
  final bool fallbackToLocalCover;

  static int loadingCount = 0;

  static const _kMaxLoadingCount = 8;

  /// Discards both stored bytes and the decoded image for an explicit refresh.
  Future<void> refresh() async {
    if (!url.startsWith('file://')) {
      final effectiveUrl = AvifFallbackRegistry.instance.applyFallback(url);
      await CacheManager().delete(
        ImageDownloader.thumbnailCacheKey(effectiveUrl, sourceKey, cid),
      );
      if (effectiveUrl != url) await CacheManager().delete(diskCacheKey);
    }
    await evict();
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

  @override
  Future<Uint8List> load(chunkEvents, checkStop) async {
    checkStop();
    if (url.trim().isEmpty) {
      return _emptyCoverPng;
    }
    while (loadingCount >= _kMaxLoadingCount) {
      await Future.delayed(const Duration(milliseconds: 100));
      checkStop();
    }
    loadingCount++;
    try {
      if (url.startsWith("file://")) {
        var file = File(url.substring(7));
        return await file.readAsBytes();
      }
      await for (var progress in ImageDownloader.loadThumbnail(
        url,
        sourceKey,
        cid,
      )) {
        checkStop();
        chunkEvents.add(
          ImageChunkEvent(
            cumulativeBytesLoaded: progress.currentBytes,
            expectedTotalBytes: progress.totalBytes,
          ),
        );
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
      loadingCount--;
    }
  }

  @override
  Future<CachedImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture(this);
  }

  @override
  String get key => url + (sourceKey ?? "") + (cid ?? "");

  @override
  String get diskCacheKey =>
      ImageDownloader.thumbnailCacheKey(url, sourceKey, cid);

  @override
  String? get fallbackUrl => url;
}
