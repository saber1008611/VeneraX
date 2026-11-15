import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:venera/foundation/cache_manager.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/image_translation/rate_limiter.dart';
import 'package:venera/foundation/js_engine.dart';
import 'package:venera/foundation/consts.dart';
import 'package:venera/utils/translations.dart';
import 'package:venera/utils/file_type.dart';
import 'package:venera/utils/image.dart';
import 'package:venera/foundation/image_provider/avif_fallback.dart';
import 'package:venera/foundation/log.dart';

import 'app_dio.dart';
import 'image_load_queue.dart';

const _imageStreamIdleTimeout = Duration(seconds: 30);

/// 内置源（例如云盘漫画库、压缩包内页）会把不可直接请求的 key（`remote-zip:…`）
/// 交给 `loadBytes` 解码。若配置里没有 `loadBytes`，这个 key 不是 URL，
/// 直接请求只会得到 `builder error for url` 并刷满日志，所以先判断一次。
/// 有些源把协议相对地址（`//host/path`）自行拼成 `https:////host/path`，或者把
/// 目录和文件名用多余的斜杠连起来。这样的地址不会被当成合法 URL，请求会直接失败，
/// 所以先把协议后面的斜杠收拢成两个。
String _normalizeImageUrl(String url) {
  final value = url.trim();
  final match = RegExp(r'^(https?):/+').firstMatch(value);
  if (match != null) {
    return '${match.group(1)}://${value.substring(match.end)}';
  }
  if (value.startsWith('//')) {
    return 'https:$value';
  }
  return value;
}

bool _isFetchableImageUrl(String url) {
  final uri = Uri.tryParse(_normalizeImageUrl(url));
  return uri != null &&
      (uri.scheme == 'http' || uri.scheme == 'https') &&
      uri.host.isNotEmpty;
}

/// Loads image bytes for a built-in (Dart) source and cancels its work.
typedef ComicImageBytesLoader =
    Future<Uint8List> Function(CancelToken cancelToken);

/// rhttp only bounds connection setup, so a server that accepts the connection
/// but never answers would hang the request forever. Bound the header wait;
/// the body is bounded separately by [_imageStreamIdleTimeout].
const _imageResponseHeaderTimeout = Duration(seconds: 30);

@visibleForTesting
Future<Response<ResponseBody>> requestImageWithHeaderTimeout(
  AppDio dio,
  String url, {
  Object? data,
  Duration headerTimeout = _imageResponseHeaderTimeout,
}) async {
  final cancelToken = CancelToken();
  var timedOut = false;
  final timer = Timer(headerTimeout, () {
    timedOut = true;
    cancelToken.cancel();
  });
  try {
    return await dio.request<ResponseBody>(
      url,
      data: data,
      cancelToken: cancelToken,
    );
  } on DioException catch (e) {
    if (timedOut && e.type == DioExceptionType.cancel) {
      throw TimeoutException("No response from server", headerTimeout);
    }
    rethrow;
  } finally {
    timer.cancel();
  }
}

/// Whether [data] can be stored as a downloaded page. A source may answer 200
/// with an HTML error page or a truncated body.
bool isValidDownloadedImage(Uint8List data) {
  return data.length >= 100 && detectFileType(data).mime.startsWith('image/');
}

abstract class ImageDownloader {
  static const thumbnailCacheDuration = Duration(days: 90);

  /// Disk cache key for a thumbnail/cover. Callers that may need to evict a
  /// corrupted entry must build the key through this, not by hand: a key that
  /// differs from the one used to write makes eviction a no-op, and bad bytes
  /// then survive forever because [loadThumbnail] serves the cache first.
  static String thumbnailCacheKey(
    String url,
    String? sourceKey, [
    String? cid,
  ]) => "$url@$sourceKey${cid != null ? '@$cid' : ''}";

  /// Disk cache key for a comic page. Same contract as [thumbnailCacheKey].
  /// Deliberately excludes resize/translation state: those change the provider
  /// identity, not the bytes stored on disk.
  static String imageCacheKey(
    String imageKey,
    String? sourceKey,
    String cid,
    String eid,
  ) => "$imageKey@$sourceKey@$cid@$eid";

