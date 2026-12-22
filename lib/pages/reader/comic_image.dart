part of 'reader.dart';

class ComicImage extends StatefulWidget {
  /// Height / width reserved before a page's own size is known.
  ///
  /// A 300 px placeholder made a cold chapter look like twenty short rows: the
  /// sliver's two-screen cache extent built and downloaded all of them in the
  /// first frame. Comic pages are usually portrait (the common 1200x1885 scan
  /// is 1.57), so reserving that shape keeps the window to roughly four pages
  /// until the codec or the header probe reports the real size.
  static const double unknownPageAspectRatio = 1.5;

  /// Best guess at a typical page shape for pages nobody has measured yet.
  ///
  /// The fixed [unknownPageAspectRatio] is off by 5% against the real 1.58
  /// shape of this device's scans, and 5% of a 1200 px page is 60 px of shift
  /// the moment the page grows to its real height. A chapter's pages nearly
  /// always come from one scan run, so the median of the pages measured so far
  /// in this reader predicts an unmeasured one to well under a percent — which
  /// is what keeps [resolveLayout]'s pin invisible instead of a letterbox.
  static double get defaultAspectRatio => _ComicImageState._defaultAspectRatio;

  /// Modified from flutter Image
  ComicImage({
    required ImageProvider image,
    super.key,
    double scale = 1.0,
    this.semanticLabel,
    this.excludeFromSemantics = false,
    this.width,
    this.height,
    this.color,
    this.opacity,
    this.colorBlendMode,
    this.fit,
    this.alignment = Alignment.center,
    this.repeat = ImageRepeat.noRepeat,
    this.centerSlice,
    this.matchTextDirection = false,
    this.gaplessPlayback = false,
    this.filterQuality = FilterQuality.medium,
    this.isAntiAlias = false,
    Map<String, String>? headers,
    int? cacheWidth,
    int? cacheHeight,
    this.onInit,
    this.onDispose,
    this.onImageReady,
    this.widePageSplit = WidePageSplit.off,
    this.pageKey,
    this.placeholderAspectRatio = unknownPageAspectRatio,
    this.deferImageLoading = true,
    this.loadingPlaceholder,
  }) : image = ResizeImage.resizeIfNeeded(cacheWidth, cacheHeight, image),
       assert(cacheWidth == null || cacheWidth > 0),
       assert(cacheHeight == null || cacheHeight > 0);

  final ImageProvider image;

  final String? semanticLabel;

  final bool excludeFromSemantics;

  final double? width;

  final double? height;

  final bool gaplessPlayback;

  final bool matchTextDirection;

  final Rect? centerSlice;

  final ImageRepeat repeat;

  final AlignmentGeometry alignment;

  final BoxFit? fit;

  final BlendMode? colorBlendMode;

  final FilterQuality filterQuality;

  final Animation<double>? opacity;

  final Color? color;

  final bool isAntiAlias;

  final void Function(State<ComicImage> state)? onInit;

  final void Function(State<ComicImage> state)? onDispose;

  /// Called once when the first frame of the current provider is ready.
  /// Used by the layered raw -> enhanced swap to start its fade only after the
  /// enhanced layer has pixels to show.
  final VoidCallback? onImageReady;

  /// Cuts a landscape page into two stacked halves. Only takes effect with an
  /// unbounded [width], as in the vertical continuous reader.
  final WidePageSplit widePageSplit;

  /// Stable identity of the page, independent of the provider instance.
  ///
  /// The reader swaps an entry from the raw scan to the enhanced copy by
  /// changing the provider (and from an external texture back to a bitmap when
  /// a slot is recycled). Both replace the widget state, so the decoded size
  /// of the new provider is not known for a frame. Keeping the last size under
  /// this key lets the page keep its height instead of falling back to the
  /// default placeholder.
  final String? pageKey;

  /// Height / width reserved while the page's own size is still unknown.
  ///
  /// The fixed 1.5 fallback is only right for a typical portrait scan. A
  /// landscape page, a wide spread, or a long-strip page changes the row
  /// height when it decodes, which shifts everything below it and shows up as
  /// a vertical jump when a slow scroll comes to rest. Continuous mode passes
  /// the nearest known page ratio from the same chapter here, so the
  /// placeholder and the decoded page occupy the same height (the same
  /// reservation mihon-webdav's WebtoonPageHolder makes with knownAspectRatio).
  final double placeholderAspectRatio;

