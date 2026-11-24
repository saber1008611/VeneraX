part of 'reader.dart';

/// A drop-in plain page backed by Android's external-texture pool.
///
/// While the encoded page is being downloaded or decoded natively this keeps
/// the same dimensions and loading UI as ComicImage. Any unsupported or failed
/// page permanently falls back to the real ComicImage for that widget life.
class RawPageImage extends StatefulWidget {
  const RawPageImage({
    required this.provider,
    required this.pageKey,
    super.key,
    this.width,
    this.height,
    this.fit,
    this.alignment = Alignment.topCenter,
    this.semanticLabel,
    this.excludeFromSemantics = false,
    this.placeholderAspectRatio = ComicImage.unknownPageAspectRatio,
    this.loadingPlaceholder,
    this.widePageSplit = WidePageSplit.off,
    this.onInit,
    this.onDispose,
    this.onImageReady,
  });

  final ReaderImageProvider provider;
  final String pageKey;
  final double? width;
  final double? height;
  final BoxFit? fit;
  final AlignmentGeometry alignment;
  final String? semanticLabel;
  final bool excludeFromSemantics;
  final double placeholderAspectRatio;
  final Widget? loadingPlaceholder;
  final WidePageSplit widePageSplit;
  final ValueChanged<State<RawPageImage>>? onInit;
  final ValueChanged<State<RawPageImage>>? onDispose;
  final VoidCallback? onImageReady;

  @override
  State<RawPageImage> createState() => _RawPageImageState();
}

class _RawPageImageState extends State<RawPageImage> {
  final _pool = ReaderRawTexturePool.instance;
  ReaderRawTexture? _texture;
  _ComicImageState? _fallbackState;
  bool _fallback = false;
  bool _preparing = false;
  bool _readyNotified = false;
  int _request = 0;
  ui.Image? _preview;
  int _previewRequest = 0;
  bool _previewStarted = false;

  bool get _isPending {
    if (_texture != null) return false;
    if (!_fallback) return true;
    final fallback = _fallbackState;
    if (fallback == null) return true;
    return fallback._imageInfo == null && fallback._lastException == null;
  }

  @override
  void initState() {
    super.initState();
    _pool.addListener(_onPoolChanged);
    widget.onInit?.call(this);
    _texture = _pool.textureFor(widget.provider.key);
    if (_texture != null) {
      _recordSize(_texture!);
    } else {
      _prepare();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_previewStarted) return;
    _previewStarted = true;
    // A/B switch (see [ReaderJitterProbe.flag]): with `preview=off` a page that
    // has no texture yet shows the loading state instead of a downscaled
    // preview, so the only visible transition left is "nothing -> texture".
    if (!ReaderJitterProbe.flag('preview')) return;
    unawaited(_loadPreview());
  }

  int _previewTargetWidth() {
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
    final width = MediaQuery.maybeSizeOf(context)?.width ?? 0;
    final physicalWidth = width * dpr;
    // A/B switch: `previewFull=on` decodes the preview at the real physical
    // width instead of a little over half. If the jitter is the *sharpness*
    // step from a 900 px preview to a 1840 px texture, this is the cheapest
    // way to see it change without touching the texture path at all.
    if (ReaderJitterProbe.flag('previewFull', fallback: false)) {
      return physicalWidth.round().clamp(320, 2400);
    }
    // The preview only covers the first paint. A little more than half the
    // physical width is enough to avoid a visible colour block without paying
    // for a full-size decode that would compete with the real page.
    return (physicalWidth * 0.55).round().clamp(320, 900);
  }

  Future<void> _loadPreview() async {
    final token = ++_previewRequest;
    final cache = ReaderPagePreviewCache.instance;
    final cached = cache.lookup(widget.provider.key);
    if (cached != null) {
      _adoptPreview(cached.clone(), token);
      return;
    }
    final image = await cache.load(
      widget.provider,
      targetWidth: _previewTargetWidth(),
    );
    if (image == null) return;
    _adoptPreview(image, token);
  }