  static Stream<ImageDownloadProgress> loadThumbnail(
    String url,
    String? sourceKey, [
    String? cid,
  ]) async* {
    // 没有封面时上游会传空字符串。若照原样交给源去拼地址，会拼出服务器根目录
    // （例如 WebDAV 的 `/dav/`）并拿到 405，日志里全是噪音，因此直接跳过。
    if (url.trim().isEmpty) return;

    // Apply AVIF fallback if this URL previously failed to decode.
    url = AvifFallbackRegistry.instance.applyFallback(url);

    // A locally stored cover (a collection's custom cover, or one borrowed from
    // a downloaded member) can't go through the HTTP client: it rejects the
    // file scheme, which failed the whole download task (#206).
    if (url.startsWith('file://')) {
      var file = File(url.substring(7));
      if (!await file.exists()) {
        throw "Cover file not found".tl;
      }
      var data = await file.readAsBytes();
      yield ImageDownloadProgress(
        currentBytes: data.length,
        totalBytes: data.length,
        imageBytes: data,
      );
      return;
    }

    final cacheKey = thumbnailCacheKey(url, sourceKey, cid);
    final cache = await CacheManager().findCache(
      cacheKey,
      thumbnailCacheDuration.inMilliseconds,
    );

    if (cache != null) {
      var data = await cache.readAsBytes();
      yield ImageDownloadProgress(
        currentBytes: data.length,
        totalBytes: data.length,
        imageBytes: data,
      );
      return;
    }

    var configs = <String, dynamic>{};
    ComicSource? comicSource;
    if (sourceKey != null) {
      comicSource = ComicSource.find(sourceKey);
      configs =
          (await comicSource?.getThumbnailLoadingConfig?.call(url, cid)) ?? {};
    }
    configs['headers'] ??= {};
    if (configs['headers']['user-agent'] == null &&
        configs['headers']['User-Agent'] == null) {
      configs['headers']['user-agent'] = webUA;
    }
    final loadBytes = configs['loadBytes'] as ComicImageBytesLoader?;

    if (loadBytes == null &&
        ((configs['url'] as String?) ?? url).startsWith('cover.') &&
        sourceKey != null) {
      if (comicSource != null) {
        var comicInfo = await comicSource.loadComicInfo!(cid!);
        yield* loadThumbnail(comicInfo.data.cover, sourceKey);
        return;
      }
    }

    final normalizedUrl = _normalizeImageUrl((configs['url'] as String?) ?? url);
    if (loadBytes == null && !_isFetchableImageUrl(normalizedUrl)) {
      Log.info(
        "图片",
        "缩略图地址无法直接请求，已跳过：$normalizedUrl",
      );
      return;
    }

    var buffer = <int>[];
    if (loadBytes != null) {
      buffer = await loadBytes(CancelToken());
    } else {
      var dio = AppDio(
        BaseOptions(
          headers: Map<String, dynamic>.from(configs['headers']),
          method: configs['method'] ?? 'GET',
          responseType: ResponseType.stream,
          extra: const {'allowImageHttp3Fallback': true},
        ),
      );

      String requestUrl = normalizedUrl;
      var req = await requestImageWithHeaderTimeout(
        dio,
        requestUrl,
        data: configs['data'],
      );
      var stream = req.data?.stream ?? (throw "Error: Empty response body.");
      int? expectedBytes = req.data!.contentLength;
      if (expectedBytes == -1) {
        expectedBytes = null;
      }
      await for (var data in stream.timeout(_imageStreamIdleTimeout)) {
        buffer.addAll(data);
        if (expectedBytes != null) {
          yield ImageDownloadProgress(
            currentBytes: buffer.length,
            totalBytes: expectedBytes,
          );
        }
      }
    }

    // Matches the comic-image path below: an async hook must be awaited, and an
    // unchecked return would cache a Future/JS object as if it were image bytes.
    if (configs['onResponse'] is JSInvokable) {
      dynamic result = (configs['onResponse'] as JSInvokable)([
        Uint8List.fromList(buffer),
      ]);
      if (result is Future) {
        result = await result;
      }
      if (result is List<int>) {
        buffer = result;
      } else {
        throw "Error: Invalid onResponse result.";
      }
      (configs['onResponse'] as JSInvokable).free();
    }

    await CacheManager().writeCache(
      cacheKey,
      buffer,
      thumbnailCacheDuration.inMilliseconds,
    );
    yield ImageDownloadProgress(
      currentBytes: buffer.length,
      totalBytes: buffer.length,
      imageBytes: Uint8List.fromList(buffer),
    );
  }

  static final _loadingImages =
      <String, _StreamWrapper<ImageDownloadProgress>>{};

  /// Cancel all loading images.
  static void cancelAllLoadingImages() {
    for (var wrapper in _loadingImages.values) {
      wrapper.cancel();
    }
    _loadingImages.clear();
  }

  /// Load a comic image from the network or cache.
  /// The function will prevent multiple requests for the same image.
  static Stream<ImageDownloadProgress> loadComicImage(
    String imageKey,
    String? sourceKey,
    String cid,
    String eid, {
    void Function(Duration? retryAfter)? onRateLimited,
    int priority = ImageLoadQueue.page,
  }) {
    final cacheKey = imageCacheKey(imageKey, sourceKey, cid, eid);
    if (_loadingImages.containsKey(cacheKey)) {
      return _loadingImages[cacheKey]!.stream;
    }
    final stream = _StreamWrapper<ImageDownloadProgress>(
      _loadComicImage(
        imageKey,
        sourceKey,
        cid,
        eid,
        false,
        onRateLimited,
        priority,
      ),
      (wrapper) {
        _loadingImages.remove(cacheKey);
      },
      isReplayable: (progress) => progress.imageBytes != null,
    );
    _loadingImages[cacheKey] = stream;
    return stream.stream;
  }