  /// Whether Flutter may postpone this image while the view scrolls fast.
  ///
  /// The default is right for pages far outside the viewport: decoding them
  /// mid-fling would only compete for the frame budget. Pages around the one
  /// on screen must keep loading even while moving, otherwise they arrive as
  /// blank placeholders and pop in after the scroll stops.
  final bool deferImageLoading;

  /// Paint this instead of the animated loading indicator while the image is
  /// still decoding. Gallery turns use a static page shape so a page switch
  /// does not read as an animation when page animations are off.
  final Widget? loadingPlaceholder;

  static void clear() => _ComicImageState.clear();

  /// The size already known for [pageKey], if any.
  ///
  /// Continuous mode asks this before an image has been decoded so a page
  /// keeps the height it will eventually occupy instead of falling back to the
  /// placeholder and growing under the viewport.
  static Size? knownPageSize(String pageKey) =>
      _ComicImageState._pageSizes[pageKey];

  /// The page key whose pinned height a later measurement contradicted.
  ///
  /// This is the escape hatch from [resolveLayout]'s pin. It stays silent while
  /// the estimate holds, so learning sizes never reflows a page during a
  /// scroll; only a page whose estimate was far enough out to be visible as a
  /// letterbox (a landscape spread estimated as a portrait page, say) asks for
  /// a relayout — and it gets one relayout, once.
  static final ValueNotifier<String?> layoutOutlier = ValueNotifier<String?>(
    null,
  );

  /// Records [size] for [pageKey] before the first decode finishes.
  ///
  /// The reader learns it from the encoded header while preloading the page,
  /// which is much earlier than the codec reports the decoded image.
  static void rememberPageSize(String pageKey, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    _ComicImageState._pageSizes[pageKey] = size;
    final ratio = size.height / size.width;
    _noteAspectRatio(ratio);
    final pinned = _ComicImageState._lockedLayouts[pageKey];
    // Only a page whose pin is far enough out to letterbox visibly asks for a
    // relayout. Anything closer keeps its row, because re-laying a page out
    // while it scrolls is a jump of everything below it — see [resolveLayout].
    if (pinned != null && !_lockTolerance(pinned, ratio)) {
      // Clear first so re-adopting the same key fires again after a rebuild.
      layoutOutlier.value = null;
      layoutOutlier.value = pageKey;
    }
  }

  static void _noteAspectRatio(double ratio) =>
      _ComicImageState._noteAspectRatio(ratio);

  /// Measures [pageKey] from the encoded header already on disk, so the page
  /// has its real height before its first layout instead of starting at an
  /// estimate. No-op when the bytes are not cached yet.
  ///
  /// Reads 4 KB, which covers the SOF marker of any JPEG a comic source
  /// serves and the IHDR chunk of a PNG.
  static Future<void> measureFromCache(
    String pageKey,
    String diskKey, {
    File? cachedFile,
  }) async {
    if (_ComicImageState._pageSizes.containsKey(pageKey)) return;
    try {
      final file = cachedFile ?? await CacheManager().findCache(diskKey);
      if (file == null) return;
      final builder = BytesBuilder(copy: false);
      await for (final chunk in file.openRead(0, 4096)) {
        builder.add(chunk);
        if (builder.length >= 4096) break;
      }
      if (builder.isEmpty) return;
      final size = ImageHeaderSize.parse(builder.takeBytes());
      if (size != null) rememberPageSize(pageKey, size);
    } catch (_) {
      // Only an optimisation: the codec reports the size when it decodes.
    }
  }

  /// Measures many pages at once, for a chapter whose page list just arrived.
  ///
  /// Same idea as [measureFromCache], but it walks the whole chapter so the
  /// pages that have not been built yet are already measured when their turn
  /// comes — which is what lets continuous mode pin their heights at the real
  /// ratio instead of at an estimate. Only the cached files are read, and only
  /// their headers; a page that is not on disk is left for its download.
  static Future<void> measureChapterFromCache(
    List<String> pageKeys,
    String Function(String pageKey) diskKeyOf,
  ) async {
    var measured = 0;
    for (final pageKey in pageKeys) {
      if (_ComicImageState._pageSizes.containsKey(pageKey)) continue;
      await measureFromCache(pageKey, diskKeyOf(pageKey));
      if (_ComicImageState._pageSizes.containsKey(pageKey)) measured++;
    }
    if (measured > 0) {
      Log.info(
        'ReaderSize',
        'source=disk-header pages=$measured/${pageKeys.length} '
            'default=${_ComicImageState._defaultAspectRatio.toStringAsFixed(3)}',
      );
    }
  }

