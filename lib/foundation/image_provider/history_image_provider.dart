import 'dart:async' show Future;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:venera/features/webdav_library/webdav_library_source.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/local.dart';
import 'package:venera/network/images.dart';
import '../history.dart';
import 'base_image_provider.dart';
import 'cover_decode.dart';
import 'cloud_grid_cover.dart';
import 'cached_image.dart';
import 'history_image_provider.dart' as image_provider;
import 'local_comic_image.dart';

class HistoryImageProvider
    extends BaseImageProvider<image_provider.HistoryImageProvider> with CoverDecode<HistoryImageProvider> {
  /// Image provider for normal image.
  ///
  /// [url] is the url of the image. Local file path is also supported.
  const HistoryImageProvider(this.history, {this.coverPixels});

  @override
  final (int, int)? coverPixels;

  @override
  HistoryImageProvider withCoverSize((int, int)? size) =>
      HistoryImageProvider(history, coverPixels: size);

  final History history;

  @override
  String? get gridCoverUrl {
    if (history.type == ComicType.local) return null;
    final url = history.cover;
    return url.contains('/') || WebDavLibrarySource.isEncodedImageKey(url)
        ? url
        : null;
  }

  @override
  Future<Uint8List> load(chunkEvents, checkStop) async {
    var url = history.cover;
    // A local cover is relative to the comic directory and may sit inside a
    // chapter folder (`ch1/01.jpg`), so the type decides, not the slash.
    if (history.type == ComicType.local ||
        (!url.contains('/') && !WebDavLibrarySource.isEncodedImageKey(url))) {
      var localComic = LocalManager().find(history.id, history.type);
      if (localComic != null) {
        // Delegate to the local provider so a missing/renamed cover file falls
        // back to scanning the comic directory (issue #38) instead of throwing
        // and leaving the history tile blank.
        return LocalComicImageProvider(localComic).load(chunkEvents, checkStop);
      }
      if (history.type == ComicType.local) {
        // A local-type history entry whose comic is gone (deleted, or synced
        // from another device — local files never travel with WebDAV sync,
        // issue #139). There is no source to re-fetch a cover from; fail
        // cleanly instead of "Comic source not found".
        throw "Local comic not found.";
      }
      var comicSource =
          history.type.comicSource ?? (throw "Comic source not found.");
      try {
        var comic = await comicSource.loadComicInfo!(history.id);
        checkStop();
        final resolved = comic.data.cover;
        if (resolved.trim().isEmpty) {
          // A valid book can have no cover. Cache the same transparent
          // placeholder used by the grid instead of retrying the details.
          return await const CachedImageProvider(
            '',
          ).load(chunkEvents, checkStop);
        }
        if (url != resolved && history.cover == url) {
          HistoryManager().resolveMissingCover(
            history.id,
            history.type,
            url,
            resolved,
          );
          history.cover = resolved;
        }
        url = history.cover;
      } catch (e) {
        // 云盘漫画库重扫后条目 id 会变，旧历史记录可能已经找不到对应漫画。
        // 这种情况沿用已保存的封面地址，不要把源的错误抛到界面上。
        if (url.trim().isEmpty) rethrow;
      }
    }
    if (coverPixels != null && CloudGridCover.supports(history.type.sourceKey, url)) {
      final data = await CloudGridCover.load(url, history.type.sourceKey, history.id);
      checkStop();
      return data;
    }
    await for (var progress in ImageDownloader.loadThumbnail(
      url,
      history.type.sourceKey,
      history.id,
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
    throw "Error: Empty response body.";
  }

  @override
  Future<HistoryImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture(this);
  }

  @override
  String get key => "history${history.id}${history.type.value}"
      "${coverPixels == null ? '' : '@cover$coverPixels'}";

  /// [load] resolves a missing cover and writes it back to [History.cover]
  /// before downloading, so this matches what was actually fetched.
  @override
  String get diskCacheKey => ImageDownloader.thumbnailCacheKey(
    history.cover,
    history.type.sourceKey,
    history.id,
  );

  @override
  bool get cloudGrid => CloudGridCover.supports(history.type.sourceKey, history.cover);

  @override
  String? get fallbackUrl => history.cover;
}