  static Stream<ImageDownloadProgress> loadComicImageUnwrapped(
    String imageKey,
    String? sourceKey,
    String cid,
    String eid, {
    bool forDownload = false,
  }) {
    return _loadComicImage(
      imageKey,
      sourceKey,
      cid,
      eid,
      forDownload,
      null,
      ImageLoadQueue.preload,
    );
  }

  static Stream<ImageDownloadProgress> _loadComicImage(
    String imageKey,
    String? sourceKey,
    String cid,
    String eid, [
    bool forDownload = false,
    void Function(Duration? retryAfter)? onRateLimited,
    int priority = ImageLoadQueue.page,
  ]) async* {
    // Apply AVIF fallback if this URL previously failed to decode.
    imageKey = AvifFallbackRegistry.instance.applyFallback(imageKey);

    final cacheKey = imageCacheKey(imageKey, sourceKey, cid, eid);
    final cache = await CacheManager().findCache(cacheKey);

    if (cache != null) {
      var data = await cache.readAsBytes();
      if (forDownload && !isValidDownloadedImage(data)) {
        // A poisoned entry (e.g. a cached HTML error page) would otherwise be
        // served to every download retry. Drop it and fetch from the network.
        await CacheManager().delete(cacheKey);
      } else {
        yield ImageDownloadProgress(
          currentBytes: data.length,
          totalBytes: data.length,
          imageBytes: data,
        );
        // A download reuses an already-cached image instead of re-fetching it,
        // and never re-caches (avoids double-writing the bytes to disk and
        // evicting the reader's prefetch cache) — see #4 / #17.
        if (forDownload) return;
      }
    }

    Future<Map<String, dynamic>?> Function()? onLoadFailed;

    var configs = <String, dynamic>{};
    if (sourceKey != null) {
      var comicSource = ComicSource.find(sourceKey);
      configs =
          (await comicSource!.getImageLoadingConfig?.call(
            imageKey,
            cid,
            eid,
          )) ??
          {};
    }
    var retryLimit = 5;
    var netRetries = 3;
    if (configs['loadBytes'] == null &&
        !_isFetchableImageUrl((configs['url'] as String?) ?? imageKey)) {
      Log.error(
        "图片",
        "图片地址无法直接请求，已跳过：${(configs['url'] as String?) ?? imageKey}",
      );
      return;
    }
    while (true) {
      // Hold a slot for the request: the page on screen must not queue behind
      // the preload window, and a burst of requests is what makes a site
      // rate-limit one of them and retry it seconds later.
      final slot = ImageLoadQueue.request(priority);
      try {
        await slot.ready;
        configs['headers'] ??= {'user-agent': webUA};

        if (configs['onLoadFailed'] is JSInvokable) {
          onLoadFailed = () async {
            dynamic result = (configs['onLoadFailed'] as JSInvokable)([]);
            if (result is Future) {
              result = await result;
            }
            if (result is! Map<String, dynamic>) return null;
            return result;
          };
        }

        // A built-in (Dart) source may hand over the bytes directly, e.g. a page
        // inside a remote archive, whose image key is not a fetchable URL.
        final loadBytes = configs['loadBytes'] as ComicImageBytesLoader?;
        var buffer = <int>[];
        if (loadBytes != null) {
          buffer = await loadBytes(CancelToken());
        } else {
          var dio = AppDio(
            BaseOptions(
              headers: configs['headers'],
              method: configs['method'] ?? 'GET',
              responseType: ResponseType.stream,
              extra: const {'allowImageHttp3Fallback': true},
            ),
          );

          var req = await requestImageWithHeaderTimeout(
            dio,
            _normalizeImageUrl(configs['url'] ?? imageKey),
            data: configs['data'],
          );
          var stream =
              req.data?.stream ?? (throw "Error: Empty response body.");
          int? expectedBytes = req.data!.contentLength;
          if (expectedBytes == -1) {
            expectedBytes = null;
          }
          await for (var data in stream.timeout(_imageStreamIdleTimeout)) {
            buffer.addAll(data);
            yield ImageDownloadProgress(
              currentBytes: buffer.length,
              totalBytes: expectedBytes,
            );
          }
        }

        if (configs['onResponse'] is JSInvokable) {
          dynamic result = (configs['onResponse'] as JSInvokable)([
            Uint8List.fromList(buffer),
          ]);
          if (result is Future) {
            result = await result;
          }
          if (result is List<int>) {
            buffer = result;
          } else {
            throw "Error: Invalid onResponse result.";
          }
          (configs['onResponse'] as JSInvokable).free();
        }

        Uint8List data;
        if (buffer is Uint8List) {
          data = buffer;
        } else {
          data = Uint8List.fromList(buffer);
          buffer.clear();
        }

        if (configs['modifyImage'] != null) {
          var newData = await modifyImageWithScript(
            data,
            configs['modifyImage'],
          );
          data = newData;
        }

        if (!forDownload) {
          await CacheManager().writeCache(cacheKey, data);
        }
        yield ImageDownloadProgress(
          currentBytes: data.length,
          totalBytes: data.length,
          imageBytes: data,
        );
        return;
      } catch (e) {
        // The load was abandoned while it waited for a slot; nothing to retry.
        if (e is ImageLoadCancelled) rethrow;
        // The source's own recovery hook takes priority over the generic
        // net-retry below: onLoadFailed is how a source re-signs / refreshes an
        // expired image URL, which typically surfaces as a 403/401 (a
        // clientError). Letting the classifier fast-fail those before the hook
        // ran would silently break every source that relies on URL refresh, so
        // the hook gets first crack at ANY error — the original behavior.
        if (retryLimit >= 0 && onLoadFailed != null) {
          var newConfig = await onLoadFailed();
          (configs['onLoadFailed'] as JSInvokable).free();
          onLoadFailed = null;
          if (newConfig == null) {
            rethrow;
          }
          configs = newConfig;
          retryLimit--;
          continue;
        }
        // A hook exists but its retry budget is spent: rethrow, matching the
        // original behavior. (Falling through to net-retry here would re-free
        // and re-wrap the hook's JSInvokable across loops.)
        if (onLoadFailed != null) {
          rethrow;
        }
        // No source-provided recovery: retry transient/rate-limited errors a
        // bounded number of times with backoff (429/503/网络抖动/5xx). This is
        // the only retry chance for sources without an onLoadFailed hook.
        var status = e is DioException ? e.response?.statusCode : null;
        var cls = status != null
            ? classifyStatus(status)
            : HttpErrorClass.transient;
        if ((cls == HttpErrorClass.rateLimited ||
                cls == HttpErrorClass.transient) &&
            netRetries > 0) {
          netRetries--;
          Duration? ra;
          if (cls == HttpErrorClass.rateLimited) {
            ra = e is DioException
                ? parseRetryAfter(e.response?.headers.value('retry-after'))
                : null;
            onRateLimited?.call(ra);
          }
          await Future.delayed(backoff(2 - netRetries, retryAfter: ra));
          continue;
        }
        // 4xx（非 429）或重试次数耗尽：重试无益，快速失败。
        rethrow;
      } finally {
        ImageLoadQueue.cancel(slot);
        if (onLoadFailed != null) {
          (configs['onLoadFailed'] as JSInvokable).free();
        }
      }
    }
  }
}

