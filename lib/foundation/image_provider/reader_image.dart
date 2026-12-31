import 'dart:async';
import 'package:venera/foundation/download_cbz.dart';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:venera/foundation/image_enhance/acnet_upscaler.dart';
import 'package:venera/foundation/image_translation/translation_config.dart';
import 'package:venera/foundation/image_translation/translation_service.dart';
import 'package:venera/foundation/js_engine.dart';
import 'package:venera/foundation/perf_probe.dart';
import 'package:venera/network/image_load_queue.dart';
import 'package:venera/network/images.dart';
import 'package:venera/utils/io.dart';
import 'package:venera/utils/translations.dart';
import 'base_image_provider.dart';
import 'reader_image.dart' as image_provider;
import 'package:venera/foundation/appdata.dart';

/// Resolves the reader's translated variant without coupling the decision to
/// image loading. A non-null result is displayed immediately; otherwise a
/// ready local engine may continue the existing background translation path.
@visibleForTesting
Future<Uint8List?> resolveReaderTranslation({
  required Future<Uint8List?> Function() renderStored,
  required bool isEngineReady,
  required VoidCallback schedule,
}) async {
  final rendered = await renderStored();
  if (rendered != null) {
    return rendered;
  }
  if (isEngineReady) {
    schedule();
  }
  return null;
}