  void _adoptPreview(ui.Image image, int token) {
    if (!mounted || token != _previewRequest) {
      image.dispose();
      return;
    }
    _noteKind(
      'prev',
      'size=${image.width}x${image.height}',
    );
    final old = _preview;
    setState(() => _preview = image);
    if (old != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
    }
  }

  @override
  void didUpdateWidget(covariant RawPageImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.provider.key == widget.provider.key &&
        oldWidget.pageKey == widget.pageKey) {
      return;
    }
    _request++;
    _preparing = false;
    _fallback = false;
    _readyNotified = false;
    _previewRequest++;
    final oldPreview = _preview;
    _preview = null;
    if (oldPreview != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => oldPreview.dispose());
    }
    unawaited(_loadPreview());
    _texture = _pool.textureFor(widget.provider.key);
    if (_texture != null) {
      _recordSize(_texture!);
    } else {
      _prepare();
    }
  }

  Future<void> _prepare() async {
    // [isWanted], not [isProtected]: a page the reader is about to scroll to is
    // allowed to start uploading into one of the two slots the pool keeps
    // free. Waiting for it to become protected means waiting until it is
    // already on screen, and by then the swap from the 900 px preview is
    // visible — measured 15 times in one drag, always on screen.
    if (_preparing ||
        _fallback ||
        _texture != null ||
        !_pool.isWanted(widget.provider.key)) {
      return;
    }
    _preparing = true;
    final token = ++_request;
    var retry = false;
    try {
      final path = await resolveReaderRawFile(widget.provider, download: true);
      if (!mounted || token != _request) return;
      if (!_pool.isWanted(widget.provider.key)) return;
      if (path == null) {
        setState(() => _fallback = true);
        return;
      }
      unawaited(enqueueReaderRawEnhancement(widget.provider, path));
      final texture = await _pool.prepare(
        provider: widget.provider,
        path: path,
      );
      if (!mounted || token != _request) return;
      if (texture == null) {
        if (_pool.hasTransientFailure(widget.provider.key)) {
          retry = true;
        } else {
          setState(() => _fallback = true);
        }
      } else {
        _adopt(texture);
      }
    } catch (_) {
      if (mounted && token == _request) {
        setState(() => _fallback = true);
      }
    } finally {
      if (token == _request) _preparing = false;
    }
    if (retry) {
      await Future<void>.delayed(const Duration(milliseconds: 120));
      if (mounted && token == _request) _prepare();
    }
  }

  void _onPoolChanged() {
    if (!mounted) return;
    final texture = _pool.textureFor(widget.provider.key);
    if (texture != null) {
      _adopt(texture);
      return;
    }
    if (_texture != null) {
      _noteKind('lost', '');
      // A visible page must remain readable after its slot is recycled. A
      // distant page simply waits for its next neighbourhood window instead
      // of starting a second bitmap decode outside the texture pool.
      setState(() {
        _texture = null;
        _fallback = _pool.isProtected(widget.provider.key);
      });
    }
    if (_texture == null &&
        !_fallback &&
        !_preparing &&
        _pool.isWanted(widget.provider.key)) {
      _prepare();
    }
  }

  void _adopt(ReaderRawTexture texture) {
    if (!mounted) return;
    _recordSize(texture);
    if (_texture?.textureId == texture.textureId && !_fallback) return;
    _noteKind(
      'tex',
      'id=${texture.textureId} '
          'size=${texture.width}x${texture.height}',
    );
    setState(() {
      _fallback = false;
      _texture = texture;
    });
    _notifyReady();
  }

  /// One line whenever this page's painted content changes kind.
  ///
  /// `onScreen` is the whole question. A texture landing while the page is
  /// outside the viewport is invisible; the same landing while it is inside is
  /// the picture changing under a finger that is not moving the frame
  /// boundaries — i.e. a jump with no geometry event, which is what the user
  /// has been describing as "the next page jitters as it enters".
  void _noteKind(String kind, String detail) {
    if (!ReaderJitterProbe.flag('kind', fallback: true)) return;
    final onScreen = _isOnScreen();
    Log.info(
      'ReaderKind',
      '$kind page=${widget.pageKey} onScreen=$onScreen '
          't=${DateTime.now().millisecondsSinceEpoch}'
          '${detail.isEmpty ? '' : ' $detail'}',
    );
  }

  bool _isOnScreen() {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return false;
    // `getInheritedWidgetOfExactType` rather than `MediaQuery.maybeSizeOf`:
    // this runs from an async callback, outside build, and registering an
    // inherited dependency there is an error.
    final screen = context.getInheritedWidgetOfExactType<MediaQuery>()?.data.size;
    if (screen == null) return false;
    final topLeft = box.localToGlobal(Offset.zero);
    return topLeft.dy < screen.height &&
        topLeft.dy + box.size.height > 0 &&
        topLeft.dx < screen.width &&
        topLeft.dx + box.size.width > 0;
  }

  void _recordSize(ReaderRawTexture texture) {
    ComicImage.rememberPageSize(
      widget.pageKey,
      Size(texture.width.toDouble(), texture.height.toDouble()),
    );
  }

  void _notifyReady() {
    if (_readyNotified) return;
    _readyNotified = true;
    widget.onImageReady?.call();
  }

  bool containsPoint(Offset point) {
    if (!mounted) return false;
    final renderBox = context.findRenderObject();
    if (renderBox is! RenderBox) return false;
    final localPoint = renderBox.globalToLocal(point);
    return renderBox.paintBounds.contains(localPoint);
  }

  @override
  void dispose() {
    _request++;
    _previewRequest++;
    _preview?.dispose();
    _preview = null;
    _pool.removeListener(_onPoolChanged);
    widget.onDispose?.call(this);
    super.dispose();
  }

  Widget _fallbackImage() => ComicImage(
    image: widget.provider,
    width: widget.width,
    height: widget.height,
    fit: widget.fit,
    alignment: widget.alignment,
    filterQuality: FilterQuality.low,
    gaplessPlayback: true,
    semanticLabel: widget.semanticLabel,
    excludeFromSemantics: widget.excludeFromSemantics,
    placeholderAspectRatio: widget.placeholderAspectRatio,
    deferImageLoading: false,
    widePageSplit: widget.widePageSplit,
    pageKey: widget.pageKey,
    loadingPlaceholder: _preview == null
        ? widget.loadingPlaceholder
        : _PagePreviewCanvas(image: _preview!),
    onInit: (state) => _fallbackState = state as _ComicImageState,
    onDispose: (_) => _fallbackState = null,
    onImageReady: widget.onImageReady,
  );

  @override
  Widget build(BuildContext context) {
    if (_fallback) return _fallbackImage();
    ReaderJitterProbe.instance.noteKind(
      widget.pageKey,
      _texture != null ? 'tex' : (_preview != null ? 'prev' : 'load'),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final texture = _texture;
        final cacheSize = texture != null
            ? Size(texture.width.toDouble(), texture.height.toDouble())
            : ComicImage.knownPageSize(widget.pageKey);
        final split =
            cacheSize != null && widget.widePageSplit.appliesTo(cacheSize);
        var width = widget.width;
        var height = widget.height;
        if (cacheSize != null) {
          if (width == double.infinity) {
            final layoutSize = widget.widePageSplit.layoutSize(cacheSize);
            width = constraints.maxWidth;
            height = width * layoutSize.height / layoutSize.width;
          } else if (height == double.infinity) {
            height = constraints.maxHeight;
            width = height * cacheSize.width / cacheSize.height;
          }
        } else {
          if (width == double.infinity) {
            width = constraints.maxWidth;
            height = width * widget.placeholderAspectRatio;
          } else if (height == double.infinity) {
            height = constraints.maxHeight;
            width = height / widget.placeholderAspectRatio;
          }
        }

        // Same pinned row height as ComicImage: a page that lands on the
        // texture path after its bitmap sibling already fixed its height has to
        // keep that height, or the swap alone would shift the page. See
        // [ComicImage.resolveLayout].
        final freeAxis =
            widget.width == double.infinity || widget.height == double.infinity;
        if (freeAxis && width != null && width > 0 && height != null) {
          final pinned = ComicImage.resolveLayout(
            widget.pageKey,
            height / width,
            exact: texture != null || cacheSize != null,
          );
          if (widget.height == double.infinity) {
            width = height / pinned;
          } else {
            height = width * pinned;
          }
          // Same physical-pixel snap as ComicImage: the raw layer decides the
          // row's height, so without this the texture path would put the seam
          // back off the grid (see [ComicImage.snapToPhysicalPixels]).
          // The unbounded axis is the scroll axis: height in a vertical strip,
          // width in a horizontal one.
          final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
          if (widget.width == double.infinity) {
            height = ComicImage.snapToPhysicalPixels(height, dpr);
          } else {
            width = ComicImage.snapToPhysicalPixels(width, dpr);
          }
        }

        Widget result;
        if (texture == null) {
          final preview = _preview;
          result = preview != null
              ? _PagePreviewCanvas(image: preview)
              : Center(
                  child:
                      widget.loadingPlaceholder ??
                      const SizedBox(
                        width: 24,
                        height: 24,
                        child: CircularProgressIndicator(strokeWidth: 3),
                      ),
                );
        } else if (split) {
          result = _buildSplitTexture(texture, width!, height!);
        } else {
          // Fit the texture inside the row box instead of stretching it to
          // fill. A bare `Texture` is sized by its parent, so it was stretched
          // to `width x pinnedHeight` — up to a few percent of distortion —
          // while the preview that shows when the texture is momentarily absent
          // (`_PagePreviewCanvas`) letterboxes with `BoxFit.contain`. Swapping
          // between the two therefore moved the page's content inside its box,
          // which reads as a jump wherever a page boundary is on screen. Both
          // paths now letterbox the same way, so a rebind is invisible.
          final aspect = texture.height == 0
              ? 0.75
              : texture.width / texture.height;
          result = Center(
            child: AspectRatio(
              aspectRatio: aspect,
              child: Texture(
                textureId: texture.textureId,
                filterQuality: FilterQuality.low,
              ),
            ),
          );
        }
        if (!widget.excludeFromSemantics) {
          result = Semantics(
            container: widget.semanticLabel != null,
            image: true,
            label: widget.semanticLabel ?? '',
            child: result,
          );
        }
        return SizedBox(
          width: width,
          height: height,
          child: Center(child: result),
        );
      },
    );
  }

  Widget _buildSplitTexture(
    ReaderRawTexture texture,
    double width,
    double totalHeight,
  ) {
    final fullWidth = width * 2;
    final fullHeight = fullWidth * texture.height / texture.width;
    final rightFirst = widget.widePageSplit == WidePageSplit.rightFirst;

    Widget half(Alignment side) => SizedBox(
      width: width,
      height: fullHeight,
      child: ClipRect(
        child: OverflowBox(
          minWidth: fullWidth,
          maxWidth: fullWidth,
          minHeight: fullHeight,
          maxHeight: fullHeight,
          alignment: side,
          child: Texture(
            textureId: texture.textureId,
            // The texture is produced at 2x the page (ACNet always outputs 2x)
            // and drawn at roughly 1x, so the sampler is always minifying.
            // Nearest-neighbour drops every other texel and the 2040->1840
            // ratio is not an integer, so the dropped rows and columns land on
            // a visible periodic grid — the "chequerboard" artefact users
            // reported on enhanced pages. Bilinear is the correct filter here.
            filterQuality: FilterQuality.low,
          ),
        ),
      ),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        half(rightFirst ? Alignment.centerRight : Alignment.centerLeft),
        half(rightFirst ? Alignment.centerLeft : Alignment.centerRight),
      ],
    );
  }
}

/// Paints a cached preview at the page box's size. The image is owned by the
/// page state, so RawImage must not dispose it.
class _PagePreviewCanvas extends StatelessWidget {
  const _PagePreviewCanvas({required this.image});

  final ui.Image image;

  @override
  Widget build(BuildContext context) {
    return SizedBox.expand(
      child: FittedBox(
        fit: BoxFit.contain,
        child: RawImage(
          image: image,
          filterQuality: FilterQuality.low,
          fit: BoxFit.contain,
        ),
      ),
    );
  }
}
