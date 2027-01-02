import 'dart:async';
import 'package:venera/foundation/download_cbz.dart';
import 'dart:io';
import 'dart:typed_data';

import 'remote_storage/remote_read_scheduler.dart';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:venera/foundation/cache_manager.dart';
import 'package:venera/foundation/cover_store.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/image_translation/rate_limiter.dart';
import 'package:venera/foundation/js_engine.dart';
import 'package:venera/foundation/consts.dart';
import 'package:venera/foundation/perf_probe.dart';
import 'package:venera/utils/translations.dart';
import 'package:venera/utils/file_type.dart';
import 'package:venera/utils/image.dart';
import 'package:venera/foundation/image_provider/avif_fallback.dart';
import 'package:venera/foundation/log.dart';

import 'app_dio.dart';
import 'app_dio_io.dart' show sharedIOImageAdapter, resolveRequestDns;
import 'browser_session.dart';
import 'image_load_queue.dart';
import 'proxy.dart' show getProxy;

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

/// How much body data to accumulate before reporting progress again. Every
/// report crosses the isolate boundary and rebuilds the page widget, so one
/// report per network chunk made the UI thread chew through dozens of rebuilds
/// in a single burst for each image.
const _imageProgressStep = 64 * 1024;

/// Short, log-safe label for a page request.
///
/// Reader IO diagnostics need to tell one page from another without dumping a
/// signed URL (which may be very long and contain query credentials) into the
/// log on every load.
String _readerIOTraceLabel(String imageKey) {
  const maxLength = 48;
  final value = imageKey.replaceAll(RegExp(r'\s+'), ' ').trim();
  return value.length <= maxLength
      ? value
      : '...${value.substring(value.length - maxLength)}';
}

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
    // The timer above only *asks* rhttp to cancel, and rhttp treats that as
    // best effort: a request wedged in connect can ignore it and never
    // complete. The hard timeout is what actually frees the caller — and with
    // it the ImageLoadQueue slot, which is what turned a few wedged requests
    // into every image of every source spinning forever.
    return await dio
        .request<ResponseBody>(url, data: data, cancelToken: cancelToken)
        .timeout(
          headerTimeout + const Duration(seconds: 5),
          onTimeout: () {
            timedOut = true;
            cancelToken.cancel();
            throw TimeoutException("No response from server", headerTimeout);
          },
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
  /// Disk cache key for a thumbnail/cover. Callers that may need to evict a
  /// corrupted entry must build the key through this, not by hand: a key that
  /// differs from the one used to write makes eviction a no-op, and bad bytes
  /// then survive forever because [loadThumbnail] serves the cache first.
  static String thumbnailCacheKey(
    String url,
    String? sourceKey, [
    String? cid,
  ]) => "${CoverStore.prefix}$url@$sourceKey${cid != null ? '@$cid' : ''}";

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
    bool cacheOriginal = true,
    bool reportProgress = true,
  ]) async* {
    // 没有封面时上游会传空字符串。若照原样交给源去拼地址，会拼出服务器根目录
    // （例如 WebDAV 的 `/dav/`）并拿到 405，日志里全是噪音，因此直接跳过。
    if (url.trim().isEmpty) return;

    if (url.startsWith(DownloadCbz.prefix)) {
      final data = await DownloadCbz.read(url);
      yield ImageDownloadProgress(
        currentBytes: data.length,
        totalBytes: data.length,
        imageBytes: data,
      );
      return;
    }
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
    final manager = CacheManager();
    final generation = manager.coverGeneration;
    final cache = await manager.findCache(cacheKey);
    if (cache != null) {
      try {
        final data = await cache.readAsBytes();
        yield ImageDownloadProgress(
          currentBytes: data.length,
          totalBytes: data.length,
          imageBytes: data,
        );
        return;
      } on FileSystemException {
        // The user may have cleared covers between lookup and read.
      }
    }

    var configs = <String, dynamic>{};
    ComicSource? comicSource;
    final priority = RemoteReadContext(
      priority: cacheOriginal
          ? RemoteReadPriority.cover
          : RemoteReadPriority.backgroundCover,
    );
    if (sourceKey != null) {
      comicSource = ComicSource.find(sourceKey);
      configs =
          (await priority.run(
            () => comicSource?.getThumbnailLoadingConfig?.call(url, cid),
          )) ??
          {};
    }
    configs['headers'] ??= {};
    if (configs['headers']['user-agent'] == null &&
        configs['headers']['User-Agent'] == null) {
      configs['headers']['user-agent'] = webUA;
    }
    // Covers use the same per-source opt-in as comic pages. Consume the
    // internal marker before it reaches the wire, and keep sources which do
    // not opt in on their existing transport.
    final thumbnailHeaders = Map<String, dynamic>.from(
      configs['headers'] as Map,
    );
    final thumbnailCertificate = configs['clientCertificate'];
    final thumbnailKey = configs['clientKey'];
    final thumbnailHasCertificate =
        thumbnailCertificate is String &&
        thumbnailCertificate.trim().isNotEmpty;
    final thumbnailHasKey =
        thumbnailKey is String && thumbnailKey.trim().isNotEmpty;
    if (thumbnailHasCertificate != thumbnailHasKey) {
      throw ArgumentError(
        'clientCertificate and clientKey must be supplied together',
      );
    }
    final thumbnailMtls = thumbnailHasCertificate && thumbnailHasKey;
    final thumbnailUseDartIo =
        thumbnailHeaders.remove('http_client') == 'dart:io';
    configs['headers'] = thumbnailHeaders;
    final loadBytes = configs['loadBytes'] as ComicImageBytesLoader?;

    if (loadBytes == null &&
        ((configs['url'] as String?) ?? url).startsWith('cover.') &&
        sourceKey != null) {
      if (comicSource != null) {
        var comicInfo = await comicSource.loadComicInfo!(cid!);
        yield* loadThumbnail(
          comicInfo.data.cover,
          sourceKey,
          null,
          cacheOriginal,
          reportProgress,
        );
        return;
      }
    }

    final normalizedUrl = _normalizeImageUrl(
      (configs['url'] as String?) ?? url,
    );
    if (loadBytes == null && !_isFetchableImageUrl(normalizedUrl)) {
      Log.info("图片", "缩略图地址无法直接请求，已跳过：$normalizedUrl");
      return;
    }

    List<int> buffer;
    final browserCover = BrowserSession.cover(normalizedUrl);
    if (browserCover != null) {
      buffer = browserCover;
    } else if (loadBytes != null) {
      buffer = await priority.run(() => loadBytes(CancelToken()));
    } else {
      final extra = <String, dynamic>{'allowImageHttp3Fallback': true};
      if (configs['dnsFallback'] is Map) {
        extra['dnsFallback'] = configs['dnsFallback'];
      }
      if (configs['preferHttp3'] == true) extra['preferHttp3'] = true;
      if (configs['dohFallback'] == true) {
        extra['dohFallback'] = true;
      }
      if (!thumbnailUseDartIo && thumbnailMtls) {
        extra['clientCertificate'] = thumbnailCertificate;
        extra['clientKey'] = thumbnailKey;
      }
      var dio = AppDio(
        BaseOptions(
          headers: thumbnailHeaders,
          method: configs['method'] ?? 'GET',
          responseType: ResponseType.stream,
          extra: extra,
        ),
      );
      if (thumbnailUseDartIo) {
        // A cover grid can request dozens of thumbnails at once. Reuse one
        // pool instead of building a separate transport for every cover.
        final proxy = await getProxy();
        final extraDns = await resolveRequestDns(
          Uri.tryParse(normalizedUrl)?.host,
          proxy,
          extra,
        );
        dio.httpClientAdapter = sharedIOImageAdapter(
          proxy: proxy,
          extraOverrides: extraDns?.isEmpty == true ? null : extraDns,
          clientCertificate: thumbnailMtls ? thumbnailCertificate : null,
          clientKey: thumbnailMtls ? thumbnailKey : null,
        );
      }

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
      // Keep typed network chunks until the one contiguous buffer needed
      // by the decoder. A grid consumes only the final image.
      final chunks = BytesBuilder(copy: false);
      await for (final data in stream.timeout(_imageStreamIdleTimeout)) {
        chunks.add(data);
        if (reportProgress && expectedBytes != null) {
          yield ImageDownloadProgress(
            currentBytes: chunks.length,
            totalBytes: expectedBytes,
          );
        }
      }
      buffer = chunks.takeBytes();
    }

    // Matches the comic-image path below: an async hook must be awaited, and an
    // unchecked return would cache a Future/JS object as if it were image bytes.
    if (configs['onResponse'] is JSInvokable) {
      dynamic result = (configs['onResponse'] as JSInvokable)([
        buffer is Uint8List ? buffer : Uint8List.fromList(buffer),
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

    if (cacheOriginal && generation == manager.coverGeneration) {
      await manager.writeCache(cacheKey, buffer);
    }
    yield ImageDownloadProgress(
      currentBytes: buffer.length,
      totalBytes: buffer.length,
      imageBytes: buffer is Uint8List ? buffer : Uint8List.fromList(buffer),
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
    final existing = _loadingImages[cacheKey];
    if (existing != null) {
      if (priority == ImageLoadQueue.page) existing.pageRead.promote();
      return existing.stream;
    }
    final read = _PageRead(priority);
    final stream = _StreamWrapper<ImageDownloadProgress>(
      _loadComicImage(
        imageKey,
        sourceKey,
        cid,
        eid,
        false,
        onRateLimited,
        read,
      ),
      (wrapper) {
        if (identical(_loadingImages[cacheKey], wrapper)) {
          _loadingImages.remove(cacheKey);
        }
      },
      pageRead: read,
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
      _PageRead(ImageLoadQueue.preload),
    );
  }

  static Stream<ImageDownloadProgress> _loadComicImage(
    String imageKey,
    String? sourceKey,
    String cid,
    String eid,
    bool forDownload,
    void Function(Duration? retryAfter)? onRateLimited,
    _PageRead read,
  ) async* {
    final traceStarted = DateTime.now();
    if (imageKey.startsWith(DownloadCbz.prefix)) {
      final data = await DownloadCbz.read(imageKey);
      yield ImageDownloadProgress(
        currentBytes: data.length,
        totalBytes: data.length,
        imageBytes: data,
      );
      return;
    }
    // Apply AVIF fallback if this URL previously failed to decode.
    imageKey = AvifFallbackRegistry.instance.applyFallback(imageKey);

    final cacheKey = imageCacheKey(imageKey, sourceKey, cid, eid);
    final traceLabel = _readerIOTraceLabel(imageKey);
    final lookupStarted = DateTime.now();
    final cache = await CacheManager().findCache(cacheKey);
    final lookupMs = DateTime.now().difference(lookupStarted).inMilliseconds;
    PerfProbe.mark('io.lookup');

    if (cache != null) {
      final readStarted = DateTime.now();
      var data = await cache.readAsBytes();
      final readMs = DateTime.now().difference(readStarted).inMilliseconds;
      PerfProbe.mark('io.read');
      if (forDownload && !isValidDownloadedImage(data)) {
        // A poisoned entry (e.g. a cached HTML error page) would otherwise be
        // served to every download retry. Drop it and fetch from the network.
        await CacheManager().delete(cacheKey);
        Log.info(
          'ReaderIO',
          'source=disk-invalid eid=$eid image=$traceLabel '
              'lookupMs=$lookupMs readMs=$readMs bytes=${data.length}',
        );
      } else {
        Log.info(
          'ReaderIO',
          'source=disk eid=$eid image=$traceLabel lookupMs=$lookupMs '
              'readMs=$readMs totalMs=${DateTime.now().difference(traceStarted).inMilliseconds} '
              'bytes=${data.length} forDownload=$forDownload',
        );
        yield ImageDownloadProgress(
          currentBytes: data.length,
          totalBytes: data.length,
          imageBytes: data,
        );
        // findCache already rejects expired pages. The shared stream keeps
        // draining after the reader takes its first result, so falling through
        // here would fetch and rewrite the same page on every cache hit.
        return;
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
      Duration? retryDelay;
      final waitStart = DateTime.now();
      var slotWaitMs = 0;
      final slot = read.slot = ImageLoadQueue.request(read.priority);
      try {
        // Bounded: when all four slots sit in long timeouts, waiting here
        // forever is what turned a slow host into a reader that spins on every
        // page of every source with no error at all. Give up instead, so the
        // page shows its retry button.
        await slot.ready.timeout(
          const Duration(seconds: 60),
          onTimeout: () => throw const ImageLoadCancelled(),
        );
        final waitedMs = DateTime.now().difference(waitStart).inMilliseconds;
        slotWaitMs = waitedMs;
        if (waitedMs > 3000) {
          Log.info(
            "图片",
            "排队 ${waitedMs}ms 才拿到槽（在途 ${ImageLoadQueue.running}"
                "（页 ${ImageLoadQueue.runningPage} / 预载 ${ImageLoadQueue.runningPreload}），"
                "排队 ${ImageLoadQueue.pending}"
                "（页 ${ImageLoadQueue.pendingPage} / 预载 ${ImageLoadQueue.pendingPreload}））："
                "$imageKey",
          );
        }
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
        final fetchStarted = DateTime.now();
        final loadBytes = configs['loadBytes'] as ComicImageBytesLoader?;
        Uint8List bytes;
        if (loadBytes != null) {
          bytes = await read.remote.run(() => loadBytes(CancelToken()));
        } else {
          final requestUrl = _normalizeImageUrl(
            (configs['url'] ?? imageKey) as String,
          );
          final headers = Map<String, dynamic>.from(configs['headers'] as Map);
          final clientCertificate = configs['clientCertificate'];
          final clientKey = configs['clientKey'];
          final hasCertificate =
              clientCertificate is String &&
              clientCertificate.trim().isNotEmpty;
          final hasKey = clientKey is String && clientKey.trim().isNotEmpty;
          if (hasCertificate != hasKey) {
            throw ArgumentError(
              'clientCertificate and clientKey must be supplied together',
            );
          }
          final useMtls = hasCertificate && hasKey;
          // A source can opt in to dart:io per image with
          // `http_client: dart:io`. The marker is consumed here and never
          // forwarded. Other sources keep the existing rhttp path.
          final useDartIo = headers.remove('http_client') == 'dart:io';
          final extra = <String, dynamic>{'allowImageHttp3Fallback': true};
          if (configs['dnsFallback'] is Map) {
            extra['dnsFallback'] = configs['dnsFallback'];
          }
          if (configs['preferHttp3'] == true) extra['preferHttp3'] = true;
          if (configs['dohFallback'] == true) {
            extra['dohFallback'] = true;
          }
          if (!useDartIo && useMtls) {
            extra['clientCertificate'] = clientCertificate;
            extra['clientKey'] = clientKey;
          }
          var dio = AppDio(
            BaseOptions(
              headers: headers,
              method: configs['method'] ?? 'GET',
              responseType: ResponseType.stream,
              extra: extra,
            ),
          );
          if (useDartIo) {
            final proxy = await getProxy();
            final extraDns = await resolveRequestDns(
              Uri.tryParse(requestUrl)?.host,
              proxy,
              extra,
            );
            dio.httpClientAdapter = sharedIOImageAdapter(
              proxy: proxy,
              extraOverrides: extraDns?.isEmpty == true ? null : extraDns,
              clientCertificate: useMtls ? clientCertificate : null,
              clientKey: useMtls ? clientKey : null,
            );
          }

          var req = await requestImageWithHeaderTimeout(
            dio,
            requestUrl,
            data: configs['data'],
          );
          var stream =
              req.data?.stream ?? (throw "Error: Empty response body.");
          int? expectedBytes = req.data!.contentLength;
          if (expectedBytes == -1) {
            expectedBytes = null;
          }
          // BytesBuilder copies each chunk into the growing buffer in bulk. The
          // old `List<int>.addAll` grew a boxed list element by element
          // (List._grow, _TypedListIterator, Uint8List.[]=), which simpleperf
          // showed as the largest single Dart cost on the UI thread while pages
          // were downloading.
          final builder = BytesBuilder(copy: false);
          var reported = 0;
          await for (var data in stream.timeout(_imageStreamIdleTimeout)) {
            builder.add(data);
            // Reporting every network chunk rebuilt the page widget dozens of
            // times per image, in one burst on the UI thread. Report in coarse
            // steps instead; the finished bytes arrive with the image itself.
            if (builder.length - reported >= _imageProgressStep) {
              reported = builder.length;
              yield ImageDownloadProgress(
                currentBytes: reported,
                totalBytes: expectedBytes,
              );
            }
          }
          bytes = builder.takeBytes();
        }

        if (configs['onResponse'] is JSInvokable) {
          dynamic result = (configs['onResponse'] as JSInvokable)([
            Uint8List.fromList(bytes),
          ]);
          if (result is Future) {
            result = await result;
          }
          if (result is List<int>) {
            bytes = result is Uint8List ? result : Uint8List.fromList(result);
          } else {
            throw "Error: Invalid onResponse result.";
          }
          (configs['onResponse'] as JSInvokable).free();
        }

        Uint8List data = bytes;

        if (configs['modifyImage'] != null) {
          var newData = await modifyImageWithScript(
            data,
            configs['modifyImage'],
          );
          data = newData;
        }

        final fetchMs = DateTime.now().difference(fetchStarted).inMilliseconds;
        final writeStarted = DateTime.now();
        if (!forDownload) {
          await CacheManager().writeCache(cacheKey, data);
        }
        final writeMs = DateTime.now().difference(writeStarted).inMilliseconds;
        Log.info(
          'ReaderIO',
          'source=network eid=$eid image=$traceLabel waitMs=$slotWaitMs '
              'fetchMs=$fetchMs writeMs=$writeMs '
              'totalMs=${DateTime.now().difference(traceStarted).inMilliseconds} '
              'bytes=${data.length} priority=${read.priority} forDownload=$forDownload',
        );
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
          retryDelay = backoff(2 - netRetries, retryAfter: ra);
        } else {
          // 4xx（非 429）或重试次数耗尽：重试无益，快速失败。
          Log.info(
            "图片",
            "加载失败，已放弃重试：${(configs['url'] as String?) ?? imageKey}"
                "（$e）",
          );
          rethrow;
        }
      } finally {
        final tookMs = DateTime.now().difference(waitStart).inMilliseconds;
        if (tookMs > 3000) {
          Log.info(
            "图片",
            "一次取图耗时 ${tookMs}ms（排队 ${slotWaitMs}ms + 网络 "
                "${tookMs - slotWaitMs}ms；在途 ${ImageLoadQueue.running}"
                "（页 ${ImageLoadQueue.runningPage} / 预载 ${ImageLoadQueue.runningPreload}），"
                "排队 ${ImageLoadQueue.pending}"
                "（页 ${ImageLoadQueue.pendingPage} / 预载 ${ImageLoadQueue.pendingPreload}））："
                "$imageKey",
          );
        }
        ImageLoadQueue.cancel(slot);
        if (onLoadFailed != null) {
          (configs['onLoadFailed'] as JSInvokable).free();
        }
      }
      // The slot is released before the wait. A rate-limited or flaky host must
      // not pin one of the four global slots for the whole backoff (up to 32s):
      // a handful of such requests starve every other image in the app, and the
      // reader then shows a spinner on every page of every source until their
      // retry budgets run out.
      await Future.delayed(retryDelay);
    }
  }
}

/// A wrapper class for a stream that
/// allows multiple listeners to listen to the same stream.
class _PageRead {
  _PageRead(this.priority)
    : remote = RemoteReadContext(
        priority: priority == ImageLoadQueue.page
            ? RemoteReadPriority.foreground
            : RemoteReadPriority.preload,
      );

  int priority;
  final RemoteReadContext remote;
  Slot? slot;

  void promote() {
    priority = ImageLoadQueue.page;
    remote.promote(RemoteReadPriority.foreground);
    final current = slot;
    if (current != null) ImageLoadQueue.promote(current);
  }
}

class _StreamWrapper<T> {
  final _PageRead pageRead;
  final Stream<T> _stream;

  final List<StreamController> controllers = [];

  final void Function(_StreamWrapper<T> wrapper) onClosed;

  final bool Function(T data)? isReplayable;

  bool isClosed = false;

  bool _hasReplayableData = false;

  late T _replayableData;

  _StreamWrapper(
    this._stream,
    this.onClosed, {
    required this.pageRead,
    this.isReplayable,
  }) {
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
