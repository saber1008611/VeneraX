part of 'reader.dart';

const _readerPageLoadTimeout = Duration(seconds: 30);

/// A cloud-library volume builds its page list from the archive index, and a big
/// PDF cannot report its page count before the whole file has been mirrored, so
/// the page list takes far longer than 30 seconds on the first open. Timing out
/// there showed "Network error" while the download kept running, and the retry
/// only appeared to work because the mirror had finished in the meantime.
const _readerCloudLibraryPageLoadTimeout = Duration(minutes: 4);

/// Deadline while super resolution is on.
///
/// The upscaler's tile loop keeps every big core busy, and the chapter list is
/// fetched through the JS runtime plus the network stack on the same cores. A
/// request that is perfectly healthy therefore misses the plain deadline, which
/// looked exactly like a network failure: "Network error" appeared on pages
/// whose images were still being upscaled (large pages only, because a small
/// page is upscaled in a fraction of the time). Inference is paused for the
/// fetch itself, but the deadline is also widened so a slow page cannot pull
/// the rug out from under a real request.
const _readerPageLoadTimeoutWithUpscaling = Duration(seconds: 120);

class _ReaderImages extends StatefulWidget {
  const _ReaderImages({super.key});

  @override
  State<_ReaderImages> createState() => _ReaderImagesState();
}

class _ReaderImagesState extends State<_ReaderImages> {
  String? error;

  bool inProgress = false;

  late _ReaderState reader;

  List<String>? _loadedImages;

  bool _probingLayout = false;

  /// The reading-mode widget, built once per (mode, comments) identity.
  ///
  /// `readerScaffold.update()` is a setState on the scaffold, which rebuilds
  /// this widget; constructing a fresh `_ContinuousMode` each time handed
  /// Flutter a new, non-identical child, so the whole page subtree rebuilt
  /// with it — the same full-window rebuild the scaffold coalescing was
  /// written to avoid (measured as a 10~21 ms `build` on the opening frames).
  /// Reusing the instance lets Flutter's `identical(oldWidget, newWidget)`
  /// short-circuit skip the traversal.
  Widget? _modeWidget;
  String? _modeWidgetKey;

  Widget _buildModeWidget(String key, Widget Function() build) {
    final revision = '${reader._contentRevision}:$key';
    if (_modeWidget != null && _modeWidgetKey == revision) return _modeWidget!;
    _modeWidgetKey = revision;
    final view = build();
    if (!App.isWindows) return _modeWidget = view;
    // Keep a stable Windows accessibility node as the virtualized slivers
    // move/reparent pages. The reader toolbar and dialogs remain separate.
    return _modeWidget = Semantics(
      container: true,
      excludeSemantics: true,
      label: reader.book.name,
      image: true,
      onIncrease: reader.toNextPage,
      onDecrease: reader.toPrevPage,
      child: view,
    );
  }