  /// Pins [pageKey] to [ratio] (height / width) unless a close enough lock
  /// already exists, and returns the ratio to use.
  ///
  /// [exact] says the caller read [ratio] from a decoded or known page size
  /// rather than from the placeholder estimate. A lock taken from an estimate
  /// is only a guess, so it has to yield to a real size that differs from it by
  /// more than [_lockTolerance] — otherwise a landscape scan first seen before
  /// its header arrived would stay pinned to a portrait placeholder height for
  /// the whole session, letterboxing it to half its size. Within the
  /// tolerance the estimate is kept: a couple of percent of letterboxing is
  /// invisible, while the reflow it avoids is exactly the jump being fixed.
  static double resolveLayout(
    String pageKey,
    double ratio, {
    required bool exact,
  }) {
    if (!ratio.isFinite || ratio <= 0) return ratio;
    final locked = _ComicImageState._lockedLayouts[pageKey];
    if (locked != null) {
      // A lock taken from the bare fallback is not an estimate, it is the
      // *absence* of one: it means neither this page nor any page of its
      // chapter had been measured when the row was first laid out. It must
      // lose to the first real measurement even though the difference is
      // inside [_lockTolerance] — every page of a ~1.60 chapter is only 6.4%
      // from 1.5, so the tolerance would otherwise hold the whole chapter a
      // few percent narrower than its row, each page by a different amount,
      // and put each page's left edge on a different sub-pixel phase.
      //
      // This costs one reflow, at the moment the first page's size becomes
      // known — which is during the chapter's opening, not during a scroll,
      // because by then the chapter has been measured. It is the same single
      // reflow the estimate-vs-real transition always had.
      final fromFallback = (locked - unknownPageAspectRatio).abs() < 0.0001;
      // Keep the pinned height unless the real size is far enough off to be
      // *seen* as letterboxing.
      //
      // The tolerance is what stops a reflow. A page's own size arrives one
      // frame or one page later than the estimate that reserved its row, and
      // pages of one scan run differ from their chapter's median by a percent
      // or two. Yielding on every real size — which an earlier revision did,
      // on the theory that an estimate should never win — re-laid out a page
      // *while it was scrolling*, measured on device as +7.7 px and -28.0 px
      // jumps of everything below it. That is the jitter itself. Two percent
      // of letterboxing is invisible; a 28 px jump is not.
      //
      // The estimate only has to lose when it was badly wrong — a landscape
      // spread reserved as a portrait page, or a chapter whose pages had not
      // been measured yet. Those are an order of magnitude outside the
      // tolerance, so they still yield, and they yield once.
      if (exact && fromFallback) {
        _ComicImageState._lockedLayouts[pageKey] = ratio;
        return ratio;
      }
      if (_lockTolerance(locked, ratio) || !exact) return locked;
      _ComicImageState._lockedLayouts[pageKey] = ratio;
      return ratio;
    }
    _ComicImageState._lockedLayouts[pageKey] = ratio;
    return ratio;
  }

