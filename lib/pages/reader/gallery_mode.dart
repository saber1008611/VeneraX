part of 'reader.dart';

class _GalleryMode extends StatefulWidget {
  const _GalleryMode({super.key});

  @override
  State<_GalleryMode> createState() => _GalleryModeState();
}

class _GalleryModeState extends State<_GalleryMode>
    implements _ImageViewController {
  late PageController controller;

  int get preCacheCount => reader.preloadCount;

  var photoViewControllers = <int, PhotoViewController>{};

  late _ReaderState reader;

  bool get showChapterCommentsAtEnd => reader._shouldShowChapterCommentsAtEnd;

  int get totalImagePages => reader.maxPage;

  int get totalPages => reader.totalPages;

  bool isChapterCommentsPage(int pageIndex) {
    return showChapterCommentsAtEnd && pageIndex == totalImagePages + 1;
  }

  var imageStates = <State<ComicImage>>{};

  bool isLongPressing = false;

  int fingers = 0;

  @override
  void initState() {
    reader = context.reader;
    controller = PageController(initialPage: reader.page);
    reader._imageViewController = this;
    Future.microtask(() {
      if (!mounted) {
        return;
      }
      context.readerScaffold.setFloatingButton(0);
    });
    // A chapter entered by turning past the edge opens here, not through a
    // pager settle, and still counts as a turn for the e-ink refresh.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) reader._onGallerySettled(reader.page);
    });
    _schedulePrecache(reader.page);
    super.initState();
  }

  @override
  void dispose() {
    keyRepeatTimer?.cancel();
    _precacheTimer?.cancel();
    for (final watch in _watching.values.toList()) {
      watch.cancel();
    }
    controller.dispose();
    for (final controller in photoViewControllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  Timer? _precacheTimer;

  /// Defers neighbor precaching until the page has settled. [cache] used to be
  /// invoked from the page builder — i.e. exactly while the page-turn
  /// animation was running — so full-resolution decodes and texture uploads
  /// competed with the animation frames and read as dropped frames (#107).
  /// The delay also coalesces rapid flips into a single cache pass.
  void _schedulePrecache(int page) {
    _precacheTimer?.cancel();
    // The delay exists so a full-resolution neighbour decode does not compete
    // with the running page animation. With page animations off there is no
    // animation to protect, and a tapped turn can outrun a delayed pre-cache;
    // start it right away instead.
    final delay = reader.enablePageAnimation(reader.cid, reader.type)
        ? const Duration(milliseconds: 200)
        : Duration.zero;
    _precacheTimer = Timer(delay, () {
      if (!mounted || reader.page != page) return;
      // On the comments page this warms up the last image, the page a turn
      // back from there shows.
      cache(page);
    });
  }

  void _increaseFingers() {
    fingers++;
  }

  void _decreaseFingers() {
    if (fingers > 0) {
      fingers--;
    } else {
      fingers = 0;
    }
    if (fingers == 0) _scheduleRegroup();
  }

  /// Get the range of images for the given page. [page] is 1-based.
  (int start, int end) getPageImagesRange(int page) =>
      reader.galleryLayout.imagesOf(page);

  /// Get the image indices for current page. Returns null if no images.
  /// Returns a single index if only one image, or a range if multiple images.
  (int, int)? getCurrentPageImageRange() {
    if (reader.images == null || reader.images!.isEmpty) {
      return null;
    }
    // 评论页没有图片，按页码算出的起始索引会越过图片列表，提前排除以免越界
    if (reader.isOnChapterCommentsPage) {
      return null;
    }
    var (startIndex, endIndex) = getPageImagesRange(reader.page);
    if (startIndex >= reader.images!.length) {
      return null;
    }
    return (startIndex, endIndex);
  }

  void cache(int startPage) {
    // 向前"解码"预取的页数（不含仅下载）。只有解码进内存的页在滑入视口时
    // 才是现成纹理、不会临场解码掉帧；但 gallery 图为支持 pinch-zoom 保留全
    // 分辨率，解码占内存较大，故解码窗口远小于下载窗口 [preCacheCount] 并封顶
    // 到 2。向后保留 1 页（返回上一页时同样流畅）。超出解码窗口的页仍只下载，
    // 由 [_cachePage] 走 _preDownloadImage。
    final decodeAhead = preCacheCount.clamp(1, 2);
    final (shownStart, shownEnd) = getPageImagesRange(startPage);
    for (var i = shownStart; i < shownEnd; i++) {
      _measureImage(i);
      _probeImageSize(i + 1);
      unawaited(_precachePreview(i));
    }
    // The page being read first: its bytes must be in flight before the
    // preload window's, otherwise the page you are looking at arrives after
    // its neighbours. `loadComicImage` dedupes, so this costs nothing when the
    // page's widget already started the request.
    for (var i = shownStart; i < shownEnd; i++) {
      _preDownloadImage(i + 1, context, priority: ImageLoadQueue.page);
    }
    for (int i = startPage - 1; i <= startPage + preCacheCount; i++) {
      if (i == startPage ||
          i <= 0 ||
          i > totalPages ||
          isChapterCommentsPage(i)) {
        continue;
      }
      final shouldPreCache =
          i == startPage - 1 || (i > startPage && i <= startPage + decodeAhead);
      _cachePage(i, shouldPreCache);
    }
    // A turn reaches these two next. When a page has an enhanced copy the
    // gallery draws its raw scan underneath until the sharp decode lands, so
    // that layer has to be ready before the tap rather than during it. Decode
    // them whatever the preload setting says: a tap must not open on a blank
    // page just because the decoder is only starting now. `precacheImage`
    // dedupes with the loop above.
    //
    // These helpers take *image* numbers, while [startPage] is a gallery page
    // number. On a two-image screen the two differ, so walk each neighbour's
    // image range instead of assuming one image per page: otherwise the wrong
    // images were warmed and the incoming spread still opened on its white
    // placeholder.
    for (final page in [startPage - 1, startPage + 1]) {
      if (page <= 0 || page > totalPages || isChapterCommentsPage(page)) {
        continue;
      }
      final (start, end) = getPageImagesRange(page);
      for (var i = start; i < end; i++) {
        _precacheImage(i + 1, context);
        unawaited(_precachePreview(i));
        // The header is enough to lay a page out. Reading it now means the
        // turn does not wait for the (enhanced, large) decode to know whether
        // the page is a spread or which half to show.
        _probeImageSize(i + 1);
      }
    }
  }

  void _cachePage(int page, bool shouldPreCache) {
    if (isChapterCommentsPage(page)) return;
    var (startIndex, endIndex) = getPageImagesRange(page);
    for (int i = startIndex; i < endIndex; i++) {
      if (shouldPreCache) {
        _precacheImage(i + 1, context);
        _measureImage(i);
      } else {
        _preDownloadImage(i + 1, context);
      }
    }
  }

  /// Warms the screen-sized first frame of [index] (0-based).
  ///
  /// This is what the page paints while its full-size decode - and, when it is
  /// on, its enhanced copy - is still in flight. Decoding it at viewport width
  /// costs a fraction of the scan, so the turn almost always finds it already
  /// in the image cache instead of opening on the static placeholder.
  Future<void> _precachePreview(int index) async {
    if (!AcnetUpscaler.instance.isEnabled) return;
    final images = reader.images;
    if (images == null || index < 0 || index >= images.length) return;
    // A page that has already been displayed has its full/final provider in
    // memory; the preview would be a strictly worse copy of it.
    if (_rawProviders.containsKey(images[index])) return;
    final provider = _previewProvider(index);
    final completer = Completer<void>();
    final stream = provider.resolve(createLocalImageConfiguration(context));
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (info, _) {
        if (!completer.isCompleted) completer.complete();
        // Same grace period as precacheImage: keep the live reference until
        // the next frame so the page can subscribe to it.
        SchedulerBinding.instance.addPostFrameCallback((_) {
          info.dispose();
          stream.removeListener(listener);
        });
      },
      onError: (_, __) {
        stream.removeListener(listener);
        if (!completer.isCompleted) completer.complete();
      },
      // A warm-up that is cancelled (reader closed, download cancelled) must
      // not surface as an unhandled image error; the page's own widget reports
      // real failures.
      reportErrors: false,
    );
    stream.addListener(listener);
    await completer.future;
  }

  // ----- Decoded images -----
  // An image's size is only known once it has decoded: whether it is
  // landscape (a page to itself on multi-image pages, or cut in two when wide
  // pages are split), and the size a single image is drawn at. Images are
  // measured off the decodes the reader does anyway (the page on screen and
  // the precache window), and the pages regroup once the pager is at rest.

  /// Providers with a decoded frame from their latest load.
  final _decoded = <ImageProvider, Size>{};

  /// Size listeners retained until visible image widgets take over.
  final _watching =
      <ImageProvider, ({Set<int> indices, VoidCallback cancel})>{};

  /// Images whose loading placeholders need rebuilding after decode.
  final _awaitingDecode = <int>{};

  final _decodeErrors = <ImageProvider, Object>{};

  bool _regroupPending = false;

  bool _regroupScheduled = false;

  /// Swaps in a fresh pager on the next build, at the page being read.
  bool _remountPager = false;

  int _pagerGeneration = 0;

  void _measureImage(int index) {
    final images = reader.images;
    if (images == null || index < 0 || index >= images.length) return;
    _watchImage(_displayProvider(index), index);
  }

  /// The provider a settled page displays: the sharp copy once it exists, the
  /// normal provider (which enqueues the upscaler) before that.
  ReaderImageProvider _displayProvider(int index) =>
      _createImageProvider(index + 1, context);

  /// The cheap layer to paint while the page's final size/grouping is still
  /// unknown: the raw scan, which decodes much faster than the sharp copy.
  ReaderImageProvider _previewProvider(int index) {
    final sharp = _displayProvider(index);
    // Without super resolution the normal provider is the scan; a resized
    // copy would only add a second load of the same bytes.
    if (!AcnetUpscaler.instance.isEnabled) return sharp;
    // The final image is already decoded: there is nothing cheaper to show.
    if (_hasFrame(sharp)) return sharp;
    return _createImageProviderFromKey(
      reader.images![index],
      context,
      index + 1,
      screenPreview: true,
    );
  }

  final _probingSizes = <(int, String)>{};

  /// Reads just the encoded header of [page] and records its size, so a turn
  /// can lay the page out without waiting for the full decode (with
  /// enhancement on, that is the much larger sharp copy).
  void _probeImageSize(int page) {
    final images = reader.images;
    if (images == null || page < 1 || page > images.length) return;
    final key = images[page - 1];
    if (ComicImage.knownPageSize(key) != null) return;
    final probe = (page, key);
    if (!_probingSizes.add(probe)) return;
    final provider = _createImageProviderFromKey(key, context, page);
    unawaited(
      provider
          .readDimensions(() {
            if (!mounted) throw StateError('Reader closed');
          })
          .then((size) {
            _probingSizes.remove(probe);
            if (!mounted || reader.images?.elementAtOrNull(page - 1) != key) return;
            ComicImage.rememberPageSize(key, size);
            if (reader.noteImageSize(page - 1, size)) {
              _regroupPending = true;
              _scheduleRegroup();
            }
            if (page == reader.page || _awaitingDecode.contains(page - 1)) {
              setState(() {});
            }
          }, onError: (Object _) => _probingSizes.remove(probe)),
    );
  }

  /// Resolve the visible grouping before drawing images into provisional slots.
  bool _preparePageLayout(int page) {
    if (!reader._layoutUsesWideImages) return true;
    for (var attempt = 0; attempt < 2; attempt++) {
      final (start, end) = getPageImagesRange(page);
      var ready = true;
      var regroup = false;
      for (var index = start; index < end; index++) {
        final provider = _displayProvider(index);
        if (!_isDecoded(provider)) _awaitingDecode.add(index);
        final cached = PaintingBinding.instance.imageCache.statusForKey(
          provider,
        );
        if (page == reader.page ||
            cached.keepAlive ||
            (cached.live && !cached.pending)) {
          _watchImage(provider, index);
        }
        final size = reader.imageSizeOf(index);
        // The encoded header already gives us the aspect ratio. Layout can be
        // final before the full page decodes; waiting for the decode is what
        // produced the spinner-then-pop turn that looked like an animation.
        if (size == null) {
          ready = false;
        } else if (size.width > size.height) {
          // A header-known spread is enough to group the pages now: do not
          // wait for its (much larger, enhanced) bitmap to decode.
          reader.noteImageSize(index, size);
          if (end - start > 1 ||
              (reader.galleryLayout.splitWide &&
                  reader.galleryLayout.halfOf(page) == null)) {
            ready = false;
            regroup = true;
          }
        }
      }
      if (regroup &&
          attempt == 0 &&
          reader.regroupGalleryInPlace(backward: reader._turnedBack)) {
        // The range and the halves above were read from the layout before
        // this image was known to be a spread. Regrouping in place lets the
        // same frame paint the final page instead of a pending one.
        _regroupPending = false;
        continue;
      }
      return ready;
    }
    return false;
  }

  /// A static page-shaped placeholder. The old spinner rotated on every turn
  /// even when page animations were off, which read as an animation.
  Widget _staticPagePlaceholder() {
    final outline = context.colorScheme.outlineVariant.withValues(alpha: 0.5);
    return ColoredBox(
      color: reader.readerBackgroundColor,
      child: Center(
        child: Container(
          width: 44,
          height: 60,
          decoration: BoxDecoration(
            border: Border.all(color: outline),
            borderRadius: BorderRadius.circular(4),
          ),
          child: Icon(Icons.image_outlined, size: 22, color: outline),
        ),
      ),
    );
  }

  PhotoViewGalleryPageOptions _buildPendingLayout(int page) {
    final (start, end) = getPageImagesRange(page);
    final error = [
      for (var index = start; index < end; index++)
        _decodeErrors[_displayProvider(index)],
    ].whereType<Object>().firstOrNull;
    final screen = MediaQuery.sizeOf(context);
    if (error == null && start < end && start < (reader.images?.length ?? 0)) {
      // The grouping is not final yet, but the page's own pixels are: draw
      // the scan that will be shown instead of a blank page. `contain` keeps
      // the whole image visible until the real size and half resolve.
      final pageImages = reader.images!.sublist(start, end);
      final preview = pageImages.length == 1
          ? ComicImage(
              gaplessPlayback: true,
              image: _previewProvider(start),
              width: screen.width,
              height: screen.height,
              fit: BoxFit.contain,
              loadingPlaceholder: _staticPagePlaceholder(),
              deferImageLoading: false,
            )
          : buildPageImages(pageImages, start);
      return PhotoViewGalleryPageOptions.customChild(
        childSize: screen,
        disableGestures: true,
        child: preview,
      );
    }
    return PhotoViewGalleryPageOptions.customChild(
      childSize: screen,
      disableGestures: true,
      child: error == null
          ? _staticPagePlaceholder()
          : NetworkError(
              message: error.toString(),
              withAppbar: false,
              retry: () {
                setState(() {
                  for (var index = start; index < end; index++) {
                    _decodeErrors.remove(_displayProvider(index));
                  }
                });
              },
            ),
    );
  }

  bool _isCurrentImage(ImageProvider provider, int index) {
    if (index < 0 || index >= (reader.images?.length ?? 0)) return false;
    final key = reader.images![index];
    if (provider == _createImageProviderFromKey(key, context, index + 1)) {
      return true;
    }
    // The gallery may be painting the preview or raw layer while the full
    // copy is being prepared; all of them describe this page.
    return provider ==
            _createImageProviderFromKey(
              key,
              context,
              index + 1,
              preferRaw: true,
            ) ||
        provider ==
            _createImageProviderFromKey(
              key,
              context,
              index + 1,
              screenPreview: true,
            );
  }

  /// Whether [provider] already has a decoded frame in the image cache.
  bool _hasFrame(ImageProvider provider) {
    final status = PaintingBinding.instance.imageCache.statusForKey(provider);
    return !status.pending && (status.keepAlive || status.live);
  }

  /// Whether every image on [page] can paint its first frame right now.
  bool _pagePreviewReady(int page) {
    if (page < 1 || page > totalPages || isChapterCommentsPage(page)) {
      return true;
    }
    final (start, end) = getPageImagesRange(page);
    if (start >= end) return true;
    for (var i = start; i < end; i++) {
      if (!_hasFrame(_previewProvider(i)) && !_hasFrame(_displayProvider(i))) {
        return false;
      }
    }
    return true;
  }

  /// Waits, briefly, for [page]'s first frame.
  ///
  /// A turn used to start immediately and open on whatever slot the pager had
  /// built; if the destination was still decoding, that slot was the white
  /// placeholder. The wait is capped at 150 ms so a cold network page cannot
  /// make the reader feel stuck; a warm preview lands well inside it.
  Future<void> _ensurePagePreview(int page) async {
    if (!mounted || _pagePreviewReady(page)) return;
    final images = reader.images;
    if (images == null) return;
    final (start, end) = getPageImagesRange(page);
    final pending = <Future<void>>[];
    for (var i = start; i < end && i < images.length; i++) {
      final preview = _previewProvider(i);
      final sharp = _displayProvider(i);
      final previewStatus = PaintingBinding.instance.imageCache.statusForKey(
        preview,
      );
      final sharpStatus = PaintingBinding.instance.imageCache.statusForKey(
        sharp,
      );
      if (previewStatus.pending || sharpStatus.pending) {
        pending.add(_precachePreview(i));
      } else {
        // Nothing is in flight: a cold page may still take seconds. Start the
        // preview, but do not make the turn wait for the network.
        unawaited(_precachePreview(i));
      }
    }
    if (pending.isEmpty) return;
    try {
      await Future.wait(pending).timeout(const Duration(milliseconds: 100));
    } catch (_) {
      // Timeout or decode failure: paint the best layer available.
    }
  }

  void _noteImageSizes(Iterable<int> indices, Size size) {
    var needsBuild = false;
    for (final index in indices) {
      if (reader.noteImageSize(index, size)) _regroupPending = true;
      if (_awaitingDecode.remove(index)) needsBuild = true;
    }
    _scheduleRegroup();
    if (needsBuild) {
      scheduleMicrotask(() {
        if (mounted) setState(() {});
      });
    }
  }

  void _releaseAfterBuild(ImageProvider provider) {
    final cancel = _watching[provider]?.cancel;
    if (cancel == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_watching[provider]?.cancel == cancel) cancel();
    });
  }

  void _releaseUnusedWatches() {
    final (start, end) = getPageImagesRange(reader.page);
    for (final entry in _watching.entries.toList()) {
      entry.value.indices.removeWhere(
        (index) => !_isCurrentImage(entry.key, index),
      );
      if (entry.value.indices.isEmpty ||
          (_decoded.containsKey(entry.key) &&
              !entry.value.indices.any(
                (index) => index >= start && index < end,
              ))) {
        entry.value.cancel();
      }
    }
  }

  /// Whether [provider]'s image has decoded and is still in memory, so a
  /// [ComicImage] shows it at once. Reader providers are their own cache key.
  bool _isDecoded(ImageProvider provider) {
    if (!_decoded.containsKey(provider)) return false;
    final status = PaintingBinding.instance.imageCache.statusForKey(provider);
    return !status.pending && (status.keepAlive || status.live);
  }

  /// Records image [index]'s size once [provider] has decoded, and rebuilds
  /// its page if that was built before.
  void _watchImage(ImageProvider provider, int index) {
    if (!_isCurrentImage(provider, index) ||
        _decodeErrors.containsKey(provider)) {
      return;
    }
    final watching = _watching[provider];
    if (watching != null) {
      final size = _decoded[provider];
      if (size != null && !_isDecoded(provider)) {
        watching.cancel();
      } else {
        watching.indices.add(index);
        if (size != null) _noteImageSizes([index], size);
        return;
      }
    }
    final size = _decoded[provider];
    if (size != null && _isDecoded(provider)) {
      _noteImageSizes([index], size);
      return;
    }
    _decoded.remove(provider);
    final indices = <int>{index};
    final stream = provider.resolve(createLocalImageConfiguration(context));
    late final ImageStreamListener listener;
    late final VoidCallback cancel;
    cancel = () {
      stream.removeListener(listener);
      if (_watching[provider]?.cancel == cancel) _watching.remove(provider);
    };
    listener = ImageStreamListener(
      (info, _) {
        final size = Size(
          info.image.width.toDouble(),
          info.image.height.toDouble(),
        );
        info.dispose();
        if (!mounted || _watching[provider]?.cancel != cancel) {
          cancel();
          return;
        }
        indices.removeWhere((index) => !_isCurrentImage(provider, index));
        if (indices.isEmpty) {
          cancel();
          return;
        }
        _decoded[provider] = size;
        _decodeErrors.remove(provider);
        _noteImageSizes(indices, size);
        // Keep visible frames alive until image widgets subscribe.
        final (start, end) = getPageImagesRange(reader.page);
        if (!indices.any((index) => index >= start && index < end)) {
          cancel();
        }
      },
      onError: (error, _) {
        if (!mounted || _watching[provider]?.cancel != cancel) {
          cancel();
          return;
        }
        indices.removeWhere((index) => !_isCurrentImage(provider, index));
        cancel();
        _decoded.remove(provider);
        if (indices.isEmpty) return;
        _decodeErrors[provider] = error;
        var needsBuild = false;
        for (final index in indices) {
          if (_awaitingDecode.remove(index)) needsBuild = true;
        }
        if (needsBuild) {
          scheduleMicrotask(() {
            if (mounted) setState(() {});
          });
        }
      },
    );
    _watching[provider] = (indices: indices, cancel: cancel);
    stream.addListener(listener);
  }

  void _scheduleRegroup({bool wakeFrame = true}) {
    if (!_regroupPending || _regroupScheduled) return;
    _regroupScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _regroupScheduled = false;
      _regroup();
    });
    if (wakeFrame) WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// Applies a pending regroup unless something is moving or the page is
  /// zoomed; the pager settling, fingers lifting and later builds retry.
  void _regroup() {
    if (!mounted || !_regroupPending) return;
    if (fingers > 0 ||
        reader.isPageAnimating ||
        reader._rippleTurnPending ||
        !controller.hasClients ||
        controller.position.isScrollingNotifier.value ||
        isImageZoomed ||
        reader.isOnChapterCommentsPage) {
      return;
    }
    _regroupPending = false;
    final oldPage = reader.page;
    final oldImages = getPageImagesRange(oldPage);
    final oldHalf = reader.galleryLayout.halfOf(oldPage);
    final newPage = reader.regroupGallery(backward: reader._turnedBack);
    if (newPage == null) return;
    // The page can keep its number with fewer images on it, or with half of
    // its image; the pager is rebuilt whenever the page being read changed
    // in any way.
    final remount =
        newPage != oldPage ||
        getPageImagesRange(newPage) != oldImages ||
        reader.galleryLayout.halfOf(newPage) != oldHalf;
    if (newPage != oldPage) {
      // Same images under a new number: not a turn for the e-ink refresh.
      if (reader._settledPosition == (reader.chapter, oldPage)) {
        reader._settledPosition = (reader.chapter, newPage);
      }
      reader.page = newPage;
    }
    setState(() {
      if (remount) {
        _remountPager = true;
      } else {
        photoViewControllers.removeWhere((key, _) => key != newPage);
      }
    });
    _releaseUnusedWatches();
    context.readerScaffold.update();
    _schedulePrecache(newPage);
  }

  /// Moves the pairing on by one image at the page being read, or undoes the
  /// shift there, and shows the page the pairing now starts on.
  void shiftPairing() {
    if (!mounted ||
        !reader.canShiftPairing ||
        reader.isPageAnimating ||
        reader._rippleTurnPending ||
        (controller.hasClients &&
            controller.position.isScrollingNotifier.value)) {
      return;
    }
    final oldPage = reader.page;
    final newPage = reader.shiftGalleryPairing();
    if (newPage == null) return;
    if (reader._settledPosition == (reader.chapter, oldPage)) {
      reader._settledPosition = (reader.chapter, newPage);
    }
    if (newPage != oldPage) reader.page = newPage;
    setState(() => _remountPager = true);
    _releaseUnusedWatches();
    context.readerScaffold.update();
    _schedulePrecache(newPage);
  }

  Widget _buildChapterCommentsPage() {
    var source = ComicSource.find(reader.type.sourceKey);
    var chapters = reader.book.chapters;
    if (source == null || chapters == null) return const SizedBox();
    var chapterIndex = reader.chapter - 1;
    final gestures = context.readerScaffold._gestureDetectorState;
    final comments = EmbeddedChapterCommentsPage(
      comicId: reader.cid,
      epId: chapters.ids.elementAt(chapterIndex),
      source: source,
      comicTitle: reader.book.name,
      chapterTitle: chapters.titles.elementAt(chapterIndex),
      onPageTap: gestures?.onChapterCommentsTap,
    );
    return gestures?.wrapChapterComments(comments) ?? comments;
  }

  /// Fires once the pager stops moving, whether it got there by swipe, jump or
  /// animated turn — the point where the page on screen is final.
  bool _onPagerSettled(ScrollEndNotification notification) {
    // Scrollables inside a page (the comments list) bubble up here too.
    if (notification.depth != 0 || !controller.hasClients) return false;
    _scheduleRegroup();
    final position = controller.page;
    if (position == null) return false;
    final settled = position.round();
    // Caught mid-flight by a new drag; the real settle follows.
    if ((position - settled).abs() > 0.01) return false;
    // Placeholder pages before the first and after the last page.
    if (settled < 1 || settled > totalPages) return false;
    // The neighbour hop that precedes a long animated jump.
    final pending = reader._pendingPage;
    if (pending != null && pending != settled) return false;
    reader._onGallerySettled(settled);
    return false;
  }

  @override
  Widget build(BuildContext context) {
    _releaseUnusedWatches();
    if (_remountPager) {
      _remountPager = false;
      // The page being read changed number or images: a fresh pager there,
      // with fresh zoom controllers, instead of reusing the old index's.
      final old = controller;
      controller = PageController(initialPage: reader.page);
      WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
      photoViewControllers.clear();
      _pagerGeneration++;
    }
    // A regroup held back by an animation or a zoom tries again after this
    // frame; whatever cleared it is what caused the rebuild.
    _scheduleRegroup(wakeFrame: false);
    final gallery = Listener(
      onPointerDown: (event) {
        _increaseFingers();
      },
      onPointerUp: (event) {
        _decreaseFingers();
      },
      onPointerCancel: (event) {
        _decreaseFingers();
      },
      onPointerMove: (event) {
        if (isLongPressing) {
          // No controller on the comments page; guard against a null deref.
          var controller = photoViewControllers[reader.page];
          if (controller != null) {
            controller.updateMultiple(
              position: controller.position + event.delta,
            );
          }
        }
      },
      child: PhotoViewGallery.builder(
        key: ValueKey(_pagerGeneration),
        backgroundDecoration: BoxDecoration(
          color: reader.readerBackgroundColor,
        ),
        reverse: reader.mode == ReaderMode.galleryRightToLeft,
        scrollDirection: reader.mode == ReaderMode.galleryTopToBottom
            ? Axis.vertical
            : Axis.horizontal,
        itemCount: totalPages + 2,
        builder: (BuildContext context, int index) {
          if (index == 0 || index == totalPages + 1) {
            return PhotoViewGalleryPageOptions.customChild(
              child: const SizedBox(),
            );
          } else if (isChapterCommentsPage(index)) {
            return PhotoViewGalleryPageOptions.customChild(
              child: _buildChapterCommentsPage(),
              // 评论页是普通可滚动列表，关闭 PhotoView 手势，避免被双指缩放整页放大
              disableGestures: true,
            );
          } else {
            if (!_preparePageLayout(index)) {
              return _buildPendingLayout(index);
            }
            var (startIndex, endIndex) = getPageImagesRange(index);
            List<String> pageImages = reader.images!.sublist(
              startIndex,
              endIndex,
            );

            photoViewControllers[index] ??= PhotoViewController();

            if (reader.imagesPerPage == 1 || pageImages.length == 1) {
              return _buildSingleImagePage(
                index,
                pageImages[0],
                startIndex,
                photoViewControllers[index],
              );
            }

            // Size-only dependency: MediaQuery.of would also subscribe to
            // viewInsets, rebuilding every live gallery page on each frame of
            // the IME animation while typing in the embedded comments (#107).
            final viewportSize = MediaQuery.sizeOf(context);
            for (var image = startIndex; image < endIndex; image++) {
              _releaseAfterBuild(_createImageProvider(image + 1, context));
            }
            // The spread's child fills the viewport; scaling its initial zoom by
            // the reader-wide factor shrinks it with margins (< 1) or enlarges
            // it past the viewport (> 1), the overhang clipped.
            final spreadFactor = _imageScaleFactor;
            return PhotoViewGalleryPageOptions.customChild(
              childSize: viewportSize,
              controller: photoViewControllers[index],
              initialScale: PhotoViewComputedScale.contained * spreadFactor,
              minScale:
                  PhotoViewComputedScale.contained *
                  math.min(1.0, spreadFactor),
              maxScale: PhotoViewComputedScale.covered * 10.0,
              child: buildPageImages(pageImages, startIndex),
            );
          }
        },
        pageController: controller,
        loadingBuilder: (context, event) {
          return PhotoView.customChild(
            childSize: MediaQuery.sizeOf(context),
            initialScale: PhotoViewComputedScale.contained,
            minScale: PhotoViewComputedScale.contained * 1.0,
            maxScale: PhotoViewComputedScale.covered * 10.0,
            backgroundDecoration: BoxDecoration(
              color: reader.readerBackgroundColor,
            ),
            child: Center(
              child: SizedBox(
                width: 20.0,
                height: 20.0,
                child: CircularProgressIndicator(
                  backgroundColor: context.colorScheme.surfaceContainerHigh,
                  value: event == null || event.expectedTotalBytes == null
                      ? null
                      : event.cumulativeBytesLoaded / event.expectedTotalBytes!,
                ),
              ),
            ),
          );
        },
        onPageChanged: (i) {
          if (i == 0) {
            if (reader.isFirstChapterOfGroup ||
                !reader.toPrevChapter(toLastPage: true)) {
              controller.jumpToPage(1);
            }
          } else if (i == totalPages + 1) {
            if (reader._canContinueCloud) {
              controller.jumpToPage(totalPages);
              reader._advanceCloud();
            } else if (reader.isLastChapterOfGroup || !reader.toNextChapter()) {
              controller.jumpToPage(totalPages);
            }
          } else {
            reader.setPage(i);
            _preparePageLayout(i);
            _releaseUnusedWatches();
            _schedulePrecache(i);
            context.readerScaffold.update();
            // Auto close toolbar when entering chapter comments page
            if (isChapterCommentsPage(i) && context.readerScaffold.isOpen) {
              context.readerScaffold.openOrClose();
            }
          }
          // Remove other pages' controllers to reset their state.
          var keys = photoViewControllers.keys.toList();
          for (var key in keys) {
            if (key != i) {
              photoViewControllers.remove(key);
            }
          }
        },
      ),
    );
    // Swipes and page animations have to park the model too: a fling sends no
    // further events, so the shared helper re-arms its own idle timer.
    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        AcnetUpscaler.notifyScrollActivity();
        return false;
      },
      child: NotificationListener<ScrollEndNotification>(
        onNotification: _onPagerSettled,
        child: gallery,
      ),
    );
  }

  /// A page with one image, or one half of a cut landscape image. Once
  /// decoded, a [ComicImage] draws it, so the enhancement applies and copying,
  /// saving and the enhancement preview find it. Until then PhotoView loads
  /// it, since a custom child is scaled with the page and would shrink the
  /// loading and error views. The child keeps the image's pixel size, so the
  /// zoom steps (fit, fill, one image pixel per pixel) are unchanged.
  /// Reader-wide "图片缩放" (image scale) factor from the mergeDoublePageSize
  /// setting: 1 fits the screen, below 1 leaves a margin, above 1 zooms in and
  /// the overhang is clipped. Shared by every reading mode.
  double get _imageScaleFactor {
    final raw = appdata.settings.getReaderSetting(
      reader.cid,
      reader.type.sourceKey,
      'mergeDoublePageSize',
    );
    final percent = raw is num ? raw.toDouble() : 100;
    return (percent / 100).clamp(0.2, 3.0);
  }

  /// Providers seen for a page before its sharp copy existed. The same
  /// provider object (same key) is kept as the base layer when that copy
  /// lands, so the decoded scan is not resolved a second time.
  final _rawProviders = <String, ReaderImageProvider>{};

  /// One gallery tile with its current image as the base layer.
  ///
  /// The base keeps the same provider for the page's whole life, so when the
  /// sharp copy lands its decoded frame is still there underneath. A page
  /// that opens with a sharp copy already on disk shows the raw scan first
  /// and fades the sharp in only after it has painted; this is the layering
  /// the continuous reader uses to avoid a blank frame.
  Widget _layeredImage({
    required String imageKey,
    required int page,
    required double? width,
    required double? height,
    required BoxFit fit,
    required AlignmentGeometry alignment,
  }) {
    Widget bitmap(
      ReaderImageProvider image, {
      VoidCallback? onImageReady,
      bool track = true,
      bool preview = false,
    }) {
      return ComicImage(
        gaplessPlayback: true,
        image: image,
        width: width,
        height: height,
        fit: fit,
        alignment: alignment,
        // A preview is already a downscaled stand-in; filtering it again only
        // costs raster time. The final layer stays sharp when the reader is
        // at rest and drops to low while a turn animates.
        filterQuality: preview || reader.isPageAnimating
            ? FilterQuality.low
            : FilterQuality.medium,
        loadingPlaceholder: _staticPagePlaceholder(),
        // The pager only builds the pages around the one on screen, so a turn
        // must start decoding at once. ScrollAwareImageProvider would postpone
        // it until the pager settled and the page arrived blank.
        deferImageLoading: false,
        onImageReady: onImageReady,
        onInit: track ? (state) => imageStates.add(state) : null,
        onDispose: track ? (state) => imageStates.remove(state) : null,
      );
    }

    if (!AcnetUpscaler.instance.isEnabled) {
      // Without an enhanced copy there is no second, much larger decode to
      // hide: the normal provider is the scan itself and the preload window
      // already keeps it warm.
      return RepaintBoundary(
        child: bitmap(_createImageProviderFromKey(imageKey, context, page)),
      );
    }
    final sharp = _createImageProviderFromKey(imageKey, context, page);
    // The final image is already decoded: draw it directly. The layered shape
    // is kept for pages that still need a first frame, so when the provider
    // stamp changes the widget (and its decoded frame) survives.
    if (_isDecoded(sharp)) {
      _rawProviders[imageKey] = sharp;
      return RepaintBoundary(
        child: ReaderPageLayers(
          page: page,
          base: bitmap(sharp),
          sharpKind: null,
          initiallyReady: false,
          sharpIdentity: null,
          sharpBuilder: (_) => null,
        ),
      );
    }
    // Still decoding: paint the screen-sized preview at once and fade the real
    // page in over it. Without this the first frame of a turn was the page's
    // background (white in the light theme) for as long as a full scan took to
    // decode. It applies whether or not an enhanced copy exists.
    final previous = _rawProviders[imageKey];
    final cachedBase = previous?.translationKey == sharp.translationKey &&
        previous?.letteringVariant == sharp.letteringVariant ? previous : null;
    final base = cachedBase ?? _previewProvider(page - 1);
    return RepaintBoundary(
      child: ReaderPageLayers(
        page: page,
        base: bitmap(base, track: false, preview: cachedBase == null),
        sharpKind: ReaderSharpLayerKind.bitmap,
        initiallyReady: false,
        sharpIdentity: sharp,
        sharpBuilder: (onReady) => bitmap(
          sharp,
          onImageReady: () {
            // Warm base for the next provider swap (raw -> enhanced copy).
            if (_isCurrentImage(sharp, page - 1)) {
              _rawProviders[imageKey] = sharp;
            }
            onReady();
          },
        ),
      ),
    );
  }

  PhotoViewGalleryPageOptions _buildSingleImagePage(
    int page,
    String imageKey,
    int imageIndex,
    PhotoViewController? controller,
  ) {
    final display = _displayProvider(imageIndex);
    final fillScreen = reader.effectiveSetting('galleryFillScreen') == true;
    final factor = _imageScaleFactor;
    final baseScale = fillScreen
        ? PhotoViewComputedScale.covered
        : PhotoViewComputedScale.contained;
    final initialScale = baseScale * factor;
    final minScale = factor < 1
        ? PhotoViewComputedScale.contained * factor
        : fillScreen
        ? PhotoViewComputedScale.contained * 1.0
        : null;
    final maxScale = PhotoViewComputedScale.covered * 10.0;
    // Watched first: a cached image reports its size right away.
    _watchImage(display, imageIndex);
    final size = reader.imageSizeOf(imageIndex);
    if (size == null) {
      _awaitingDecode.add(imageIndex);
      return PhotoViewGalleryPageOptions(
        filterQuality: reader.isPageAnimating
            ? FilterQuality.low
            : FilterQuality.medium,
        controller: controller,
        imageProvider: _previewProvider(imageIndex),
        initialScale: initialScale,
        minScale: minScale,
        maxScale: maxScale,
        errorBuilder: (_, error, s, retry) {
          return NetworkError(
            message: error.toString(),
            retry: () {
              _decodeErrors.remove(display);
              retry();
              _watchImage(display, imageIndex);
            },
          );
        },
      );
    }
    if (!_isDecoded(display)) _awaitingDecode.add(imageIndex);
    final half = reader.galleryLayout.halfOf(page);
    final childSize = half == null ? size : Size(size.width / 2, size.height);
    final rightFirst = reader.galleryWidePageSplit == WidePageSplit.rightFirst;
    final showsRight = rightFirst == (half == GalleryHalf.first);
    final alignment = half == null
        ? Alignment.center
        : showsRight
        ? Alignment.centerRight
        : Alignment.centerLeft;
    _releaseAfterBuild(display);
    return PhotoViewGalleryPageOptions.customChild(
      controller: controller,
      childSize: childSize,
      initialScale: initialScale,
      minScale: minScale,
      maxScale: maxScale,
      // A box of the image's (or the half's) shape: `cover` draws the image
      // whole, or crops it to the half the alignment picks.
      child: _layeredImage(
        imageKey: imageKey,
        page: imageIndex + 1,
        width: childSize.width,
        height: childSize.height,
        fit: BoxFit.cover,
        alignment: alignment,
      ),
    );
  }

  Widget buildPageImages(List<String> images, int startIndex) {
    // A merge always lays the two pages out beside each other, the way a
    // printed spread does, whatever the gallery's own scroll axis is.
    final merge = reader.doublePageMerge;
    Axis axis = merge.isOn
        ? Axis.horizontal
        : (reader.mode == ReaderMode.galleryTopToBottom)
        ? Axis.vertical
        : Axis.horizontal;

    final order = galleryPageOrder(
      images,
      startIndex,
      rightToLeft: merge.isOn
          ? merge.rightToLeft
          : reader.mode == ReaderMode.galleryRightToLeft,
    );

    List<Widget> imageWidgets;

    if (order.length == 2) {
      imageWidgets = [
        Expanded(
          child: _layeredImage(
            imageKey: order[0].$1,
            page: order[0].$2,
            width: double.infinity,
            height: double.infinity,
            fit: BoxFit.contain,
            alignment: axis == Axis.vertical
                ? Alignment.bottomCenter
                : Alignment.centerRight,
          ),
        ),
        Expanded(
          child: _layeredImage(
            imageKey: order[1].$1,
            page: order[1].$2,
            width: double.infinity,
            height: double.infinity,
            fit: BoxFit.contain,
            alignment: axis == Axis.vertical
                ? Alignment.topCenter
                : Alignment.centerLeft,
          ),
        ),
      ];
    } else {
      imageWidgets = order.map((entry) {
        final (imageKey, number) = entry;
        return Expanded(
          child: _layeredImage(
            imageKey: imageKey,
            page: number,
            width: null,
            height: null,
            fit: BoxFit.contain,
            alignment: Alignment.center,
          ),
        );
      }).toList();
    }

    // 桌面端画廊的“页面间隙”：横屏且同一屏放了两张以上图片时，
    // 在图片之间留出连续模式同一个设置值，让并排/上下两张图有明确边界。
    // 手机端保持原来的无间隙排版，避免影响现有观感。
    final gap = App.isWindows && !reader.isPortrait && images.length >= 2
        ? _galleryPageGap
        : 0.0;
    if (gap <= 0) {
      return axis == Axis.vertical
          ? Column(children: imageWidgets)
          : Row(children: imageWidgets);
    }
    final spaced = <Widget>[];
    for (var i = 0; i < imageWidgets.length; i++) {
      if (i > 0) {
        spaced.add(
          axis == Axis.vertical ? SizedBox(height: gap) : SizedBox(width: gap),
        );
      }
      spaced.add(imageWidgets[i]);
    }
    return axis == Axis.vertical
        ? Column(children: spaced)
        : Row(children: spaced);
  }

  double get _galleryPageGap {
    final raw = appdata.settings.getReaderSetting(
      reader.cid,
      reader.type.sourceKey,
      'readerPageSpacing',
    );
    return raw is num ? raw.toDouble() : 0.0;
  }

  @override
  Future<void> animateToPage(int page) async {
    // Surface-ready gate: start the slide only once the destination can paint
    // a frame. The outgoing page stays on screen during the (capped) wait, so
    // this is not a blank frame either.
    await _ensurePagePreview(page);
    if (!mounted) return;
    if ((page - controller.page!.round()).abs() > 1) {
      controller.jumpToPage(page > controller.page! ? page - 1 : page + 1);
    }
    await controller.animateToPage(
      page,
      duration: const Duration(milliseconds: 200),
      curve: Curves.ease,
    );
  }

  @override
  void toPage(int page) {
    // No animation to cover a cold page: start its preview now anyway. The
    // jump itself must stay synchronous so the reader/page model agree.
    if (!_pagePreviewReady(page)) unawaited(_ensurePagePreview(page));
    controller.jumpToPage(page);
  }

  @override
  bool turnPage(bool forward) => false; // gallery 用默认按页码翻页

  @override
  bool jumpToChapter(int chapter, {bool toLastPage = false}) => false; // gallery keyed by chapter; uses the default remount path

  @override
  void syncAutoScroll() {} // gallery always turns pages on the reader's countdown

  @override
  bool get isImageZoomed {
    // 每页各自一个 PhotoViewController，取当前页的判断缩放；评论页等无控制器视为未缩放。
    final controller = photoViewControllers[reader.page];
    final scale = controller?.scale;
    if (scale == null) return false;
    // 与本页的初始缩放（fit/铺满屏幕时为 covered，非 1.0）比较，铺满屏幕模式下
    // 静止态就大于 1 也不误判为放大。
    final initial = controller!.getInitialScale?.call() ?? 1.0;
    return scale > initial * 1.01;
  }

  @override
  void handleDoubleTap(Offset location) {
    if (reader.effectiveSetting('quickCollectImage') == 'DoubleTap') {
      context.readerScaffold.addImageFavorite();
      return;
    }
    // 评论页等非图片页没有对应的 PhotoViewController，置空保护避免空指针
    var controller = photoViewControllers[reader.page];
    controller?.onDoubleClick?.call();
  }

  @override
  void handleLongPressDown(Offset location) {
    if (!reader.effectiveSetting('enableLongPressToZoom') || fingers != 1) {
      return;
    }
    var photoViewController = photoViewControllers[reader.page];
    if (photoViewController == null) return;
    double target = photoViewController.getInitialScale!.call()! * 1.75;
    var size = reader.size;
    Offset zoomPosition;
    if (reader.effectiveSetting('longPressZoomPosition') != 'center') {
      zoomPosition = Offset(
        size.width / 2 - location.dx,
        size.height / 2 - location.dy,
      );
    } else {
      zoomPosition = Offset(0, 0);
    }
    photoViewController.animateScale?.call(target, zoomPosition);
    isLongPressing = true;
  }

  @override
  void handleLongPressUp(Offset location) {
    if (!reader.effectiveSetting('enableLongPressToZoom') || !isLongPressing) {
      return;
    }
    var photoViewController = photoViewControllers[reader.page];
    if (photoViewController == null) {
      isLongPressing = false;
      return;
    }
    double target = photoViewController.getInitialScale!.call()!;
    photoViewController.animateScale?.call(target);
    isLongPressing = false;
  }

  Timer? keyRepeatTimer;

  @override
  void handleKeyEvent(KeyEvent event) {
    bool? forward;
    if (reader.mode == ReaderMode.galleryLeftToRight &&
        event.logicalKey == LogicalKeyboardKey.arrowRight) {
      forward = true;
    } else if (reader.mode == ReaderMode.galleryRightToLeft &&
        event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      forward = true;
    } else if (reader.mode == ReaderMode.galleryTopToBottom &&
        event.logicalKey == LogicalKeyboardKey.arrowDown) {
      forward = true;
    } else if (reader.mode == ReaderMode.galleryTopToBottom &&
        event.logicalKey == LogicalKeyboardKey.arrowUp) {
      forward = false;
    } else if (reader.mode == ReaderMode.galleryLeftToRight &&
        event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      forward = false;
    } else if (reader.mode == ReaderMode.galleryRightToLeft &&
        event.logicalKey == LogicalKeyboardKey.arrowRight) {
      forward = false;
    }
    if (event is KeyDownEvent) {
      if (keyRepeatTimer != null) {
        keyRepeatTimer!.cancel();
        keyRepeatTimer = null;
      }
      if (forward == true) {
        reader.toPage(reader.page + 1);
      } else if (forward == false) {
        reader.toPage(reader.page - 1);
      }
    }
    if (event is KeyRepeatEvent && keyRepeatTimer == null) {
      keyRepeatTimer = Timer.periodic(
        reader.enablePageAnimation(reader.cid, reader.type)
            ? const Duration(milliseconds: 200)
            : const Duration(milliseconds: 50),
        (timer) {
          if (!mounted) {
            timer.cancel();
            return;
          } else if (forward == true) {
            reader.toPage(reader.page + 1);
          } else if (forward == false) {
            reader.toPage(reader.page - 1);
          }
        },
      );
    }
    if (event is KeyUpEvent && keyRepeatTimer != null) {
      keyRepeatTimer!.cancel();
      keyRepeatTimer = null;
    }
  }

  @override
  bool handleOnTap(Offset location) {
    return false;
  }

  @override
  Future<Uint8List?> getImageByOffset(Offset offset) async {
    ReaderImageProvider? provider;
    for (var imageState in imageStates) {
      if (!(imageState as _ComicImageState).containsPoint(offset)) continue;
      final candidate = imageState.widget.image as ReaderImageProvider;
      // A layered page holds both the scan and its sharp copy. Copy/save the
      // sharp one when it is on screen.
      if (provider == null || candidate.enhanceStamp >= provider.enhanceStamp) {
        provider = candidate;
      }
    }
    if (provider == null) return null;
    if(provider.imageKey.startsWith(DownloadCbz.prefix)) return DownloadCbz.read(provider.imageKey);
    if (provider.imageKey.startsWith("file://")) {
      return await File(provider.imageKey.substring(7)).readAsBytes();
    } else {
      final cache = await CacheManager().findCache(
        "${provider.imageKey}@${provider.sourceKey}@${provider.cid}@${provider.eid}",
      );
      return cache?.readAsBytes();
    }
  }

  @override
  String? getImageKeyByOffset(Offset offset) {
    var range = getCurrentPageImageRange();
    if (range == null) return null;

    var (startIndex, endIndex) = range;
    int actualImageCount = endIndex - startIndex;

    if (actualImageCount == 1) {
      return reader.images![startIndex];
    }

    for (var imageState in imageStates) {
      if ((imageState as _ComicImageState).containsPoint(offset)) {
        var imageKey =
            (imageState.widget.image as ReaderImageProvider).imageKey;
        int index = reader.images!.indexOf(imageKey);
        if (index >= startIndex && index < endIndex) {
          return imageKey;
        }
      }
    }

    return reader.images![startIndex];
  }
}

/// The images of a multi-image gallery page in the order they are laid out,
/// each with its 1-based number in the chapter. Right-to-left reading lays
/// them out reversed, but every image keeps its own number: translations
/// and custom image processing are addressed by it.
List<(String, int)> galleryPageOrder(
  List<String> imageKeys,
  int startIndex, {
  required bool rightToLeft,
}) {
  final order = [
    for (var i = 0; i < imageKeys.length; i++)
      (imageKeys[i], startIndex + i + 1),
  ];
  return rightToLeft ? order.reversed.toList() : order;
}