  Future<void> _prepareImages(List<String> images) async {
    if (images.isEmpty) throw 'This chapter has no readable pages'.tl;
    reader.images = images;
    reader._syncLayoutChapter();
    // Measure the pages that are already on disk before anything lays them
    // out. Continuous mode pins a page's height at its first layout, so a
    // measured height is what keeps that pin invisible; without this the first
    // pages are pinned to an estimate and the rest catch up only as their
    // downloads land. Local pages have no cache to read.
    // `mode` is not assigned until the end of this method; the preferred mode
    // is what the reader is about to open in.
    if (reader.type != ComicType.local && reader._preferredMode.isContinuous) {
      final sourceKey = reader.type.comicSource?.key;
      final eid =
          reader.book.chapters?.ids.elementAtOrNull(reader.chapter - 1) ?? '0';
      unawaited(
        ComicImage.measureChapterFromCache(
          images,
          (pageKey) => ImageDownloader.imageCacheKey(
            pageKey,
            sourceKey,
            reader.cid,
            eid,
          ),
        ),
      );
      unawaited(
        RemoteSizePrefetch.run(
          images,
          startPage: reader.page,
          isCurrent: () => mounted && identical(reader.images, images),
          sourceKey: sourceKey,
          cid: reader.cid,
          eid: eid,
        ),
      );
    }
    if (reader.effectiveSetting('adaptiveReading') == true &&
        reader._adaptiveLayout == null) {
      _probingLayout = true;
      final result = await probeReadingLayout(
        imageCount: images.length,
        isCancelled: () => !mounted || !identical(reader.images, images),
        readSize: (index) async {
          final provider = _createImageProvider(index + 1, context);
          final size = await provider.readDimensions(() {
            if (!mounted ||
                !_probingLayout ||
                !identical(reader.images, images)) {
              throw StateError('Reader layout probe ended');
            }
          });
          if (mounted && _probingLayout && identical(reader.images, images)) {
            reader.noteImageSize(index, size);
          }
          return size;
        },
      );
      _probingLayout = false;
      if (!mounted) return;
      reader._adaptiveLayout = result;
    }
    if (!mounted) return;
    reader.mode = reader._preferredMode;
    reader._layout = null;
    reader.initImagesPerPage(reader._openingImage ?? 1);
    _placePageOnLoad();
  }

  @override
  void initState() {
    reader = context.reader;
    // Mode changes reuse the current chapter, including when offline.
    _loadedImages = !reader.isLoading && reader._openingImage != null
        ? reader.images
        : null;
    reader.isLoading = true;
    super.initState();
  }

  @override
  void dispose() {
    super.dispose();
    ImageDownloader.cancelAllLoadingImages();
  }

  /// Puts the reader on its page once the chapter's images are in: the last
  /// one when turning back into the chapter (its comments page when shown at
  /// the end), or the one showing the image it opened at, which depends on
  /// the chapter's saved pairing.
  void _placePageOnLoad() {
    final opening = reader._openingImage;
    reader._openingImage = null;
    if (reader._jumpToLastPageOnLoad) {
      reader._pageNotifier.value = reader.totalPages;
      reader._jumpToLastPageOnLoad = false;
    } else if (opening != null && reader.images!.isNotEmpty) {
      reader._pageNotifier.value = reader.galleryLayout.screenOf(opening - 1);
    }
  }

  void load() async {
    if (!mounted || inProgress) return;
    inProgress = true;
    try {
      if (reader.type == ComicType.local ||
          (LocalManager().isDownloaded(
            reader.cid,
            reader.type,
            reader.chapter,
            reader.book.chapters,
          ))) {
        var images =
            _loadedImages ??
            await LocalManager().getImages(
              reader.cid,
              reader.type,
              reader.chapter,
              direct: true,
            );
        if (!mounted) return;
        await _prepareImages(images);
      } else {
        var cp = reader.book.chapters?.ids.elementAtOrNull(reader.chapter - 1);
        final pageLoadTimeout =
            WebDavLibrarySource.isCloudLibrarySourceKey(reader.type.sourceKey)
            ? _readerCloudLibraryPageLoadTimeout
            : (AcnetUpscaler.instance.isEnabled
                  ? _readerPageLoadTimeoutWithUpscaling
                  : _readerPageLoadTimeout);
        var res = _loadedImages != null
            ? Res(_loadedImages)
            : await AcnetUpscaler.suspendForForeground(
                () => reader
                    .type
                    .comicSource!
                    .loadComicPages!(reader.book.cid, cp)
                    .timeout(
                      pageLoadTimeout,
                      onTimeout: () {
                        Log.warning(
                          "Reader",
                          "Chapter page list timed out after "
                              "${pageLoadTimeout.inSeconds}s "
                              "(upscaling=${AcnetUpscaler.instance.isEnabled}).",
                        );
                        return const Res.error("Network error");
                      },
                    ),
              );
        if (!mounted) return;
        if (res.error) throw res.errorMessage ?? 'Network error'.tl;
        await _prepareImages(res.data);
      }
    } catch (e, stack) {
      if (!mounted) return;
      _loadedImages = null;
      error = e.toString();
      Log.error('Reader chapter', e, stack);
    }
    if (!mounted) return;
    setState(() {
      reader.isLoading = false;
      inProgress = false;
    });
    if (error == null) {
      Future.microtask(() {
        if (mounted) reader.updateHistory();
      });
    }
    reader._openingCover = null;
    if (error == null) {
      reader._onChapterImagesLoaded();
    } else {
      reader._onChapterLoadFailed();
    }
    context.readerScaffold.update();
  }

