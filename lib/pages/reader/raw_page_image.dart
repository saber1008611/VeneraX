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

  /// Nothing at all to paint: no texture, no preview, no decoded bitmap.
  ///
  /// Different from [_isPending], which means "not final yet" and is what the
  /// chapter-end logic asks. A page showing its 400 px preview is *readable*,
  /// so anything that gates motion on "is it loaded" has to ask this instead —
  /// see the note in [ContinuousMode._nextAutoScrollPixels].
  bool get _isBlank {
    if (_texture != null) return false;
    if (_preview != null) return false;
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
    _schedulePreviewCheck();
  }

  /// Decodes the downscaled preview only for a page the reader is about to
  /// see.
  ///
  /// It used to be decoded for every row the sliver built, i.e. up to
  /// `preCacheCount` screens ahead of the viewport, on the reasoning that a
  /// preview is cheap. It is not: a 900x1430 RGBA image is ~5 MB, and the
  /// first frame that draws it uploads all of it to a GPU texture on the
  /// raster thread — inside a 6.9 ms budget at 144 Hz. Measured on device
  /// (2026-11-24): 663 preview decodes during six minutes of steady scrolling,
  /// 1.7 per page actually read, and every page that got one also got a
  /// texture. In other words the preview was pure waste in steady state, and
  /// its upload landed on a random frame rather than on the frame where the
  /// page arrived.
  ///
  /// So: wait until the page box is within one screen of the viewport. When
  /// the prefetch works the texture is there before that, and no preview is
  /// ever decoded.
  void _schedulePreviewCheck() {
    if (_previewStarted || _previewCheckScheduled) return;
    _previewCheckScheduled = true;
    // During layout the render box is not positioned yet, so the check has to
    // run after the frame. Sliver children are not rebuilt as they scroll in,
    // hence the retry: a page built two screens ahead would otherwise make its
    // single check while off screen and never ask again.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _previewCheckScheduled = false;
      _previewRetry?.cancel();
      if (!mounted || _previewStarted || _texture != null) return;
      if (!ReaderJitterProbe.flag('preview')) return;
      if (_isNearScreen()) {
        _previewStarted = true;
        unawaited(_loadPreview());
        return;
      }
      _previewRetry = Timer(
        const Duration(milliseconds: 200),
        _schedulePreviewCheck,
      );
    });
  }

  Timer? _previewRetry;
  bool _previewCheckScheduled = false;

  /// Visible, or about to be: one screen of lead is enough for a decode that
  /// takes tens of milliseconds.
  bool _isNearScreen() => _isOnScreen(margin: 1.0);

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
    // Small on purpose — the preview is a *placeholder*, not a picture.
    //
    // It used to be 0.55 of the physical width, which on this device decoded
    // 866x1382: 4.8 MB of RGBA that the raster thread uploads to a GPU texture
    // the first time it is painted. Measured (2026-11-24, 90 s of auto-scroll)
    // as `raster=10..17 ms` on the frames that first drew one — 2.5 dropped
    // frames, a 30 px leap in the strip, at a time decided by the decoder. The
    // page is replaced by its external texture within ~100 ms anyway, so the
    // only job here is "something recognisable instead of a hole": 0.22 of the
    // width is ~400 px, an upload of about 1 MB, ~3 ms of raster at most.
    //
    // Off Android there is no texture to hand over to, so the preview is the
    // only thing on screen until ComicImage decodes: keep it legible there.
    final scale = _pool.isSupported ? 0.22 : 0.55;
    return (physicalWidth * scale).round().clamp(240, 900);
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
    _busyRetries = 0;
    _previewRequest++;
    _previewStarted = false;
    _previewRetry?.cancel();
    final oldPreview = _preview;
    _preview = null;
    if (oldPreview != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => oldPreview.dispose());
    }
    _schedulePreviewCheck();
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
      // The width this page is *painted* at, in physical pixels. The provider's
      // own `decodeMaxWidth` is the viewport width, which is the same thing
      // only when the page fills it — a split spread or a reader margin makes
      // it a little wider, and any difference from the painted width is a
      // resample the GPU repeats on every scrolled frame (the texel crawl this
      // page's texture must not have).
      //
      // `getInheritedWidgetOfExactType` rather than `MediaQuery.of`: this runs
      // from an async continuation, and registering a dependency there is an
      // error. Same reason as [_isOnScreen].
      final media = context.getInheritedWidgetOfExactType<MediaQuery>()?.data;
      final dpr = media?.devicePixelRatio ?? 1.0;
      var logicalWidth = widget.width;
      if (logicalWidth == null || !logicalWidth.isFinite || logicalWidth <= 0) {
        logicalWidth = media?.size.width;
      }
      final paintedWidth =
          logicalWidth != null && logicalWidth > 0 && dpr > 0
          ? (logicalWidth * dpr).round()
          : 0;
      final texture = await _pool.prepare(
        provider: widget.provider,
        path: path,
        paintedWidth: paintedWidth,
        // Only a page the reader has protected — or that is literally on
        // screen — may take a slot away from another page's prefetch.
        // Everything else waits for a slot nobody wants, which is what keeps
        // the window from rotating through the pool.
        urgent: _pool.isProtected(widget.provider.key) || _isOnScreen(),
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
    if (retry && _busyRetries < 6) {
      // `busy` now means "every slot is wanted": retrying is only worth it
      // after the window has had time to slide, and the pool's own change
      // notification re-arms this path, so a handful of attempts is enough.
      _busyRetries++;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      if (mounted && token == _request) _prepare();
    }
  }

  int _busyRetries = 0;

  void _onPoolChanged() {
    if (!mounted) return;
    // A slot moved, so a request that was refused as `busy` is worth another
    // few tries.
    _busyRetries = 0;
    final texture = _pool.textureFor(widget.provider.key);
    if (texture != null) {
      _adopt(texture);
      return;
    }
    if (_texture != null) {
      _noteKind('lost', '');
      // A page that already had its texture keeps the raw path when it loses
      // it — it does *not* fall back to ComicImage.
      //
      // The fallback used to be taken for any protected page, and that is the
      // one transition that is visibly worse than the preview: ComicImage has
      // its own decoder, its own layout pass and a spinner while it waits, so
      // the sequence on screen was sharp page -> hole/spinner -> bitmap ->
      // sharp page again, inside ~100 ms, on a page the reader was looking at.
      // Measured in one 90 s session (2026-11-24): `lost=30`, six of them with
      // `onScreen=true`. Nothing in the layout moves for any of it, which is
      // why every geometry probe reported zero while the picture popped.
      //
      // The preview is already the same box at (within 1.5 device px) the same
      // rect, so staying on the raw path reduces the whole event to a softness
      // change, and `_prepare` below asks for the texture back immediately.
      setState(() {
        _texture = null;
        _fallback = false;
      });
      if (_preview == null && _isNearScreen()) {
        _previewStarted = true;
        unawaited(_loadPreview());
      }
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
    _busyRetries = 0;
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
    PerfProbe.mark('tex.arrive');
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

  bool _isOnScreen({double margin = 0}) {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return false;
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
    _previewRetry?.cancel();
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
    PerfProbe.hit('raw');
    if (_fallback) return _fallbackImage();
    ReaderJitterProbe.instance.noteKind(
      widget.pageKey,
      _texture != null ? 'tex' : (_preview != null ? 'prev' : 'load'),
    );
    return PerfProbe.sync('rawBuild', () {
      final direct = _directConstraints(context);
      if (direct != null) return _buildIn(context, direct);
      return LayoutBuilder(builder: _buildIn);
    });
  }

  /// Cross-axis extent without asking a [LayoutBuilder] for it, or null when
  /// the flag is off.
  ///
  /// `LayoutBuilder` is the honest way to get this size, but it is not free:
  /// its builder runs *during layout*, builds a whole subtree there, and that
  /// subtree is then laid out again — the reader's counters show `raw=2` builds
  /// for every page that enters the strip. The page only needs one number, the
  /// viewport's cross extent, which the reader already knows. Passing
  /// synthesized constraints lets the page inflate in a single pass.
  BoxConstraints? _directConstraints(BuildContext context) {
    if (!ReaderJitterProbe.flag('nolb', fallback: false)) return null;
    final size = MediaQuery.maybeSizeOf(context);
    if (size == null) return null;
    return widget.width == double.infinity
        ? BoxConstraints(maxWidth: size.width)
        : BoxConstraints(maxHeight: size.height);
  }

  Widget _buildIn(BuildContext context, BoxConstraints constraints) {
    {
      {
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
        // The row's aspect, once pinned. Held outside the block because the
        // painted content has to use it too — see the `aspect` below.
        double? pinnedRatio;
        if (freeAxis && width != null && width > 0 && height != null) {
          final pinned = ComicImage.resolveLayout(
            widget.pageKey,
            height / width,
            exact: texture != null || cacheSize != null,
          );
          pinnedRatio = pinned;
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
          // Same centred box as the texture path, at the same aspect, so the
          // preview and the texture paint the content at identical size. Not
          // wrapping the preview was the invisible half of the swap: the box
          // was pinned but each content letterboxed by its own shape.
          final previewAspect = pinnedRatio != null && pinnedRatio > 0
              ? 1 / pinnedRatio
              : (preview == null || preview.height == 0
                  ? null
                  : preview.width / preview.height);
          result = preview != null
              ? Center(
                  child: previewAspect == null
                      ? _PagePreviewCanvas(image: preview)
                      : AspectRatio(
                          aspectRatio: previewAspect,
                          child: _PagePreviewCanvas(image: preview),
                        ),
                )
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
          // The *row's* aspect, not the texture's.
          //
          // `resolveLayout` pins the row height and tolerates an 8% difference
          // in the real size, so a page keeps its box across the preview ->
          // texture swap. Correct for the layout, but the two contents do not
          // have the same shape: the preview is decoded from the original
          // encode and the texture from the enhanced one, and on device
          // (2026-11-24 log) that was 869x1378 against 1500x2394 — 1.5857
          // against 1.5960, 0.64% apart. Letterboxing each by its own aspect
          // inside a fixed box therefore shrank the picture by ~2.5 logical px
          // horizontally the instant the texture landed, with the box not
          // moving: a visible "snap smaller" exactly as a page settles into
          // view, and invisible to every geometry probe because the row really
          // did not move.
          //
          // Painting the texture at the pinned aspect instead keeps the content
          // the same size and turns the swap into a pure sharpness change. The
          // 0.64% squash it applies to the texture is below what the eye can
          // resolve.
          final aspect = pinnedRatio != null && pinnedRatio > 0
              ? 1 / pinnedRatio
              : (texture.height == 0
                  ? 0.75
                  : texture.width / texture.height);
          // Painted at a whole device-pixel origin and a whole device-pixel
          // size.
          //
          // `Center` + `AspectRatio` does neither: the letterbox offset is
          // `(boxHeight - contentHeight) / 2`, a value the eye reads as pure
          // sampling phase. A 0.3 px offset resamples every texel of the page
          // with bilinear weights (0.3, 0.7) instead of taking it whole. That
          // on its own would only soften the page — harmless — but the offset
          // *changes* as the page's box moves through the viewport, so the
          // weights sweep and the picture pulses. Snapping both the size and
          // the offset leaves the texture reproduced 1:1, shifted by an integer
          // number of device pixels, which a bilinear sampler returns exactly.
          //
          // `texalign=off` restores the centred layout for A/B.
          final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
          if (!ReaderJitterProbe.flag('texalign', fallback: true) ||
              !dpr.isFinite ||
              dpr <= 0) {
            result = Center(
              child: AspectRatio(
                aspectRatio: aspect,
                child: Texture(
                  textureId: texture.textureId,
                  filterQuality: FilterQuality.low,
                ),
              ),
            );
          } else {
            final boxW = (width ?? 0).isFinite ? (width ?? 0) : 0.0;
            final boxH = (height ?? 0).isFinite ? (height ?? 0) : 0.0;
            // One texture pixel per device pixel, exactly.
            //
            // Not `boxWidth` snapped to the grid: the row height comes from
            // `resolveLayout`'s 8 % lock, so the box is very rarely the same
            // size as the texture (measured 1840 physical wide against a 1839 px
            // texture). Filling that box scales the page by 1.0005, and a
            // scaling factor is *not* a fixed sampling phase — it makes the
            // phase drift with distance from the layer origin, so a 13 px frame
            // moves it 0.0065 and the whole picture sweeps through one
            // resampling cycle every 0.9 s. Slower than the 2.9 Hz it replaces,
            // and therefore more visible, not less.
            //
            // Drawing the texture at `texturePixels / dpr` makes the mapping
            // identity: a device pixel *is* a texel, so scrolling translates it
            // by whole pixels and the sampler returns it unchanged. The box
            // keeps its locked height, so no page reflows; the leftover is at
            // most a device pixel or two, absorbed by the centred placement.
            final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
            final texW = texture.width / dpr;
            final texH = texture.height / dpr;
            // 1:1 only when the box agrees with the texture to within a device
            // pixel. `resolveLayout`'s lock can come from a *neighbouring*
            // page's ratio, so the box is sometimes a few pixels taller than
            // this page; drawing 1:1 then leaves a strip of background above
            // and below, which is a new seam exactly where the reader says the
            // jitter is worst. Past that tolerance, letterbox instead and keep
            // the seam continuous.
            final sparePx = (boxH - texH) * dpr;
            final fitsExactly =
                boxW > 0 &&
                texW > 0 &&
                ((texW - boxW).abs() / boxW) < 0.02 &&
                sparePx.abs() < 1.5;
            if (!fitsExactly) {
              // The texture was decoded for a different box (a stale painted
              // width, or a split page): letterbox it instead of distorting.
              result = Center(
                child: AspectRatio(
                  aspectRatio: texW > 0 && texH > 0
                      ? texW / texH
                      : (aspect > 0 ? aspect : 0.75),
                  child: Texture(
                    textureId: texture.textureId,
                    filterQuality: FilterQuality.low,
                  ),
                ),
              );
            } else {
              final spare = boxH - texH;
              // Half a device pixel of slack, so a rounding difference does not
              // produce a one-pixel band of background at the page's top edge.
              final top = spare <= 0.5
                  ? 0.0
                  : (spare / 2 * dpr).roundToDouble() / dpr;
              result = Padding(
                padding: EdgeInsets.only(top: top),
                child: Align(
                  alignment: Alignment.topCenter,
                  child: SizedBox(
                    width: texW,
                    height: texH,
                    child: Texture(
                      textureId: texture.textureId,
                      filterQuality: FilterQuality.low,
                    ),
                  ),
                ),
              );
            }
          }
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
      }
    }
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