  /// Snaps a page's main-axis extent onto the physical pixel grid.
  ///
  /// A page's height is `width * ratio`, and that is almost never a whole
  /// number of physical pixels: at a 2.325 device pixel ratio a 1376 pt row is
  /// 3199.2 px, another row is 3208.5 px, another 3196.875 px. Two consequences,
  /// both visible only where a page boundary is on screen:
  ///  * the seam between two pages is drawn with its edges straddling
  ///    different pixel fractions, so the background shows through a sliver of
  ///    it and the antialiasing differs page to page;
  ///  * as the scroll offset's fractional part changes, each seam's sampling
  ///    phase changes with it, so the same boundary looks different the next
  ///    time it scrolls into view.
  ///
  /// Rounding each row's extent to a whole physical pixel puts every seam on
  /// the same grid: neighbouring edges then meet exactly, and the phase no
  /// longer depends on where the scroll happens to stop.
  ///
  /// The correction is applied to the *ratio* so the page keeps sharing one
  /// value with [resolveLayout]'s lock and every measurement of the same page
  /// agrees. Returns [extent] unchanged when it is not finite, or when the
  /// caller asked for no snapping.
  static double snapToPhysicalPixels(double extent, double devicePixelRatio) {
    if (!extent.isFinite || extent <= 0) return extent;
    if (!devicePixelRatio.isFinite || devicePixelRatio <= 0) return extent;
    final physical = extent * devicePixelRatio;
    final snapped = physical.roundToDouble() / devicePixelRatio;
    // A tolerance of one ten-thousandth of a pixel: if the extent already sits
    // on the grid, return it untouched so the caller's value does not drift.
    if ((snapped - extent).abs() < 0.0001) return extent;
    return snapped;
  }

  /// How far a real size may differ from an estimated lock before the estimate
  /// is discarded. Long pages compare in log space so the tolerance scales
  /// with the page's own height instead of favouring short pages.
  static bool _lockTolerance(double locked, double actual) =>
      (math.log(actual / locked)).abs() <= 0.08;

  @override
  State<ComicImage> createState() => _ComicImageState();
}