  @override
  Widget build(BuildContext context) {
    if (reader.isLoading) {
      // Finish the old view's cancellation before starting this one's loads.
      Future.microtask(load);
      final opening = reader._openingCover;
      if (opening != null) return opening.preview();
      if (!WebDavLibrarySource.isCloudLibrarySourceKey(reader.type.sourceKey)) {
        return const Center(child: CircularProgressIndicator());
      }
      // Reading a remote archive index can take several requests.
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 16),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: Text(
                'Reading the cloud file index…'.tl,
                textAlign: TextAlign.center,
              ),
            ),
          ],
        ),
      );
    } else if (error != null) {
      return GestureDetector(
        onTap: () {
          context.readerScaffold.openOrClose();
        },
        child: SizedBox.expand(
          child: NetworkError(
            message: error!,
            retry: () {
              setState(() {
                reader.isLoading = true;
                error = null;
              });
            },
          ),
        ),
      );
    } else {
      if (reader.mode.isGallery) {
        var showComments =
            appdata.settings.getReaderSetting(
              reader.cid,
              reader.type.sourceKey,
              'showChapterComments',
            ) ==
            true;
        var showCommentsAtEnd =
            appdata.settings.getReaderSetting(
              reader.cid,
              reader.type.sourceKey,
              'showChapterCommentsAtEnd',
            ) ==
            true;
        final key =
            '${reader.mode.key}_${reader.imagesPerPage}_${showComments}_${showCommentsAtEnd}_${reader.galleryWidePageSplit.name}';
        return _buildModeWidget(key, () => _GalleryMode(key: Key(key)));
      } else {
        final key = '${reader.mode.key}_${reader.showChapterCommentsAtEnd}';
        return _buildModeWidget(key, () => _ContinuousMode(key: Key(key)));
      }
    }
  }
}

/// Width, in physical pixels, the reader paints one page at.
///
/// Every reading mode lays a single page out across the viewport, so the
/// viewport width is the painted width; the "图片缩放" slider may grow a page
/// past it, and that factor has to be honoured or a zoomed-in page would be
/// decoded below the size it is drawn at.
///
/// 0 means "unknown" and keeps the provider's fixed pixel budget.
int _decodeWidthFor(BuildContext context) {
  final media = MediaQuery.maybeOf(context);
  if (media == null) return 0;
  final reader = context.reader;
  final raw = appdata.settings.getReaderSetting(
    reader.cid,
    reader.type.sourceKey,
    'mergeDoublePageSize',
  );
  final percent = raw is num ? raw.toDouble() : 100;
  final factor = (percent / 100).clamp(0.2, 3.0);
  final width = media.size.width * media.devicePixelRatio * factor;
  if (!width.isFinite || width <= 0) return 0;
  return width.round();
}

/// Width, in physical pixels, of the cheap first frame shown while a page's
/// full-size decode is still in flight.
///
/// This is the viewport itself, not the zoomed page: a preview exists to make
/// a turn paint something immediately, and decoding at 1x costs a fraction of
/// the full scan even on a large desktop window. The cap keeps 4K windows from
/// turning the preview back into an expensive decode.
int _previewWidthFor(BuildContext context) {
  final media = MediaQuery.maybeOf(context);
  if (media == null) return 0;
  final width = media.size.width * media.devicePixelRatio;
  if (!width.isFinite || width <= 0) return 0;
  return width.round().clamp(1, 1920);
}