class ReaderImageProvider
    extends BaseImageProvider<image_provider.ReaderImageProvider> {
  /// Image provider for normal image.
  const ReaderImageProvider(
    this.imageKey,
    this.sourceKey,
    this.cid,
    this.eid,
    this.page, {
    this.enableResize = false,
    this.decodeMaxWidth = 0,
    this.translationKey,
    this.legacyTranslationKey,
    this.translationConfig,
    this.translated = false,
    this.storedOnly = false,
    this.letteringVariant,
    this.translationAttempt = 0,
    this.translationSession,
    this.comicTitle = '',
    this.comicCover = '',
    this.chapterTitle = '',
    this.enhanceStamp = 0,
    this.preferRaw = false,
    this.queueEnhancement = false,
    this.enhancementSession,
    this.enhancementVariant = '',
    this.previewMaxPixels = 0,
  });

  final String imageKey;

  final String? sourceKey;

  final String cid;

  final String eid;

  final int page;

  /// Cache key of the offline-translated variant of this page, or null when
  /// translation is off. When set, a cached or synced stored translation is
  /// shown before falling back to the original and background translation.
  final String? translationKey;

  /// The key this page's translation was stored under before [translationKey]
  /// switched to the page ordinal. Non-null only while [imageKey] is the one
  /// that wrote it, which is what makes the older row addressable at all.
  final String? legacyTranslationKey;

  /// This comic's own language pair + text-removal mode. Non-null exactly when
  /// [translationKey] is.
  final TranslationConfig? translationConfig;

  /// Whether the translated page is already known to exist. Only used to
  /// change the provider identity so the reader can swap the image in place
  /// once a background translation completes.
  final bool translated;
  final bool storedOnly;
  final String? letteringVariant;
  final int translationAttempt;
  final ReaderTranslationSession? translationSession;

  String get enhancementKey => letteringVariant == null
      ? diskCacheKey
      : '$diskCacheKey@$letteringVariant';
  bool get awaitingTranslation => translationKey != null && !translated;

  final String comicTitle;
  final String comicCover;
  final String chapterTitle;

  /// Version of this page's super-resolution result (0 before it exists).
  ///
  /// Part of [key] on purpose: an enhanced page is a different image than its
  /// original, so the in-memory cache must not keep serving the blurred one.
  final int enhanceStamp;

  /// Draw the original page even when an enhanced copy exists.
  ///
  /// This is not just a different cache key: the reader's raw fallback must not
  /// let [loadImage] materialise the enhanced RGBA pixels, or a fling would
  /// still pay the 17~36 ms UI-isolate copy the fallback is meant to avoid.
  final bool preferRaw;
  final bool queueEnhancement;
  final int? enhancementSession;
  final String enhancementVariant;

  /// Pixel budget for a screen preview decode; 0 keeps the normal budget.
  final int previewMaxPixels;

  @override
  int get decodePixelBudget =>
      previewMaxPixels > 0 ? previewMaxPixels : super.decodePixelBudget;

  @override
  final bool enableResize;

  /// Width, in physical pixels, the reader paints this page at. See
  /// [BaseImageProvider.decodeMaxWidth]; 0 keeps the old fixed pixel budget.
  @override
  final int decodeMaxWidth;

  /// Read the processed image header without allocating its full bitmap.
  Future<Size> readDimensions(void Function() checkStop) async {
    final chunks = StreamController<ImageChunkEvent>.broadcast();
    ui.ImmutableBuffer? buffer;
    ui.ImageDescriptor? descriptor;
    try {
      checkStop();
      // Deliberately the raw page: the header only needs the encoded size, so
      // asking for the upscaled version would run the model for nothing.
      final bytes = await loadOriginal(chunks, checkStop);
      checkStop();
      buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      descriptor = await ui.ImageDescriptor.encoded(buffer);
      checkStop();
      return Size(descriptor.width.toDouble(), descriptor.height.toDouble());
    } finally {
      descriptor?.dispose();
      buffer?.dispose();
      await chunks.close();
    }
  }

  /// Draws the enhanced page straight from the pixels the model produced.
  ///
  /// Everything else goes through [BaseImageProvider]: bytes on disk, a PNG
  /// decode, then the texture upload. For an enhanced page those bytes exist
  /// only because we encoded them a moment ago, so during the session the
  /// pixels are served from memory instead — one fewer decode per page, on the
  /// thread that also has to keep the scroll smooth.
  @override
  ImageStreamCompleter loadImage(
    image_provider.ReaderImageProvider key,
    ImageDecoderCallback decode,
  ) {
    final upscaler = AcnetUpscaler.instance;
    // Diagnostic: how often is a page actually (re)materialised as a ui.Image?
    // A count close to the frame count means the provider key keeps changing
    // and every frame pays a fresh decode plus a full texture upload.
    PerfProbe.hit('imgLoad');
    // 2026-11-16 实测结论（4.4.7/4.4.8 A/B）：把 RGBA 物化成 ui.Image 要 17~36ms，
    // 但它换来的是「每页只物化一次」。改走编码字节路径（让引擎后台解 PNG）后，
    // 同一协议里 upscaled 从 13 页涨到 22 页——因为缓存 PNG 还没落盘时 load() 会
    // 再入队一次，等于把一页算两遍。滑动期 burst 掉帧两者无差别（2.22% vs 2.41%），
    // 所以保留内存像素路径。
    if (upscaler.isEnabled && !preferRaw && !awaitingTranslation) {
      final pixels = upscaler.peekPixels(enhancementKey);
      // The raw path copies 12~15 MB into a ui.Image on the UI isolate. A page
      // the reader has not reached keeps the soft original until its external
      // texture lands or the cache writer hands over the JPEG, which the engine
      // decodes off this thread.
      if (pixels != null &&
          (pixels.hasEncoded || upscaler.mayMaterializeRaw(page))) {
        PerfProbe.hit('imgPix');
        return OneFrameImageStreamCompleter(
          _imageFromPixels(pixels),
          informationCollector: () sync* {
            yield DiagnosticsProperty<ImageProvider>(
              'Image provider: $this (enhanced, $key)',
              this,
              style: DiagnosticsTreeStyle.errorProperty,
            );
          },
        );
      }
    }
    return super.loadImage(key, decode);
  }

  static Future<ImageInfo> _imageFromPixels(AcnetPixels pixels) async {
    if (!pixels.hasImage) PerfProbe.hit('imgBuild');
    final image = await pixels.image();
    // Hand out a clone: the image cache disposes the handle it owns when the
    // entry is evicted, and the master has to survive that so the next load can
    // reuse it instead of paying another 12 MB copy.
    return ImageInfo(image: image.clone(), scale: 1.0);
  }

  @override
  Future<Uint8List> load(chunkEvents, checkStop) async {
    final bytes = await loadOriginal(chunkEvents, checkStop);
    // Pending providers can find already rendered pages during load.
    // Never submit their pixels under the original enhancement key.
    if (awaitingTranslation) return bytes;
    final upscaler = AcnetUpscaler.instance;
    if (!upscaler.isEnabled || !upscaler.ownsSession(enhancementSession)) {
      return bytes;
    }
    if (preferRaw) {
      // A continuous bitmap base is never replaced in place. It still has
      // to submit its original bytes for the separate enhanced layer.
      if (queueEnhancement &&
          !upscaler.hasPendingOrResidentCopy(enhancementKey)) {
        unawaited(_submitOriginal(bytes));
      }
      return bytes;
    }
    // Enhancement never gates display (mihon-webdav does the same): show the
    // original now and let the sharp copy swap in through [enhancedAt] when the
    // worker finishes. Waiting here is what turned every page into a spinner
    // and serialised the reader behind a 1.2 s inference.
    final enhanced = await upscaler.cachedBytes(enhancementKey);
    if (enhanced != null) return enhanced;
    upscaler.enqueue(
      session: enhancementSession,
      cacheKey: enhancementKey,
      page: page,
      bytes: bytes,
      chapterEid: eid,
    );
    return bytes;
  }

  Future<void> _submitOriginal(Uint8List bytes) async {
    final upscaler = AcnetUpscaler.instance;
    if (await upscaler.ensureStamp(enhancementKey) != 0) return;
    upscaler.enqueue(
      session: enhancementSession,
      cacheKey: enhancementKey,
      page: page,
      bytes: bytes,
      chapterEid: eid,
    );
  }

  /// Fetches the page, applies translation and the user's custom processing,
  /// and returns the encoded bytes — everything except neural upscaling.
  @protected
  Future<Uint8List> loadOriginal(chunkEvents, checkStop) async {
    Uint8List? imageBytes;
    if (imageKey.startsWith(DownloadCbz.prefix)) {
      imageBytes = await DownloadCbz.read(imageKey);
    } else if (imageKey.startsWith('file://')) {
      var file = File(imageKey);
      if (await file.exists()) {
        imageBytes = await readLocalPage(file);
      } else {
        throw "Error: File not found.";
      }
    } else {
      // Leaving the reader cancels every in-flight download, which ends the
      // stream without bytes and without an error. Retrying once turns that
      // race into a normal load instead of a broken-page tile.
      for (var attempt = 0; attempt < 2 && imageBytes == null; attempt++) {
        await for (var event in ImageDownloader.loadComicImage(
          imageKey,
          sourceKey,
          cid,
          eid,
          priority: ImageLoadQueue.priorityFor(eid, page),
        )) {
          checkStop();
          chunkEvents.add(
            ImageChunkEvent(
              cumulativeBytesLoaded: event.currentBytes,
              expectedTotalBytes: event.totalBytes,
            ),
          );
          if (event.imageBytes != null) {
            imageBytes = event.imageBytes;
            break;
          }
        }
        if (imageBytes == null) {
          await Future.delayed(const Duration(milliseconds: 120));
        }
      }
    }
    if (imageBytes == null) {
      throw "Error: Empty response body.";
    }
    if (translationKey != null && translationSession?.closed != true) {
      var config = translationConfig ?? TranslationConfig.of(cid, sourceKey);
      var chapter = ImageTranslationService.chapterIdentity(
        cid: cid,
        sourceKey: sourceKey,
        eid: eid,
        config: config,
        comicTitle: comicTitle,
        comicCover: comicCover,
        chapterTitle: chapterTitle,
      );
      var translatedFile = await ImageTranslationService.instance
          .findTranslated(translationKey!, config.mode);
      if (translatedFile != null) {
        ImageTranslationService.instance.markTranslated(
          translationKey!,
          config.mode,
        );
        return await translatedFile.readAsBytes();
      }
      var rendered = await resolveReaderTranslation(
        renderStored: () => ImageTranslationService.instance.renderStoredPage(
          translationKey!,
          imageBytes!,
          config.mode,
          chapter: chapter,
          legacyCacheKey: legacyTranslationKey,
        ),
        isEngineReady: !storedOnly && ImageTranslationService.ready(config),
        schedule: () {
          // No synced result exists, but local models are usable: show the
          // original for now and translate it in the background. When it lands
          // the provider cache is evicted and the next resolve picks it up.
          ImageTranslationService.instance.schedule(
            translationKey!,
            cid,
            sourceKey,
            imageBytes!,
            config,
            () {
              ImageTranslationService.evictImage(this);
            },
            chapter: chapter,
            session: translationSession,
            legacyCacheKey: legacyTranslationKey,
          );
        },
      );
      if (rendered != null) {
        return rendered;
      }
    }
    if (appdata.settings['enableCustomImageProcessing']) {
      var script = appdata.settings['customImageProcessing'].toString();
      if (!script.contains('function processImage')) {
        return imageBytes;
      }
      var func = JsEngine().runCode('''
        (() => {
          $script
          return processImage;
        })()
      ''');
      if (func is JSInvokable) {
        var autoFreeFunc = JSAutoFreeFunction(func);
        var result = autoFreeFunc([imageBytes, cid, eid, page, sourceKey]);
        if (result is Uint8List) {
          imageBytes = result;
        } else if (result is Future) {
          var futureResult = await result;
          if (futureResult is Uint8List) {
            imageBytes = futureResult;
          }
        } else if (result is Map) {
          var image = result['image'];
          if (image is Uint8List) {
            imageBytes = image;
          } else if (image is Future) {
            JSAutoFreeFunction? onCancel;
            if (result['onCancel'] is JSInvokable) {
              onCancel = JSAutoFreeFunction(result['onCancel']);
            }
            if (onCancel == null) {
              var futureImage = await image;
              if (futureImage is Uint8List) {
                imageBytes = futureImage;
              }
            } else {
              dynamic futureImage;
              image.then((value) {
                futureImage = value;
                futureImage ??= Uint8List(0);
              });
              while (futureImage == null) {
                try {
                  checkStop();
                } catch (e) {
                  onCancel([]);
                  rethrow;
                }
                await Future.delayed(Duration(milliseconds: 50));
              }
              if (futureImage is Uint8List) {
                imageBytes = futureImage;
              }
            }
          }
        }
      }
    }
    return imageBytes!;
  }

  @override
  Future<ReaderImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture(this);
  }

  @override
  String get key =>
      "$imageKey@$sourceKey@$cid@$eid@$enableResize"
      // The decode width only applies when the decoder resizes the image.
      // Without it the width is not part of this image's identity, and keeping
      // it in the key made every gallery provider change key with the viewport
      // (a rotation re-decoded pages that are drawn whole anyway).
      "${enableResize ? '@w$decodeMaxWidth' : ''}"
      "${previewMaxPixels == 0 ? '' : '@px$previewMaxPixels'}"
      "${translationKey == null ? '' : '@tr:$translationKey:$storedOnly:$translated:$letteringVariant:$translationAttempt'}"
      "${translationKey != null && !storedOnly && !translated && translationSession != null ? '@translationSession:${translationSession!.id}' : ''}"
      "${enhanceStamp == 0 ? '' : '@en:$enhanceStamp'}"
      "${enhancementVariant.isEmpty ? '' : '@ac:$enhancementVariant'}"
      // An unenhanced cache hit bypasses load(), including queue submission.
      // Reopening a cancelled page must give it a new chance to run.
      "${enhancementVariant.isNotEmpty && enhanceStamp == 0 ? '@session:$enhancementSession' : ''}"
      "${preferRaw ? '~raw' : ''}";

  /// [key] carries resize/translation state that never reaches the disk entry,
  /// so it cannot double as the eviction key.
  @override
  String get diskCacheKey =>
      ImageDownloader.imageCacheKey(imageKey, sourceKey, cid, eid);

  /// A translated page is rendered locally, so a decode failure there says
  /// nothing about the server's encoding of the original.
  @override
  bool get useReaderAvif => sourceKey == 'bilimanga';

  @override
  String? get fallbackUrl =>
      translationKey == null && !useReaderAvif ? imageKey : null;
}

/// Reads one page file from the local library.
///
/// Zero bytes does not mean the page is blank: on Android, a library kept in a
/// folder granted through the system file picker reports a failed read as zero
/// bytes rather than as an error. Retry first — that clears the transient
/// failures — then let the file's own size decide whether it is truly blank.
Future<Uint8List> readLocalPage(File file) async {
  const attempts = 3;
  for (var i = 0; i < attempts; i++) {
    if (i > 0) {
      await Future.delayed(Duration(milliseconds: 50 * i));
    }
    var bytes = await file.readAsBytes();
    if (bytes.isNotEmpty) {
      return bytes;
    }
  }
  int size;
  try {
    size = await file.length();
  } catch (_) {
    size = -1; // unknown: treat as a failed read, not as a blank file
  }
  if (size == 0) {
    throw ImageLoadingPermanentException(
      "${"Image file is empty".tl}: ${file.name}",
    );
  }
  throw "${"Failed to read image file".tl}: ${file.name}";
}