/// A wrapper class for a stream that
/// allows multiple listeners to listen to the same stream.
class _StreamWrapper<T> {
  final Stream<T> _stream;

  final List<StreamController> controllers = [];

  final void Function(_StreamWrapper<T> wrapper) onClosed;

  final bool Function(T data)? isReplayable;

  bool isClosed = false;

  bool _hasReplayableData = false;

  late T _replayableData;

  _StreamWrapper(this._stream, this.onClosed, {this.isReplayable}) {
    _listen();
  }

  void _listen() async {
    try {
      await for (var data in _stream) {
        if (isClosed) {
          break;
        }
        if (isReplayable?.call(data) ?? false) {
          _replayableData = data;
          _hasReplayableData = true;
        }
        for (var controller in controllers) {
          if (!controller.isClosed) {
            controller.add(data);
          }
        }
      }
    } catch (e) {
      for (var controller in controllers) {
        if (!controller.isClosed) {
          controller.addError(e);
        }
      }
    } finally {
      for (var controller in controllers) {
        if (!controller.isClosed) {
          controller.close();
        }
      }
    }
    controllers.clear();
    isClosed = true;
    onClosed(this);
  }

  Stream<T> get stream {
    if (isClosed) {
      throw Exception('Stream is closed');
    }
    var controller = StreamController<T>();
    controllers.add(controller);
    controller.onCancel = () {
      controllers.remove(controller);
    };
    if (_hasReplayableData) {
      controller.add(_replayableData);
    }
    return controller.stream;
  }

  void cancel() {
    for (var controller in controllers) {
      controller.close();
    }
    controllers.clear();
    isClosed = true;
  }
}

class ImageDownloadProgress {
  final int currentBytes;

  final int? totalBytes;

  final Uint8List? imageBytes;

  const ImageDownloadProgress({
    required this.currentBytes,
    required this.totalBytes,
    this.imageBytes,
  });
}