/// Pixel budget for a preview. A normal portrait scan stays close to its
/// source resolution; a very tall strip is scaled down instead of decoding
/// several screens' worth of pixels just to paint the first frame.
const _previewPixelBudget = 3 * 1024 * 1024;

ReaderImageProvider _createImageProviderFromKey(
  String imageKey,
  BuildContext context,
  int page, {
  int? chapter,
  bool preferRaw = false,
  bool screenPreview = false,
  bool queueEnhancement = false,
}) {
  var reader = context.reader;
  final chapterNumber = chapter ?? reader.chapter;
  final eid =
      reader.book.chapters?.ids.elementAtOrNull(chapterNumber - 1) ?? '0';
  String? translationKey;
  String? legacyTranslationKey;
  TranslationConfig? translationConfig;
  var translated = false;
  // Gate on the per-comic switch alone (which syncs over WebDAV), not on model
  // readiness: a device without translation models can still render a translated
  // page from a stored result that synced across (see renderStoredPage). When
  // models ARE present, missing pages get translated on demand as before.
  String? letteringVariant;
  final storedScope = reader.libraryScopes?[eid];
  if (reader.showsTranslation && (reader.libraryScopes == null || storedScope != null)) {
    translationKey = reader.translationPageKey(eid,page);
    legacyTranslationKey = storedScope == null
        ? ImageTranslationService.legacyCacheKeyFor(imageKey,reader.type.comicSource?.key,reader.cid,eid)
        : '$storedScope$imageKey';
    translationConfig = TranslationConfig.of(
      reader.cid,
      reader.type.comicSource?.key,
    );
    final service = ImageTranslationService.instance;
    if (service.noContent(translationKey)) {
      translationKey = null;
      legacyTranslationKey = null;
      translationConfig = null;
    } else {
      letteringVariant = service.enhancementVariant(translationKey, translationConfig.mode);
      translated = letteringVariant != null;
    }
  }
  final originalKey = ImageDownloader.imageCacheKey(
    imageKey,
    reader.type.comicSource?.key,
    reader.cid,
    eid,
  );
  final diskCacheKey = letteringVariant == null ? originalKey : '$originalKey@$letteringVariant';
  final admittedStamp = AcnetUpscaler.instance.upgradeStampFor(
    diskCacheKey,
    page,
  );
  // Gallery pages turn in discrete steps, so a sharp copy already on disk can
  // keep one stable key instead of waiting for the page to be admitted. The
  // admission used to flip the key after the preload had warmed the stamp-0
  // one, so the first frame of every turn requested an undecoded provider.
  final stableStamp = !screenPreview && reader.mode.isGallery
      ? AcnetUpscaler.instance.upgradeStamp(diskCacheKey)
      : 0;
  final enhanceStamp =
      (preferRaw || screenPreview || !AcnetUpscaler.instance.isEnabled)
      ? 0
      : (stableStamp != 0 ? stableStamp : admittedStamp);
  return ReaderImageProvider(
    imageKey,
    reader.type.comicSource?.key,
    reader.cid,
    eid,
    page,
    enhancementSession: reader._enhancementSession,
    enhanceStamp: enhanceStamp,
    queueEnhancement: queueEnhancement,
    enhancementVariant:
        AcnetUpscaler.instance.isEnabled &&
            (!preferRaw || queueEnhancement) &&
            !screenPreview
        ? AcnetUpscaler.instance.cacheKeyOf(diskCacheKey)
        : '',
    preferRaw: preferRaw || screenPreview,
    // Continuous mode resizes for performance; a preview always does, because
    // its whole job is to decode faster than the full page.
    // The model already enforces the output budget. Keep cached enhanced
    // pages at the same resolution as a fresh in-memory result.
    enableResize:
        screenPreview || (reader.mode.isContinuous && enhanceStamp == 0),
    decodeMaxWidth: screenPreview
        ? _previewWidthFor(context)
        : _decodeWidthFor(context),
    previewMaxPixels: screenPreview ? _previewPixelBudget : 0,
    translationKey: translationKey,
    storedOnly: storedScope != null,
    legacyTranslationKey: legacyTranslationKey,
    translationConfig: translationConfig,
    translated: translated,
    letteringVariant: letteringVariant,
    translationAttempt: reader.translationRetry,
    translationSession: reader._translationSession,
    comicTitle: reader.book.name,
    comicCover: reader.book.history.cover,
    chapterTitle:
        reader.book.chapters?.titles.elementAtOrNull(chapterNumber - 1) ??
        reader.book.name,
  );
}