/// Display late pixels immediately, but keep the existing row extent while
/// the viewport moves. Only rows that actually need a correction subscribe.
mixin _StablePageExtent<T extends StatefulWidget> on State<T> {
  ValueListenable<bool>? _waitingForRest;

  bool _isOnScreen({double margin = 0}) {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return false;
    // `getInheritedWidgetOfExactType` rather than `MediaQuery.maybeSizeOf`:
    // this runs from an async callback, outside build, and registering an
    // inherited dependency there is an error.
    final screen = context.getInheritedWidgetOfExactType<MediaQuery>()?.data.size;
    if (screen == null) return false;
    final topLeft = box.localToGlobal(Offset.zero);
    // [margin] is a fraction of the viewport height by which the screen rect
    // is grown on both ends: `1.0` means "within one screen of being visible".
    final lead = screen.height * margin;
    return topLeft.dy < screen.height + lead &&
        topLeft.dy + box.size.height > -lead &&
        topLeft.dx < screen.width * (1 + margin) &&
        topLeft.dx + box.size.width > -screen.width * margin;
  }

  // In either half of a centered viewport, resizing a row past the far
  // paint edge affects only rows further away. Resolve those before they
  // enter the viewport. A row behind the reading position is different:
  // changing it can still move every visible page.
  bool _beyondPaintEdge(BuildContext context) {
    RenderObject? row = context.findAncestorRenderObjectOfType<RenderBox>();
    while (row != null && row is! RenderSliver) {
      final data = row.parentData;
      if (data is SliverMultiBoxAdaptorParentData) {
        final offset = data.layoutOffset;
        final list = row.parent;
        if (offset == null || list is! RenderSliverList || !list.attached) {
          return false;
        }
        final constraints = list.constraints;
        return offset > constraints.scrollOffset + constraints.remainingPaintExtent;
      }
      row = row.parent;
    }
    return false;
  }

  double _pageExtentRatio(
    BuildContext layoutContext,
    String key,
    double ratio, {
    required bool exact,
  }) {
    final locked = _ComicImageState._lockedLayouts[key];
    if (exact && locked != null && locked != ratio &&
        ((locked - ComicImage.unknownPageAspectRatio).abs() < 0.0001 ||
            !ComicImage._lockTolerance(locked, ratio))) {
      final position = Scrollable.maybeOf(layoutContext)?.position;
      final moving = position == null ? null : _pageMotion(position);
      if (moving != null && moving.value && !_beyondPaintEdge(layoutContext)) {
        if (_waitingForRest != moving) {
          _waitingForRest?.removeListener(_applyExtent);
          _waitingForRest = moving;
          moving.addListener(_applyExtent);
        }
        return locked;
      }
    }
    return ComicImage.resolveLayout(key, ratio, exact: exact);
  }

  void _applyExtent() {
    if (_waitingForRest?.value != false) return;
    _waitingForRest?.removeListener(_applyExtent);
    _waitingForRest = null;
    // A position can become idle during layout. Recheck movement on build.
    SchedulerBinding.instance.scheduleFrameCallback((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _waitingForRest?.removeListener(_applyExtent);
    super.dispose();
  }
}

class _ComicImageState extends State<ComicImage>
    with WidgetsBindingObserver, _StablePageExtent<ComicImage> {
  ImageStream? _imageStream;
  ImageInfo? _imageInfo;
  bool _readyNotified = false;
  ImageChunkEvent? _loadingProgress;
  bool _isListeningToStream = false;
  late bool _invertColors;
  int? _frameNumber;
  bool _wasSynchronouslyLoaded = false;
  late DisposableBuildContext<State<ComicImage>> _scrollAwareContext;
  Object? _lastException;
  ImageStreamCompleterHandle? _completerHandle;

  static final Map<int, Size> _cache = {};

  /// Last decoded size per [ComicImage.pageKey].
  static final Map<String, Size> _pageSizes = {};

  /// The row height (as height / width) each page has been pinned to.
  ///
  /// Reserving an estimate is only half the job: the estimate is a guess, and
  /// when the real size arrives the page's row grows or shrinks. Inside the
  /// continuous reader that is a positional jump — a page *above* the viewport
  /// grows by 5% and shoves the picture under the finger by exactly that much,
  /// and a page that grows while it is on screen rescales visibly. Nobody
  /// notices a page whose height is a few percent off at the far end of a
  /// scroll; everybody notices the picture sliding under the finger. So the
  /// height a page is first laid out at is kept and `BoxFit.contain` centres
  /// the picture inside it. The estimate comes from the neighbouring pages of
  /// the same chapter, so the error is a few percent rather than the 20~30% a
  /// fixed ratio would give a landscape or long-strip page. See
  /// [ComicImage.resolveLayout] for when a real size overrides the estimate.
  static final Map<String, double> _lockedLayouts = {};

  /// Ratios of the pages this reader has learned a size for (bounded).
  static final List<double> _aspectSamples = <double>[];

  /// Median of [_aspectSamples], used for pages nobody has measured yet.
  static double _defaultAspectRatio = ComicImage.unknownPageAspectRatio;

  static void _noteAspectRatio(double ratio) {
    // Portrait pages only. A chapter's opening pages are often a landscape
    // spread (a cover, a double-page illustration), and with only a handful of
    // measurements the median of a mixed sample landed on the landscape page —
    // measured default=0.943 from five pages, i.e. every unmeasured page
    // reserved at 6% less than the portrait constant it replaced. The estimate
    // is for the shape of a *page*, and in a reflowed strip that is the
    // portrait shape.
    if (!ratio.isFinite || ratio < 1.0 || ratio > 12) return;
    if (_aspectSamples.length >= 16) _aspectSamples.removeAt(0);
    _aspectSamples.add(ratio);
    final sorted = List<double>.of(_aspectSamples)..sort();
    _defaultAspectRatio = sorted[sorted.length ~/ 2];
  }

  static clear() {
    _cache.clear();
    _pageSizes.clear();
    _lockedLayouts.clear();
    _aspectSamples.clear();
    _defaultAspectRatio = ComicImage.unknownPageAspectRatio;
  }

  /// Whether the page is laid out as two stacked halves.
  bool get isShownSplit {
    final size = _displayedSize;
    return size != null &&
        widget.width == double.infinity &&
        widget.widePageSplit.appliesTo(size);
  }

  /// The size of the image the page should be laid out at.
  ///
  /// Normally this is the decoded size recorded for the provider's key. When
  /// the provider key changes (an enhanced copy replaces the raw scan) the new
  /// key has no entry yet, while [gaplessPlayback] keeps the previous image on
  /// screen. Falling back to the image that is still drawn keeps the page at
  /// its current height; without it the entry used the 300 px placeholder for
  /// a frame and the scroll view visibly jumped when the sharp copy landed.
  Size? get _displayedSize {
    final cached = _cache[widget.image.hashCode];
    if (cached != null) return cached;
    final pageKey = widget.pageKey;
    if (pageKey != null) {
      final known = _pageSizes[pageKey];
      if (known != null) return known;
    }
    final info = _imageInfo;
    if (info == null) return null;
    return Size(info.image.width.toDouble(), info.image.height.toDouble());
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scrollAwareContext = DisposableBuildContext<State<ComicImage>>(this);
    widget.onInit?.call(this);
  }

  @override
  void dispose() {
    assert(_imageStream != null);
    WidgetsBinding.instance.removeObserver(this);
    _stopListeningToStream();
    _completerHandle?.dispose();
    _scrollAwareContext.dispose();
    _replaceImage(info: null);
    widget.onDispose?.call(this);
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    _updateInvertColors();
    _resolveImage();

    if (TickerMode.valuesOf(context).enabled) {
      _listenToStream();
    } else {
      _stopListeningToStream(keepStreamAlive: true);
    }

    super.didChangeDependencies();
  }

  @override
  void didUpdateWidget(ComicImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.image != oldWidget.image) {
      _resolveImage();
    }
  }

  @override
  void didChangeAccessibilityFeatures() {
    super.didChangeAccessibilityFeatures();
    setState(() {
      _updateInvertColors();
    });
  }

  @override
  void reassemble() {
    _resolveImage(); // in case the image cache was flushed
    super.reassemble();
  }

  bool containsPoint(Offset point) {
    if (!mounted) {
      return false;
    }
    var renderBox = context.findRenderObject() as RenderBox;
    var localPoint = renderBox.globalToLocal(point);
    return renderBox.paintBounds.contains(localPoint);
  }

  void _updateInvertColors() {
    _invertColors =
        MediaQuery.maybeInvertColorsOf(context) ??
        SemanticsBinding.instance.accessibilityFeatures.invertColors;
  }

  void _resolveImage() {
    final ImageProvider provider = widget.deferImageLoading
        ? ScrollAwareImageProvider<Object>(
            context: _scrollAwareContext,
            imageProvider: widget.image,
          )
        : widget.image;
    final ImageStream newStream = provider.resolve(
      createLocalImageConfiguration(
        context,
        size: widget.width != null && widget.height != null
            ? Size(widget.width!, widget.height!)
            : null,
      ),
    );
    _updateSourceStream(newStream);
  }

  ImageStreamListener? _imageStreamListener;

  ImageStreamListener _getListener({bool recreateListener = false}) {
    if (_imageStreamListener == null || recreateListener) {
      _lastException = null;
      _imageStreamListener = ImageStreamListener(
        _handleImageFrame,
        onChunk: _handleImageChunk,
        onError: (Object error, StackTrace? stackTrace) {
          setState(() {
            _lastException = error;
          });
        },
      );
    }
    return _imageStreamListener!;
  }

  void _handleImageFrame(ImageInfo imageInfo, bool synchronousCall) {
    setState(() {
      _replaceImage(info: imageInfo);
      _loadingProgress = null;
      _lastException = null;
      _frameNumber = _frameNumber == null ? 0 : _frameNumber! + 1;
      _wasSynchronouslyLoaded = _wasSynchronouslyLoaded | synchronousCall;
    });
    if (!_readyNotified) {
      _readyNotified = true;
      final callback = widget.onImageReady;
      if (callback != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) callback();
        });
      }
    }
  }

  void _handleImageChunk(ImageChunkEvent event) {
    setState(() {
      _loadingProgress = event;
      _lastException = null;
    });
  }

  void _replaceImage({required ImageInfo? info}) {
    final ImageInfo? oldImageInfo = _imageInfo;
    SchedulerBinding.instance.addPostFrameCallback(
      (_) => oldImageInfo?.dispose(),
    );
    _imageInfo = info;
  }

  // Updates _imageStream to newStream, and moves the stream listener
  // registration from the old stream to the new stream (if a listener was
  // registered).
  void _updateSourceStream(ImageStream newStream) {
    if (_imageStream?.key == newStream.key) {
      return;
    }
    _readyNotified = false;

    if (_isListeningToStream) {
      _imageStream!.removeListener(_getListener());
    }

    if (!widget.gaplessPlayback) {
      setState(() {
        _replaceImage(info: null);
      });
    }

    setState(() {
      _loadingProgress = null;
      _frameNumber = null;
      _wasSynchronouslyLoaded = false;
    });

    _imageStream = newStream;
    if (_isListeningToStream) {
      _imageStream!.addListener(_getListener());
    }
  }

  void _listenToStream() {
    if (_isListeningToStream) {
      return;
    }

    _imageStream!.addListener(_getListener());
    _completerHandle?.dispose();
    _completerHandle = null;

    _isListeningToStream = true;
  }

  /// Stops listening to the image stream, if this state object has attached a
  /// listener.
  ///
  /// If the listener from this state is the last listener on the stream, the
  /// stream will be disposed. To keep the stream alive, set `keepStreamAlive`
  /// to true, which create [ImageStreamCompleterHandle] to keep the completer
  /// alive and is compatible with the [TickerMode] being off.
  void _stopListeningToStream({bool keepStreamAlive = false}) {
    if (!_isListeningToStream) {
      return;
    }

    if (keepStreamAlive &&
        _completerHandle == null &&
        _imageStream?.completer != null) {
      _completerHandle = _imageStream!.completer!.keepAlive();
    }

    _imageStream!.removeListener(_getListener());
    _isListeningToStream = false;
  }

  Widget _buildRawImage(
    ui.Image image, {
    required double? width,
    required double? height,
    required BoxFit? fit,
    required AlignmentGeometry alignment,
  }) {
    return RawImage(
      // Do not clone the image, because RawImage is a stateless wrapper.
      // The image will be disposed by the state that owns it (this one, or the
      // enhancement stage for its processed copy) when it is not needed
      // anymore, such as when it is unmounted or when the image stream pushes
      // a new image.
      image: image,
      debugImageLabel: _imageInfo?.debugLabel,
      width: width,
      height: height,
      scale: _imageInfo?.scale ?? 1.0,
      color: widget.color,
      opacity: widget.opacity,
      colorBlendMode: widget.colorBlendMode,
      fit: fit,
      alignment: alignment,
      repeat: widget.repeat,
      centerSlice: widget.centerSlice,
      matchTextDirection: widget.matchTextDirection,
      invertColors: _invertColors,
      isAntiAlias: widget.isAntiAlias,
      filterQuality: widget.filterQuality,
    );
  }

  /// Both halves paint the same decoded image: each cell has exactly half the
  /// page's aspect ratio, so `cover` crops it to one half and the alignment
  /// picks which.
  Widget _buildSplitHalves(ui.Image image, double width, double height) {
    Widget half(Alignment side) => _buildRawImage(
      image,
      width: width,
      height: height / 2,
      fit: BoxFit.cover,
      alignment: side,
    );
    final rightFirst = widget.widePageSplit == WidePageSplit.rightFirst;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        half(rightFirst ? Alignment.centerRight : Alignment.centerLeft),
        half(rightFirst ? Alignment.centerLeft : Alignment.centerRight),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    PerfProbe.hit('comic');
    final pageKey = widget.pageKey;
    if (pageKey != null) {
      ReaderJitterProbe.instance.noteKind(
        pageKey,
        _imageInfo != null ? 'bmp' : (_loadingProgress != null ? 'net' : 'load'),
      );
    }
    return PerfProbe.sync('comicBuild', () => _build(context));
  }

  Widget _build(BuildContext context) {
    if (_lastException != null) {
      // display error and retry button on screen
      return SizedBox(
        height: widget.height == null ? 300 : null,
        width: widget.width == null ? 300 : null,
        child: Center(
          child: SizedBox(
            height: 300,
            child: Column(
              children: [
                Expanded(
                  child: Center(
                    child: Text(_lastException.toString(), maxLines: 3),
                  ),
                ),
                const SizedBox(height: 4),
                MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: Listener(
                    onPointerDown: (details) {
                      GlobalState.find<_ReaderGestureDetectorState>()
                          .ignoreNextTap();
                      setState(() {
                        _loadingProgress = null;
                        _lastException = null;
                      });
                      _resolveImage();
                    },
                    child: SizedBox(
                      width: 84,
                      height: 36,
                      child: Center(
                        child: Text(
                          "Retry".tl,
                          style: TextStyle(color: Colors.blue),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
              ],
            ),
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constrains) {
        var width = widget.width;
        var height = widget.height;

        if (_imageInfo != null) {
          // Record the height and the width of the image
          _cache[widget.image.hashCode] = Size(
            _imageInfo!.image.width.toDouble(),
            _imageInfo!.image.height.toDouble(),
          );
          final pageKey = widget.pageKey;
          if (pageKey != null) {
            _pageSizes[pageKey] = _cache[widget.image.hashCode]!;
          }
        }

        Size? cacheSize = _displayedSize;
        final split = isShownSplit;
        if (cacheSize != null) {
          if (width == double.infinity) {
            final layoutSize = widget.widePageSplit.layoutSize(cacheSize);
            width = constrains.maxWidth;
            height = width * layoutSize.height / layoutSize.width;
          } else if (height == double.infinity) {
            height = constrains.maxHeight;
            width = height * cacheSize.width / cacheSize.height;
          }
        } else {
          if (width == double.infinity) {
            width = constrains.maxWidth;
            height = width * widget.placeholderAspectRatio;
          } else if (height == double.infinity) {
            height = constrains.maxHeight;
            width = height / widget.placeholderAspectRatio;
          }
        }

        // The continuous reader lets one axis run unbounded and keeps a stable
        // [pageKey]; that pair is what lets a page's extent be pinned.
        final pageKey = widget.pageKey;
        final freeAxis =
            widget.width == double.infinity || widget.height == double.infinity;
        if (pageKey != null &&
            freeAxis &&
            width != null &&
            width > 0 &&
            height != null) {
          // A split page's shape comes from the real size, so it only exists
          // once that is known; every other path is the estimate or the decode.
          final known =
              _imageInfo != null || ComicImage.knownPageSize(pageKey) != null;
          final pinned = _pageExtentRatio(
            context,
            pageKey,
            height / width,
            exact: known,
          );
          if (widget.height == double.infinity) {
            width = height / pinned;
          } else {
            height = width * pinned;
          }
          // Put the row's extent on the physical pixel grid so the seam with
          // the next page is not straddling a pixel fraction (see
          // [snapToPhysicalPixels]).
          // The unbounded axis is the scroll axis: height in a vertical strip,
          // width in a horizontal one.
          final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
          if (widget.width == double.infinity) {
            height = ComicImage.snapToPhysicalPixels(height, dpr);
          } else {
            width = ComicImage.snapToPhysicalPixels(width, dpr);
          }
        }

        if (_imageInfo != null) {
          // build image
          final image = _imageInfo!.image;
          // Split pages always come through the width branch above, so both
          // dimensions are known here.
          Widget paint(ui.Image image) => split
              ? _buildSplitHalves(image, width!, height!)
              : _buildRawImage(
                  image,
                  width: width,
                  height: height,
                  fit: widget.fit,
                  alignment: widget.alignment,
                );
          Widget result = ImageEnhanceShader.instance.isEnabled
              ? EnhancedComicImage(image: image, builder: paint)
              : paint(image);

          if (!widget.excludeFromSemantics) {
            result = Semantics(
              container: widget.semanticLabel != null,
              image: true,
              label: widget.semanticLabel ?? '',
              child: result,
            );
          }
          result = SizedBox(
            width: width,
            height: height,
            child: Center(child: result),
          );
          return result;
        } else {
          // build progress
          final placeholder = widget.loadingPlaceholder;
          if (placeholder != null) {
            return SizedBox(
              width: width,
              height: height,
              child: Center(child: placeholder),
            );
          }
          return SizedBox(
            width: width,
            height: height,
            child: Center(
              child: SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(
                  strokeWidth: 3,
                  backgroundColor: context.colorScheme.surfaceContainer,
                  value:
                      (_loadingProgress != null &&
                          _loadingProgress!.expectedTotalBytes != null &&
                          _loadingProgress!.expectedTotalBytes! != 0)
                      ? _loadingProgress!.cumulativeBytesLoaded /
                            _loadingProgress!.expectedTotalBytes!
                      : 0,
                ),
              ),
            ),
          );
        }
      },
    );
  }

  @override
  void debugFillProperties(DiagnosticPropertiesBuilder description) {
    super.debugFillProperties(description);
    description.add(DiagnosticsProperty<ImageStream>('stream', _imageStream));
    description.add(DiagnosticsProperty<ImageInfo>('pixels', _imageInfo));
    description.add(
      DiagnosticsProperty<ImageChunkEvent>('loadingProgress', _loadingProgress),
    );
    description.add(DiagnosticsProperty<int>('frameNumber', _frameNumber));
    description.add(
      DiagnosticsProperty<bool>(
        'wasSynchronouslyLoaded',
        _wasSynchronouslyLoaded,
      ),
    );
  }
}
