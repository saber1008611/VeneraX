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

  /// Records [size] for [pageKey] before the first decode finishes.
  ///
  /// The reader learns it from the encoded header while preloading the page,
  /// which is much earlier than the codec reports the decoded image.
  static void rememberPageSize(String pageKey, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    _ComicImageState._pageSizes[pageKey] = size;
  }

  @override
  State<ComicImage> createState() => _ComicImageState();
}

class _ComicImageState extends State<ComicImage> with WidgetsBindingObserver {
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

  static clear() {
    _cache.clear();
    _pageSizes.clear();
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