/// The enhanced pixels of [page], when they are still in memory.
///
/// Only pages that have already swapped to their enhanced copy count (a stamp
/// of 0 means "still the raw scan"). Used by the texture page path, which hands
/// the RGBA buffer straight to the native side instead of going through a
/// [ui.Image].
/// The external texture the upscaler published for this page, when the C2
/// zero-copy path is live. Null means "draw it the classic way".
PageTextureSlot? _pageTextureFromKey(
  String diskKey,
  BuildContext context,
  int page, {
  int? chapter,
}) {
  final reader = context.reader;
  if (!AcnetUpscaler.instance.isEnabled) return null;
  final chapterNumber = chapter ?? reader.chapter;
  final slot = AcnetUpscaler.instance.textureFor(diskKey);
  if (slot != null) {
    // Keep this slot from being recycled while the page is on screen.
    AcnetUpscaler.instance.noteVisibleTexture(
      diskKey,
      current: page == reader.page && chapterNumber == reader.chapter,
    );
    return slot;
  }
  // No texture yet: a page restored from an earlier session is decoded into
  // one off the platform thread, and the rebuild that follows draws it.
  //
  // Only for the pages around the one on screen. The sliver builds its whole
  // cache extent (and, at a chapter start, often the whole chapter), so asking
  // for every built page decoded 23 PNGs into an eight-slot pool in the first
  // second: 23 dropped frames of ~48 ms each on the opening burst. A page this
  // far away gains nothing from being in a slot it will be evicted from before
  // the reader reaches it, and it asks again when it comes close.
  if (chapterNumber == reader.chapter && (page - reader.page).abs() <= 2) {
    AcnetUpscaler.instance.requestCacheTexture(diskKey, page: page);
  }
  return null;
}

ReaderImageProvider _createImageProvider(int page, BuildContext context) {
  var reader = context.reader;
  var imageKey = reader.images![page - 1];
  return _createImageProviderFromKey(imageKey, context, page);
}

/// [_precacheImage] is used to precache the image for the given page.
/// The image is cached using the flutter's [precacheImage] method.
/// The image will be downloaded and decoded into memory.
void _precacheImage(int page, BuildContext context) {
  final reader = context.reader;
  final images = reader.images;
  if (images == null || page <= 0 || page > images.length) return;
  final imageKey = images[page - 1];
  // This resolves the page's display provider. Loading it is what enqueues a
  // page for enhancement, so it must stay the normal provider even when the
  // gallery is currently painting that page from its raw scan.
  unawaited(() async {
    if (AcnetUpscaler.instance.isEnabled && reader.mode.isGallery) {
      final eid =
          reader.book.chapters?.ids.elementAtOrNull(reader.chapter - 1) ?? '0';
      final diskKey = ImageDownloader.imageCacheKey(
        imageKey,
        reader.type.comicSource?.key,
        reader.cid,
        eid,
      );
      // Learn the key the answer will be cached under before warming it: the
      // page is admitted when it is shown, and that flips the provider key.
      await AcnetUpscaler.instance.ensureStamp(diskKey);
    }
    if (!context.mounted) return;
    try {
      await precacheImage(
        _createImageProviderFromKey(imageKey, context, page),
        context,
      );
    } catch (_) {
      // The normal image path reports failures.
    }
  }());
}

/// [_preDownloadImage] is used to download the image for the given page.
/// The image is downloaded using the [CacheManager] and saved to the local storage.
void _preDownloadImage(
  int page,
  BuildContext context, {
  int priority = ImageLoadQueue.preload,
}) {
  if (page <= 0 || page > context.reader.images!.length) {
    return;
  }
  var reader = context.reader;
  var imageKey = reader.images![page - 1];
  if (imageKey.startsWith(DownloadCbz.prefix) ||
      imageKey.startsWith("file://")) {
    return;
  }
  var cid = reader.cid;
  var eid = reader.eid;
  var sourceKey = reader.type.comicSource?.key;
  unawaited(_preloadReaderPage(imageKey, sourceKey, cid, eid, priority));
}

void _preDownloadImageEntry(
  _ContinuousReaderEntry entry,
  BuildContext context, {
  int priority = ImageLoadQueue.preload,
}) {
  final imageKey = entry.imageKey;
  if (imageKey == null ||
      imageKey.startsWith(DownloadCbz.prefix) ||
      imageKey.startsWith("file://")) {
    return;
  }
  final reader = context.reader;
  final eid =
      reader.book.chapters?.ids.elementAtOrNull(entry.chapter - 1) ?? '0';
  unawaited(
    _preloadReaderPage(
      imageKey,
      reader.type.comicSource?.key,
      reader.cid,
      eid,
      priority,
    ),
  );
  final pair = entry.pairImageKey;
  if (pair != null &&
      pair != imageKey &&
      !pair.startsWith(DownloadCbz.prefix) &&
      !pair.startsWith("file://")) {
    unawaited(
      _preloadReaderPage(
        pair,
        reader.type.comicSource?.key,
        reader.cid,
        eid,
        priority,
      ),
    );
  }
}

/// On a cache hit the decoder owns the full file read. Prefetch only needs
/// the header to reserve the row height, even on a multi-megabyte spread.
Future<void> _preloadReaderPage(
  String imageKey,
  String? sourceKey,
  String cid,
  String eid,
  int priority,
) async {
  try {
    final diskKey = ImageDownloader.imageCacheKey(
      imageKey,
      sourceKey,
      cid,
      eid,
    );
    final file = await CacheManager().findCache(diskKey);
    if (file != null) {
      await ComicImage.measureFromCache(imageKey, diskKey, cachedFile: file);
      return;
    }
    final stream = ImageDownloader.loadComicImage(
      imageKey,
      sourceKey,
      cid,
      eid,
      priority: priority,
    );
    await for (final event in stream) {
      final bytes = event.imageBytes;
      if (bytes == null) continue;
      if (ComicImage.knownPageSize(imageKey) == null) {
        final size = ImageHeaderSize.parse(bytes);
        if (size != null) ComicImage.rememberPageSize(imageKey, size);
      }
      return;
    }
  } catch (_) {
    // A visible page reports its own load failures and can retry.
  }
}

/// Decodes [entry]'s page into the image cache and hands the provider back.
///
/// The provider is the key the caller needs to warm the texture: the cache is
/// keyed by provider equality, so passing a fresh provider to
/// [ImageTextureWarmer] resolves the same [ui.Image] this precache produced.
Future<ImageProvider?> _precacheImageEntry(
  _ContinuousReaderEntry entry,
  BuildContext context,
) async {
  final imageKey = entry.imageKey;
  if (imageKey == null) return null;
  final provider = _createImageProviderFromKey(
    imageKey,
    context,
    entry.page,
    chapter: entry.chapter,
    preferRaw: true,
    queueEnhancement: !_useRawPageTextures && AcnetUpscaler.instance.isEnabled,
  );
  final started = DateTime.now();
  await precacheImage(provider, context);
  Log.info(
    'ReaderIO',
    'source=decode chapter=${entry.chapter} page=${entry.page} '
        'resolveMs=${DateTime.now().difference(started).inMilliseconds}',
  );
  if (AcnetUpscaler.instance.isEnabled) {
    final path = await resolveReaderRawFile(provider, download: false);
    if (path != null) {
      unawaited(enqueueReaderRawEnhancement(provider, path));
    }
  }
  return provider;
}
