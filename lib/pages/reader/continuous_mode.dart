part of 'reader.dart';

const Set<PointerDeviceKind> _kTouchLikeDeviceTypes = <PointerDeviceKind>{
  PointerDeviceKind.touch,
  PointerDeviceKind.mouse,
  PointerDeviceKind.stylus,
  PointerDeviceKind.invertedStylus,
  PointerDeviceKind.unknown,
};

const double _kChangeChapterOffset = 160;

/// How far around the last resolved entry [_onScrollPositionSettled] looks
/// before falling back to a full walk of the entry list.
///
/// A page turn moves the anchor by one entry and a fast fling by a handful;
/// six covers both while keeping the per-frame cost independent of chapter
/// length.
const int _kResolveWindow = 6;

/// Start loading the next chapter while this many pages remain.
///
/// A slow drag advances roughly two pages per second on the test tablet, so
/// three pages (the old boundary trigger) left only ~1.5 s for the chapter
/// request and the first page downloads. Eight pages gives the preload priority
/// queue enough lead time without fetching a chapter the reader may never reach.
const int _kNextChapterLeadPages = 8;

/// Pages of the next chapter downloaded ahead of the chapter boundary.
const int _kNextChapterHeadPages = 3;

/// Draw continuous enhanced pages from ACNet's zero-copy external texture.
///
/// A page is only exposed after native present succeeds for its token, and the
/// raw layer is only removed after a later frame has actually been rasterized.
/// Keeping the raw page in the widget tree underneath is still required:
/// recycled slots and unsupported pages fall back without a blank frame.
const bool _kUsePageTextures = true;

/// Plain pages use a separate SurfaceProducer pool. This does not re-enable
/// ACNet's C2 presentation path above; unsupported pages still use ComicImage.
/// Whether reader pages are painted through native external textures.
///
/// Runtime-switchable on purpose (`rawtex=off` in `jitter_flags.txt`, then a
/// restart). It used to be `const bool ... = true`, which meant the A/B that
/// supposedly ruled the texture layer out — "the jitter survives with textures
/// off" — silently did nothing. Every conclusion that rested on it is void,
/// and this flag is what actually tests it.
bool? _cachedUseRawPageTextures;

bool get _useRawPageTextures => _cachedUseRawPageTextures ??=
    App.isAndroid && ReaderJitterProbe.flag('rawtex', fallback: true);

class _ContinuousMode extends StatefulWidget {
  const _ContinuousMode({super.key});

  @override
  State<_ContinuousMode> createState() => _ContinuousModeState();
}

class _ContinuousReaderEntry {
  const _ContinuousReaderEntry.image({
    required this.chapter,
    required this.page,
    required this.imageKey,
    this.pairImageKey,
    this.pairPage = 0,
  }) : nextChapter = null,
       hasNext = false,
       isLoading = false,
       error = null;

  const _ContinuousReaderEntry.separator({
    required this.chapter,
    required this.hasNext,
    this.nextChapter,
    this.isLoading = false,
    this.error,
  }) : page = 0,
       imageKey = null,
       pairImageKey = null,
       pairPage = 0;

  final int chapter;

  /// The first page of the entry, 1-based.
  final int page;
  final String? imageKey;

  /// The second page of a merged spread, and its 1-based number; null and 0 on
  /// a single-page entry.
  final String? pairImageKey;
  final int pairPage;

  final int? nextChapter;
  final bool hasNext;
  final bool isLoading;
  final String? error;

  bool get isImage => imageKey != null;
  bool get isSeparator => !isImage;

  /// Whether this entry holds two pages, a spread merged into one column.
  bool get isPair => pairImageKey != null;

  /// Whether [page] is one of the pages this entry holds.
  bool holds(int page) => page == this.page || page == pairPage;
}

/// Where a continuous-mode page turn comes to rest. [lowerHalf] is the second
/// stop of a split page turned one half at a time; it reads as the page's top
/// on any page that is not.
typedef _TurnStop = ({_ContinuousReaderEntry entry, bool lowerHalf});

class _ContinuousModeState extends State<_ContinuousMode>
    implements _ImageViewController {
  late _ReaderState reader;

  /// The reader's scroll controller. Owned directly now that the list is a
  /// plain [CustomScrollView] (the previous [ScrollablePositionedList] supplied
  /// one through a callback).
  late final _PixelSnappedScrollController _scrollController =
      _PixelSnappedScrollController(this);

  ScrollController get scrollController => _scrollController;

  var photoViewController = PhotoViewController();

  var isCTRLPressed = false;
  static var _isMouseScrolling = false;
  var fingers = 0;
  bool disableScroll = false;

  int get preCacheCount => appdata.settings["preloadImageCount"];

  /// Only the vertical strip has a free axis to stack the halves along.
  WidePageSplit get _widePageSplit =>
      reader.mode == ReaderMode.continuousTopToBottom
      ? WidePageSplit.fromSetting(
          appdata.settings.getReaderSetting(
            reader.cid,
            reader.type.sourceKey,
            'splitWidePages',
          ),
        )
      : WidePageSplit.off;

  bool _canUseRawPageTexture(ReaderImageProvider provider, String pageKey) {
    if (!_useRawPageTextures ||
        // A/B switch (see [ReaderJitterProbe.flag]): `texture=off` forces every
        // plain page down the `ComicImage` bitmap path. If the jitter survives
        // that, it is not the external-texture compositing path.
        !ReaderJitterProbe.flag('texture') ||
        !ReaderRawTexturePool.instance.isSupported ||
        provider.translationKey != null ||
        appdata.settings['enableCustomImageProcessing'] == true ||
        ImageEnhanceShader.instance.isEnabled) {
      return false;
    }
    final inverted =
        MediaQuery.maybeInvertColorsOf(context) ??
        SemanticsBinding.instance.accessibilityFeatures.invertColors;
    if (inverted) return false;
    final known = ComicImage.knownPageSize(pageKey);
    if (known != null && known.height >= known.width * 4) return false;
    return true;
  }

  Future<bool> _prepareRawPageTexture(
    _ContinuousReaderEntry entry,
    ReaderImageProvider provider, {
    bool download = true,
  }) async {
    final pageKey = entry.imageKey!;
    if (!_canUseRawPageTexture(provider, pageKey)) return false;
    final started = DateTime.now();
    try {
      final path = await resolveReaderRawFile(provider, download: download);
      if (!mounted || path == null) return false;
      unawaited(enqueueReaderRawEnhancement(provider, path));
      final texture = await ReaderRawTexturePool.instance.prepare(
        provider: provider,
        path: path,
      );
      if (texture == null) return false;
      ComicImage.rememberPageSize(
        pageKey,
        Size(texture.width.toDouble(), texture.height.toDouble()),
      );
      Log.info(
        'ReaderIO',
        'source=raw-texture chapter=${entry.chapter} page=${entry.page} '
            'totalMs=${DateTime.now().difference(started).inMilliseconds} '
            'download=$download size=${texture.width}x${texture.height}',
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  int _lastRawProtectChapter = -1;
  int _lastRawProtectPage = -1;

  /// Viewport range the current protection set was built for, so the set is
  /// recomputed when a page edge crosses the viewport even though the
  /// reading-line page has not changed.
  int _lastRawProtectFirst = -1;
  int _lastRawProtectLast = -1;

  /// Inclusive range of entry indices whose boxes intersect the viewport.
  ///
  /// Null when no render box is available yet. Used to pin native page textures
  /// on everything the user can see: a slot recycled under a visible page is a
  /// rebind, and a rebind is a visible jump.
  (int, int)? _visibleEntryRange() {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return null;
    final origin = box.localToGlobal(Offset.zero);
    final vertical = _axis == Axis.vertical;
    final extent = vertical ? box.size.height : box.size.width;
    int? first;
    int? last;
    for (var i = 0; i < _entryKeyNames.length; i++) {
      final ctx = _itemKeys[_entryKeyNames[i]]?.currentContext;
      final itemBox = ctx?.findRenderObject();
      if (itemBox is! RenderBox || !itemBox.attached || !itemBox.hasSize) {
        continue;
      }
      final topLeft = itemBox.localToGlobal(Offset.zero);
      final double start;
      if (vertical) {
        start = topLeft.dy - origin.dy;
      } else if (_reverse) {
        start = origin.dx + box.size.width - topLeft.dx - itemBox.size.width;
      } else {
        start = topLeft.dx - origin.dx;
      }
      final size = vertical ? itemBox.size.height : itemBox.size.width;
      if (start + size <= 0 || start >= extent) continue;
      first ??= i;
      last = i;
    }
    if (first == null || last == null) return null;
    return (first, last);
  }

  /// +1 while the strip is moving towards later pages, -1 towards earlier.
  ///
  /// Read only by the texture prefetch below, so it deliberately survives a
  /// missed sample: it is the direction of the last movement larger than half
  /// a logical pixel, not of the last frame.
  int _scrollDirection = 0;

  int _lastRawProtectDirection = 0;

  void _protectRawTexturesAround(_ContinuousReaderEntry entry) {
    if (!_useRawPageTextures || !App.isAndroid) return;
    final base = _indexOfEntry(entry.chapter, entry.page);
    if (base < 0) return;
    // Every page whose box is actually on screen, plus the pages the finger is
    // heading towards.
    //
    // The set has to follow the *viewport*, not only the reading line. A slow
    // drag can keep the same reading-line page for a hundred frames while the
    // next page's top edge slides in; recomputing only on a page change left
    // that page unprotected for the whole entrance, so the one free slot was
    // handed to a prefetch further out and recycled right back. On device
    // (2026-11-23 log) that showed up as 9 of 24 page entries appearing as the
    // 900 px preview or a spinner before snapping to their texture, and as one
    // page losing its texture 8 times inside a single drag. Each of those is a
    // visible change of the picture at the seam — exactly where the eye is.
    final visible = _visibleEntryRange();
    final visibleFirst = visible?.$1 ?? -1;
    final visibleLast = visible?.$2 ?? -1;
    final direction = _scrollDirection;
    if (_lastRawProtectChapter == entry.chapter &&
        _lastRawProtectPage == entry.page &&
        _lastRawProtectFirst == visibleFirst &&
        _lastRawProtectLast == visibleLast &&
        _lastRawProtectDirection == direction) {
      return;
    }
    _lastRawProtectChapter = entry.chapter;
    _lastRawProtectPage = entry.page;
    _lastRawProtectFirst = visibleFirst;
    _lastRawProtectLast = visibleLast;
    _lastRawProtectDirection = direction;

    final ahead = direction >= 0 ? 1 : -1;
    final candidates = <int>{
      if (visible != null)
        for (var i = visible.$1; i <= visible.$2; i++) i,
      base,
      for (var k = 1; k <= 3; k++) base + ahead * k,
      base - ahead,
    }.where((i) => i >= 0 && i < _entries.length).toList()
      ..sort((a, b) {
        final onScreenA = visible != null && a >= visible.$1 && a <= visible.$2;
        final onScreenB = visible != null && b >= visible.$1 && b <= visible.$2;
        if (onScreenA != onScreenB) return onScreenA ? -1 : 1;
        // Ahead of the reading line outranks behind it. This is the whole
        // fix for "the page jitters as it enters": measured on device
        // 2026-11-24, every `preview -> texture` swap happened while the page
        // was already on screen, because only the four *protected* pages were
        // ever allowed to start a texture and the two slots the pool keeps
        // free were used by nobody. A page that has its texture uploaded
        // before its top edge arrives never shows the swap at all.
        final aheadA = (a - base) * ahead;
        final aheadB = (b - base) * ahead;
        if ((aheadA >= 0) != (aheadB >= 0)) return aheadA >= 0 ? -1 : 1;
        return aheadA.abs().compareTo(aheadB.abs());
      });

    // Two slots stay unprotected so the native pool always has somewhere to
    // build the page that is about to appear; the same two are what the
    // prefetch above is allowed to occupy, since a wanted page may be recycled
    // by an arriving *visible* page but never by another prefetch. One slot is
    // left outside the wanted window for exactly that reason: a prefetch that
    // evicts another prefetch is a rotation, and the evicted page's widget
    // immediately asks again — measured on device (2026-11-24) as 1.7 uploads
    // for every page actually read.
    final protectLimit = ReaderRawTexturePool.poolSizeLimit - 2;
    final wantLimit = ReaderRawTexturePool.poolSizeLimit - 1;
    final keys = <String>{};
    final wanted = <String>{};
    for (final i in candidates) {
      if (wanted.length >= wantLimit) break;
      final candidate = _entries[i];
      if (!candidate.isImage || candidate.imageKey == null) continue;
      final provider = _createImageProviderFromKey(
        candidate.imageKey!,
        context,
        candidate.page,
        chapter: candidate.chapter,
        preferRaw: true,
      );
      if (!_canUseRawPageTexture(provider, candidate.imageKey!)) continue;
      wanted.add(provider.key);
      if (keys.length < protectLimit) keys.add(provider.key);
    }
    ReaderRawTexturePool.instance.setProtectedKeys(keys);
    ReaderRawTexturePool.instance.setWantedKeys(wanted);
  }

  /// Reader-wide "图片缩放" factor from the slider of the same key (a
  /// percentage): 1 fills the column, below 1 leaves a margin, above 1 zooms in
  /// past the column and is clipped at its edges. Applies to merged spreads and
  /// to single pages alike, in every reading mode.
  double get _mergeSpreadWidthFactor {
    final raw = appdata.settings.getReaderSetting(
      reader.cid,
      reader.type.sourceKey,
      'mergeDoublePageSize',
    );
    final percent = raw is num ? raw.toDouble() : 100;
    return (percent / 100).clamp(0.2, 3.0);
  }

  /// Whether the user was scrolling the page.
  /// The gesture detector has a delay to detect tap event.
  /// To handle the tap event, we need to know if the user was scrolling before the delay.
  bool delayedIsScrolling = false;

  var imageStates = <State<ComicImage>>{};
  var rawImageStates = <State<RawPageImage>>{};

  /// Cache file lookups for the native band path, keyed by the image cache key.
  final _bandedFiles = <String, Future<String?>>{};

  /// The raw layer (and its provider) for an image key, built once.
  ///
  /// The raw provider never changes for a page, and the raw widget is meant to
  /// stay the same element for the page's whole life. Rebuilding it on a
  /// landing re-ran two provider constructions, a chapter-list lookup and the
  /// placeholder-ratio search for every page in the window.
  final _rawLayerCache =
      <String, ({Widget widget, ReaderImageProvider provider})>{};

  /// Last answer from [AcnetUpscaler.textureFor] for a page, plus the frame
  /// the real check ran on.
  ///
  /// `textureFor` walks the slot-owner maps and can drop a mapping as a side
  /// effect, so it is not free; a page's slot only changes when something
  /// bumps `upgraded`. Caching the *positive* answers keeps a rebuild from
  /// re-running it without risking a stale "still nothing" answer.
  final _textureCache = <String, PageTextureSlot>{};
  int _textureCacheFrame = -1;

  /// The scroll view subtree, reused while its inputs are unchanged.
  Widget? _scrollViewCache;
  String? _scrollViewKey;

  /// [textureFor] memoized per frame: the same page is asked for its slot by
  /// the watcher stamp and again while building the layers, and a landing
  /// rebuild asks for it a third time.
  PageTextureSlot? _textureSlotForKey(
    String key,
    BuildContext context,
    int page, {
    int? chapter,
    required ReaderImageProvider provider,
  }) {
    final frame = SchedulerBinding.instance.currentFrameTimeStamp.inMicroseconds;
    if (frame != _textureCacheFrame) {
      _textureCacheFrame = frame;
      _textureCache.clear();
    }
    final cached = _textureCache[key];
    if (cached != null) return cached;
    final slot = _pageTextureFromKey(key, context, page, chapter: chapter);
    if (slot != null) _textureCache[key] = slot;
    return slot;
  }

  // ----- Sliding window of loaded chapters -----
  // Only a handful of chapters are ever held in memory at once. Images,
  // in-flight loads and errors are tracked per chapter.
  final _continuousChapterImages = <int, List<String>>{};
  final _continuousChapterLoads = <int, Future<void>>{};
  final _continuousChapterErrors = <int, String>{};
  final _continuousCachedImages = <String>{};
  final _continuousPrefetchedChapterHeads = <int>{};
  late final ContinuousPageTurnCoordinator<_TurnStop> _pageTurnCoordinator;
  int _turnInteractionGeneration = 0;
  int? _boundaryTurnChapter;

  /// Pages already pre-downloaded in non-seamless (single-chapter) mode.
  final _cachedPages = <int>{};

  /// The chapter the reader was opened on. This, together with [_anchorPage],
  /// is the *pivot* of the center-keyed [CustomScrollView]: the pivot entry is
  /// laid out at scroll offset 0 and everything before it grows upward in a
  /// reverse sliver. Because the pivot is identified by (chapter, page) rather
  /// than by a list index, prepending an earlier chapter extends the reverse
  /// sliver without moving the pivot — so the viewport never jumps. This is the
  /// core fix for the "jump away then back" seen when a previous chapter loaded.
  late int _anchorChapter;
  late int _anchorPage;

  /// Flat, natural-order list of entries across all currently-loaded chapters,
  /// rebuilt only when the set of loaded chapters / their images change.
  List<_ContinuousReaderEntry> _entries = const [];

  /// Index into [_entries] of the pivot entry (the one carrying [_centerKey]).
  int _anchorIndex = 0;

  /// Center key handed to the [CustomScrollView]; marks the pivot sliver.
  /// Replaced together with [_pivotGeneration] whenever the pivot moves.
  GlobalKey _centerKey = GlobalKey();

  /// Bumped by [_repivot]. Both slivers are keyed on it so a pivot move
  /// rebuilds them instead of shifting every child's index under a live list.
  int _pivotGeneration = 0;

  /// Set while [_repivot] moves the offset to 0 ahead of the new layout;
  /// against the old extents that offset can read as the chapter start.
  bool _repivoting = false;

  /// Per-image GlobalKeys ("chapter:page") used to read each visible item's
  /// render box during scroll so we can resolve the current reading position
  /// without [ScrollablePositionedList]'s itemPositions listener.
  final _itemKeys = <String, GlobalKey>{};

  /// `chapter:page` key names aligned with [_entries], built once per entry
  /// rebuild. Formatting the name and hashing it for the [_itemKeys] lookup on
  /// every entry of every scroll frame was a measurable share of the UI
  /// thread's cost (String.hashCode + _LinkedHashMapMixin._getValueOrData in a
  /// simpleperf profile of the reader).
  List<String> _entryKeyNames = const [];

  /// Placeholder height/width chosen for an undecoded page from its chapter's
  /// already-known page sizes, keyed by image URL.
  final Map<String, double> _placeholderAspectRatios = <String, double>{};

  /// Rebuilds the one page whose pinned height a later measurement contradicted.
  ///
  /// [ComicImage.rememberPageSize] notices a page that is off by more than the
  /// lock tolerance — one that would letterbox visibly, e.g. a landscape spread
  /// first estimated at a portrait ratio — and names it. Only that entry is
  /// rebuilt: the row height comes out of its own `LayoutBuilder`, but the
  /// locked ratio is read during build, so a layout pass alone would reuse the
  /// stale one. The ordinary few-percent case never gets here, so this cannot
  /// put a rebuild in the middle of a scroll.
  void _onLayoutOutlier() {
    final pageKey = ComicImage.layoutOutlier.value;
    if (!mounted || pageKey == null) return;
    RenderBox? target;
    for (final entry in _entries) {
      if (entry.imageKey != pageKey && entry.pairImageKey != pageKey) continue;
      final box = _itemKeys['${entry.chapter}:${entry.page}']?.currentContext
          ?.findRenderObject();
      if (box is RenderBox && box.owner != null) target = box;
      break;
    }
    final box = target;
    if (box == null) return;
    void relayout() {
      if (mounted && box.owner != null) box.markNeedsLayout();
    }

    // During a build (a page records the size of its texture in initState)
    // marking anything dirty throws; defer that one relayout to the frame end.
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      SchedulerBinding.instance.addPostFrameCallback((_) => relayout());
    } else {
      relayout();
    }
  }

  /// Index into [_entries] that the last frame resolved to. A page is thousands
  /// of pixels tall while the probe moves a few hundred pixels per frame, so
  /// re-probing this entry first almost always answers the next frame without
  /// walking the whole list.
  int? _lastResolvedIndex;

  GlobalKey _itemKeyFor(int chapter, int page) =>
      _itemKeys.putIfAbsent('$chapter:$page', () => GlobalKey());

  void _rebuildEntries() {
    if (seamlessChapterReading) {
      _entries = _continuousEntries();
    } else {
      // Single-chapter mode keeps the edge-swipe navigation and optionally
      // appends this chapter's comments.
      final imgs = reader.images ?? const <String>[];
      _entries = [
        ..._imageEntries(reader.chapter, imgs),
        if (reader.showChapterCommentsAtEnd)
          _ContinuousReaderEntry.separator(
            chapter: reader.chapter,
            hasNext: reader.visibleChapterFrom(reader.chapter, 1) != null,
            nextChapter: reader.visibleChapterFrom(reader.chapter, 1),
          ),
      ];
    }
    _anchorIndex = _indexOfEntry(_anchorChapter, _anchorPage);
    _entryKeyNames = [
      for (final entry in _entries) '${entry.chapter}:${entry.page}',
    ];
    _lastResolvedIndex = null;
    _lastCacheAroundChapter = -1;
    _lastCacheAroundPage = -1;
  }

  /// The image entries of one chapter, pairing two consecutive pages into one
  /// entry while a merge is on. The pair never spans a chapter join: each
  /// chapter starts a fresh column.
  List<_ContinuousReaderEntry> _imageEntries(int chapter, List<String> images) {
    final merge = reader.doublePageMerge.isOn;
    final step = merge ? 2 : 1;
    return [
      for (var i = 0; i < images.length; i += step)
        _ContinuousReaderEntry.image(
          chapter: chapter,
          page: i + 1,
          imageKey: images[i],
          pairImageKey: merge && i + 1 < images.length ? images[i + 1] : null,
          pairPage: merge && i + 1 < images.length ? i + 2 : 0,
        ),
    ];
  }

  void delayedSetIsScrolling(bool value) {
    Future.delayed(const Duration(milliseconds: 300), () {
      if (!mounted) {
        return;
      }
      delayedIsScrolling = value;
    });
  }

  bool prepareToPrevChapter = false;
  bool prepareToNextChapter = false;
  bool jumpToNextChapter = false;
  bool jumpToPrevChapter = false;

  bool isZoomedIn = false;
  bool isLongPressing = false;

  @override
  bool get isImageZoomed =>
      ReaderJitterProbe.flag('zoomgate', fallback: false)
          ? (photoViewController.scale ?? 1.0) > 1.01
          : isZoomedIn;

  @override
  void initState() {
    reader = context.reader;
    reader._imageViewController = this;
    _anchorChapter = reader.chapter;
    _anchorPage = reader.page;
    // The sliver builds its cache extent before the first scroll event settles;
    // without a hint here every row it builds is treated as a visible page and
    // outranks the one actually on screen.
    ImageLoadQueue.noteVisible(reader.eid, reader.page);
    if (reader.images != null) {
      _continuousChapterImages[reader.chapter] = reader.images!;
    }
    _pageTurnCoordinator = ContinuousPageTurnCoordinator(
      prepare: _prepareTurnTarget,
      navigate: _navigateTurnTarget,
    );
    _rebuildEntries();
    ComicImage.layoutOutlier.addListener(_onLayoutOutlier);
    _scrollController.addListener(onScroll);
    // Pointer-event resampling must stay OFF.
    //
    // `GestureBinding.resamplingEnabled` reads like a smoothness switch, and an
    // earlier build turned it on to test exactly that. On this device it is the
    // opposite. The resampler picks its sample time as
    // `frameTime + samplingOffset` with `samplingOffset` hardcoded to -38 ms,
    // and it dispatches from its own 16.67 ms timer rather than from the frame
    // loop. On a 144 Hz panel (frame = 6.94 ms) the scroll offset therefore
    // advances at a time unrelated to the frame that will read it: some frames
    // get the previous offset, the next one applies two samples' worth. Every
    // one of those frames draws the picture at the wrong place for one frame.
    //
    // Measured with the same finger motion on the same page, same APK, only
    // this flag flipped (layout-vs-offset residual probe):
    //   resampling on  -> 948 of 4602 frames, worst 77.9 px
    //   resampling off -> 0 of 6881 frames
    // The platform default is already false; this pins it so no later A/B can
    // silently switch it back on.
    if (WidgetsBinding.instance.resamplingEnabled) {
      WidgetsBinding.instance.resamplingEnabled = false;
      Log.info('ReaderJitter', 'pointerResampling forced off');
    }
    // Sample the scroll offset once per rendered frame.
    //
    // This is not the geometry probe: it walks nothing, so it cannot perturb
    // the frames it measures, and it answers the one question the geometry
    // probe structurally cannot — whether the offset *arrived evenly*. A strip
    // that is always correctly placed but advances 0 / 3x / 0 / 3x throws no
    // geometry event at all, yet it is exactly what a finger sees as jitter.
    _scheduleMotionTrace();
    // Warm up around the anchor once the first frame is laid out.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      try {
        final index = _indexOfEntry(reader.chapter, reader.page);
        final entry = index >= 0 && index < _entries.length
            ? _entries[index]
            : null;
        if (entry != null && entry.isImage && entry.imageKey != null) {
          final provider = _createImageProviderFromKey(
            entry.imageKey!,
            context,
            entry.page,
            chapter: entry.chapter,
            preferRaw: true,
          );
          if (_canUseRawPageTexture(provider, entry.imageKey!)) {
            unawaited(_prepareRawPageTexture(entry, provider));
          } else {
            precacheImage(provider, context);
          }
        }
      } catch (_) {
        // Best-effort warm-up; never let it break reader startup.
      }
      _onScrollPositionSettled();
      _scheduleTextureWarmup();
      // A chapter switched to while auto scrolling carries on, after a beat
      // to take in the new chapter's top.
      if (reader.autoScrollRunning) _scheduleAutoScrollResume();
      if (_debugAutoScroll) {
        Log.info(
          'ReaderAutoScroll',
          'debug start level=$_debugAutoScrollLevel',
        );
        _scheduleAutoScrollResume(Duration.zero);
      }
    });
    super.initState();
  }

  @override
  void dispose() {
    _idlePrecacheTimer?.cancel();
    _scaffoldUpdateTimer?.cancel();
    _textureWarmTimer?.cancel();
    _autoScrollResumeTimer?.cancel();
    _autoScrollEndTimer?.cancel();
    _pageTurnCoordinator.cancel();
    ComicImage.layoutOutlier.removeListener(_onLayoutOutlier);
    _scrollController.removeListener(onScroll);
    _scrollController.dispose();
    photoViewController.dispose();
    unawaited(
      Future<void>.delayed(Duration.zero, ReaderRawTexturePool.instance.clear),
    );
    super.dispose();
  }

  /// One offset sample per rendered frame, for [ReaderMotionTrace].
  ///
  /// Chained through [SchedulerBinding.addPostFrameCallback] instead of a
  /// persistent callback: the scheduler has no way to *remove* a persistent
  /// one, so it would keep the whole reader state (and every decoded page it
  /// holds) alive for the rest of the process. This chain stops itself once
  /// the state is unmounted, and it never asks for a frame of its own — a
  /// still reader produces no samples, which is the point.
  void _traceMotion(Duration stamp) {
    _motionTraceScheduled = false;
    if (!mounted) return;
    final controller = _scrollController;
    if (!controller.hasClients) return;
    final position = controller.position;
    final anchor = _anchorPageY();
    ReaderMotionTrace.instance.devicePixelRatio =
        MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
    ReaderMotionTrace.instance.onFrame(
      stamp,
      position.pixels,
      received: position is _PixelSnappedScrollPosition
          ? position.takeReceived()
          : double.nan,
      anchorY: anchor.$2,
      anchorKey: anchor.$1,
      pages: _visiblePageYs(),
    );
    _scheduleMotionTrace();
  }

  /// The page the viewport's leading edge cuts through, with its top edge in
  /// screen coordinates.
  ///
  /// This is the measurement the position curve cannot make. [pixels] and the
  /// frame's delta only say how far the *offset* travelled; the page is the
  /// thing the eye tracks, and it moves by `-delta` only if the layout left it
  /// alone. `RenderViewport` keeps an offset-referenced layout stable as long
  /// as no sliver above the anchor changes height, so a nonzero residual is
  /// exactly "something above me changed size while I was scrolling".
  (String, double) _anchorPageY() {
    var key = '';
    var best = double.nan;
    for (final state in rawImageStates) {
      final box = state.context.findRenderObject();
      if (box is! RenderBox || !box.hasSize) continue;
      final dy = box.localToGlobal(Offset.zero).dy;
      if (dy > 0 || dy + box.size.height <= 0) continue;
      // The one whose top is nearest zero, i.e. the most recent page to have
      // been cut by the leading edge.
      if (key.isEmpty || dy > best) {
        key = state.widget.pageKey;
        best = dy;
      }
    }
    return (key, best);
  }

  /// One `RepaintBoundary` per page, on by default since 4.37.0.
  ///
  /// Turning them off was correct while the strip was not pixel-aligned: the
  /// raster cache draws a cached picture back with a *snapped* translation, and
  /// two adjacent pages — whose origins differ by a page height that was itself
  /// fractional — snapped to different offsets, so the seam between them moved
  /// a pixel relative to its neighbours. Now the row height, the page spacing,
  /// the scroll offset and the texture's own draw rect are all whole device
  /// pixels, so neighbours snap identically and that objection is gone.
  ///
  /// What is left is the reason to have them: a page arriving on screen used to
  /// dirty the viewport's single paint layer, so every frame in which a new
  /// page appeared re-rasterised *all* visible pages. With a boundary each, the
  /// arriving page is the only thing that gets drawn again — which is the frame
  /// the reader says jitters most.
  ///
  /// `repaintBounds=off` restores the single-layer build for A/B.
  bool get _usePerPageRepaintBoundaries =>
      ReaderJitterProbe.flag('repaintBounds', fallback: true);

  /// Every laid-out page's top edge in screen coordinates, by page key.
  ///
  /// [_anchorPageY] tracks a single page, and the comparison it feeds is dropped
  /// the moment that page is replaced by the next one — which is precisely the
  /// frame the reader reports as jitter ("the next page entering the
  /// viewport"). Handing out all of them lets the trace compute a residual per
  /// page, so a page that is *arriving* is measured from the first frame it has
  /// two consecutive positions.
  Map<String, double> _visiblePageYs() {
    final result = <String, double>{};
    // Only what the eye can see, plus half a screen either side. Pages two
    // screens away are inside `cacheExtent` and may not have been laid out this
    // frame at all — their `layoutOffset` is stale, so the residual they report
    // is the accumulated motion since their last layout, not a jump. Measured
    // before this window was tightened: 600 "jumps" of exactly 33.5 px per
    // 600-frame window, all on one page, while the in-viewport anchor reported
    // zero. That was this artefact, not the reader's complaint.
    final screenH = MediaQuery.maybeSizeOf(context)?.height ?? 0;
    for (final state in rawImageStates) {
      final box = state.context.findRenderObject();
      if (box is! RenderBox || !box.hasSize || !box.attached) continue;
      final dy = box.localToGlobal(Offset.zero).dy;
      if (screenH > 0) {
        if (dy < -screenH * 0.5 || dy > screenH * 1.5) continue;
      } else if (dy < -1200 || dy > 3600) {
        continue;
      }
      result[state.widget.pageKey] = dy;
    }
    return result;
  }

  void _scheduleMotionTrace() {
    // Nothing scheduled at all unless the trace is explicitly enabled: this
    // chain re-arms itself every frame, so a stray scheduling would keep the
    // probe (and its per-frame walk over every page) alive for the whole
    // session.
    if (!ReaderMotionTrace.instance.enabled) return;
    if (_motionTraceScheduled || !mounted) return;
    _motionTraceScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback(_traceMotion);
  }

  bool _motionTraceScheduled = false;

  void _increaseFingers() {
    fingers++;
  }

  void _decreaseFingers() {
    if (fingers > 0) {
      fingers--;
    } else {
      fingers = 0;
    }
  }

  bool get seamlessChapterReading =>
      reader.mode.isContinuous &&
      reader.widget.chapters != null &&
      reader.maxChapter > 1 &&
      appdata.settings.getReaderSetting(
            reader.cid,
            reader.type.sourceKey,
            'enableContinuousChapterReading',
          ) ==
          true;

  /// Cloud library readers build shorter landscape pages, so the default four
  /// viewport cache extent pulls too many pages into the tree at once and pays
  /// repeated UI-isolate build stalls. Keep the window smaller for these
  /// sources without changing online/local behaviour.
  bool get _isCloudLibraryReader =>
      WebDavLibrarySource.isCloudLibrarySourceKey(reader.type.sourceKey);

  String _chapterTitle(int chapter) {
    return reader.widget.chapters?.titles.elementAtOrNull(chapter - 1) ??
        'Chapter @ep'.tlParams({'ep': chapter});
  }

  /// Builds the flat entry list in reading order, spanning every currently
  /// loaded chapter (earliest first). There is no leading spacer: index 0 is
  /// the first real entry. The pivot/center is chosen separately via
  /// [_indexOfEntry], without changing the chapters' original indices.
  List<_ContinuousReaderEntry> _continuousEntries() {
    if (reader.images != null &&
        !identical(_continuousChapterImages[reader.chapter], reader.images)) {
      _continuousChapterImages[reader.chapter] = reader.images!;
    }
    final entries = <_ContinuousReaderEntry>[];

    // Find the lowest consecutively loaded chapter at or below the anchor,
    // stepping over chapters hidden as duplicates.
    int lowestChapter = _anchorChapter;
    for (
      var ch = reader.visibleChapterFrom(_anchorChapter, -1);
      ch != null;
      ch = reader.visibleChapterFrom(ch, -1)
    ) {
      if (_continuousChapterImages.containsKey(ch)) {
        lowestChapter = ch;
      } else {
        break;
      }
    }

    // A "previous chapter" separator at the very top if earlier chapters exist.
    final prevChapter = reader.visibleChapterFrom(lowestChapter, -1);
    if (prevChapter != null) {
      entries.add(
        _ContinuousReaderEntry.separator(
          chapter: 0,
          hasNext: true,
          nextChapter: prevChapter,
          isLoading: _continuousChapterLoads.containsKey(prevChapter),
          error: _continuousChapterErrors[prevChapter],
        ),
      );
    }

    // Images from lowestChapter up through all consecutively loaded chapters,
    // skipping chapters hidden as duplicates.
    for (int? chapter = lowestChapter; chapter != null;) {
      final images = _continuousChapterImages[chapter];
      if (images == null) {
        break;
      }
      entries.addAll(_imageEntries(chapter, images));
      final nextChapter = reader.visibleChapterFrom(chapter, 1);
      entries.add(
        _ContinuousReaderEntry.separator(
          chapter: chapter,
          hasNext: nextChapter != null,
          nextChapter: nextChapter,
          isLoading:
              nextChapter != null &&
              _continuousChapterLoads.containsKey(nextChapter),
          error: nextChapter == null
              ? null
              : _continuousChapterErrors[nextChapter],
        ),
      );
      if (nextChapter == null ||
          !_continuousChapterImages.containsKey(nextChapter)) {
        break;
      }
      chapter = nextChapter;
    }
    return entries;
  }

  /// Index into [_entries] of the image entry at (chapter, page), or the
  /// nearest valid index if not found.
  int _indexOfEntry(int chapter, int page) {
    for (var i = 0; i < _entries.length; i++) {
      final entry = _entries[i];
      if (entry.isImage && entry.chapter == chapter && entry.holds(page)) {
        return i;
      }
    }
    // Fall back to the first image of the requested chapter, else 0.
    for (var i = 0; i < _entries.length; i++) {
      final entry = _entries[i];
      if (entry.isImage && entry.chapter == chapter) {
        return i;
      }
    }
    return _entries.isEmpty ? 0 : 0;
  }

  Future<void> _ensureContinuousChapterLoaded(int chapter) {
    if (chapter < 1 ||
        chapter > reader.maxChapter ||
        _continuousChapterImages.containsKey(chapter)) {
      return Future.value();
    }
    final existing = _continuousChapterLoads[chapter];
    if (existing != null) {
      return existing;
    }
    // With the center-keyed CustomScrollView, an earlier chapter is prepended
    // into the reverse sliver that grows *away* from the pivot, so inserting it
    // does not move the pivot or any currently-visible content. No scroll
    // position compensation (and no "has the user scrolled yet" gate) is needed
    // — this is exactly the jump that the rewrite removes.
    final future = _loadContinuousChapterImages(chapter)
        .then((images) {
          if (!mounted) {
            return;
          }
          setState(() {
            _continuousChapterImages[chapter] = images;
            _continuousChapterErrors.remove(chapter);
            _rebuildEntries();
          });
          _measureChapterSizes(chapter, images);
          final currentIndex = _indexOfEntry(reader.chapter, reader.page);
          if (_entries.isNotEmpty && _entries[currentIndex].isImage) {
            _cacheAround(_entries[currentIndex]);
          }
        })
        .catchError((e, s) {
          Log.error('Continuous chapter reading', e, s);
          if (!mounted) {
            return;
          }
          setState(() {
            _continuousChapterErrors[chapter] = e.toString();
            _rebuildEntries();
          });
        })
        .whenComplete(() {
          _continuousChapterLoads.remove(chapter);
          if (mounted) {
            setState(_rebuildEntries);
          }
        });
    _continuousChapterLoads[chapter] = future;
    _rebuildEntries();
    return future;
  }

  /// Measures every page of [chapter] whose bytes are already on disk.
  ///
  /// Runs after the page list arrives, before the sliver builds those pages, so
  /// they are pinned at their real height on their first layout. Chapters the
  /// user has read before are normally all on disk, which makes a re-read's
  /// pin exact instead of an estimate.
  void _measureChapterSizes(int chapter, List<String> images) {
    final sourceKey = reader.type.comicSource?.key;
    final eid = reader.widget.chapters?.ids.elementAtOrNull(chapter - 1) ?? '0';
    unawaited(
      ComicImage.measureChapterFromCache(
        images,
        (pageKey) =>
            ImageDownloader.imageCacheKey(pageKey, sourceKey, reader.cid, eid),
      ),
    );
    // Cloud-library pages are not on disk yet, so the header pass above finds
    // only a fraction of them. Warm a bounded prefix at preload priority so
    // their sizes are known before the sliver pins their heights. Online
    // sources are skipped inside [RemoteSizePrefetch.run].
    unawaited(
      RemoteSizePrefetch.run(
        images,
        sourceKey: sourceKey,
        cid: reader.cid,
        eid: eid,
      ),
    );
  }

  Future<List<String>> _loadContinuousChapterImages(int chapter) async {
    if (reader.type == ComicType.local ||
        LocalManager().isDownloaded(
          reader.cid,
          reader.type,
          chapter,
          reader.widget.chapters,
        )) {
      return LocalManager().getImages(reader.cid, reader.type, chapter);
    }
    final chapterId = reader.widget.chapters?.ids.elementAtOrNull(chapter - 1);
    final res = await reader.type.comicSource!.loadComicPages!(
      reader.widget.cid,
      chapterId,
    );
    if (res.error) {
      throw res.errorMessage ?? 'Failed to load next chapter';
    }
    return res.data;
  }

  void _syncReaderLocation(_ContinuousReaderEntry entry) {
    if (!entry.isImage) {
      return;
    }
    final images = _continuousChapterImages[entry.chapter];
    if (images == null) {
      return;
    }
    // The scaffold is rebuilt at most every 120 ms, but texture eviction and
    // raw-image materialisation use this page number immediately. Waiting for
    // the coalesced toolbar rebuild left `_currentPage` one or more pages
    // behind during a fling, so a landing page could evict the page the reader
    // had already reached. Keep the cheap bookkeeping in step with the scroll
    // position; the toolbar rebuild stays coalesced.
    // `noprotect=on` A/B: this bookkeeping talks to the native texture pool and
    // to the upscaler on every page turn. If the page-entry frame is unchanged
    // without it, the cost is not here.
    if (!ReaderJitterProbe.flag('noprotect', fallback: false)) {
      AcnetUpscaler.instance.setCurrentPage(entry.page);
      _protectRawTexturesAround(entry);
    }
    // Only rebuild the scaffold when the logical location actually changes.
    // The scroll listener fires at sub-frame frequency; calling
    // readerScaffold.update() (a full setState on the toolbar/battery/clock/
    // progress) on every tick was a steady source of dropped frames.
    //
    // Even once per page turn is too often mid-fling: the scaffold sits above
    // the scroll view, so its setState dirties the whole reader subtree and
    // the next frame rebuilt 127 ComicImages at once (measured: a 30 ms frame
    // with build=7, overhead=21 while the reader was scrolling). The page
    // number is still updated immediately - only the rebuild is coalesced, so
    // the toolbar catches up once the fling slows down.
    if (reader.chapter != entry.chapter) {
      reader.chapter = entry.chapter;
      reader.images = images;
      reader.page = entry.page;
      _scheduleScaffoldUpdate();
    } else if (entry.page != reader.page) {
      reader.setPage(entry.page);
      // The page number now reaches the screen through
      // [_ReaderState._pageNotifier], so turning a page no longer rebuilds the
      // toolbar, clock, battery and slider. `legacyPageChrome=on` restores the
      // old full-scaffold `setState` for A/B in the same binary.
      if (ReaderJitterProbe.flag('legacyPageChrome', fallback: false)) {
        _scheduleScaffoldUpdate();
      }
    }
  }

  Timer? _scaffoldUpdateTimer;

  Timer? _textureWarmTimer;
  bool _warmingTextures = false;

  /// Coalesces the toolbar rebuild so a fling does not rebuild the reader
  /// subtree on every page it passes.
  void _scheduleScaffoldUpdate() {
    // `noscaf=on` A/B: does the scaffold's per-page rebuild own the page-entry
    // frame? With this on, the page number stops updating.
    if (ReaderJitterProbe.flag('noscaf', fallback: false)) return;
    _scaffoldUpdateTimer?.cancel();
    _scaffoldUpdateTimer = Timer(const Duration(milliseconds: 120), () {
      if (!mounted) return;
      context.readerScaffold.update();
    });
  }

  /// Uploads the next pages' textures while the reader is standing still.
  ///
  /// Flutter decodes ahead but creates the GPU texture on the first frame that
  /// *draws* the image. That upload is ~24 ms of raster work and is the hitch
  /// when a new page arrives, with or without enhancement. The warmer draws the
  /// page into a 1x1 offscreen surface, so the upload is paid here instead of
  /// under the finger.
  void _scheduleTextureWarmup() {
    _textureWarmTimer?.cancel();
    _textureWarmTimer = Timer(const Duration(milliseconds: 300), () {
      unawaited(_warmAheadTextures());
    });
  }

  Future<void> _warmAheadTextures() async {
    if (!mounted || _warmingTextures || !_scrollController.hasClients) return;
    if (_scrollController.position.isScrollingNotifier.value) return;
    _warmingTextures = true;
    try {
      final base =
          _lastResolvedIndex ?? _indexOfEntry(reader.chapter, reader.page);
      if (base < 0) return;
      final lookAhead = _isCloudLibraryReader ? 1 : 2;
      final last = math.min(base + lookAhead, _entries.length - 1);
      for (var i = base + 1; i <= last; i++) {
        if (!mounted || _scrollController.position.isScrollingNotifier.value) {
          break;
        }
        final entry = _entries[i];
        if (!entry.isImage || entry.imageKey == null) continue;
        final provider = _createImageProviderFromKey(
          entry.imageKey!,
          context,
          entry.page,
          chapter: entry.chapter,
          preferRaw: true,
        );
        if (_canUseRawPageTexture(provider, entry.imageKey!)) {
          final prepared = await _prepareRawPageTexture(
            entry,
            provider,
            download: false,
          );
          if (prepared) {
            await Future<void>.delayed(const Duration(milliseconds: 80));
            continue;
          }
        }
        if (!PaintingBinding.instance.imageCache.containsKey(provider)) {
          continue;
        }
        final ms = await ImageTextureWarmer.warm(provider);
        if (ms != null) {
          Log.info('ReaderWarmup', 'page=${entry.page} upload=${ms}ms');
        }
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
    } finally {
      _warmingTextures = false;
    }
  }

  /// Whether the geometry walk is already scheduled for the next frame, so
  /// rapid scroll ticks coalesce into one resolution per frame.
  bool _positionResolveScheduled = false;

  double? _lastScrollPixels;
  int? _lastScrollAtUs;

  /// The chapter comments, not an image, hold the reading line. The page the
  /// reader is on is then the chapter's last.
  bool _readingComments = false;

  void onScroll() => PerfProbe.sync('onScroll', _onScroll);

  void _onScroll() {
    _textureWarmTimer?.cancel();
    if (_scrollController.hasClients) {
      final now = DateTime.now().microsecondsSinceEpoch;
      final pixels = _scrollController.position.pixels;
      final lastPixels = _lastScrollPixels;
      final lastAt = _lastScrollAtUs;
      _lastScrollPixels = pixels;
      _lastScrollAtUs = now;
      if (lastPixels != null && lastAt != null) {
        final dt = (now - lastAt) / 1000000.0;
        if (dt > 0.001 && dt < 0.1) {
          AcnetUpscaler.noteScrollVelocity((pixels - lastPixels) / dt);
        }
      }
      // Direction, for the prefetch bias in [_protectRawTexturesAround].
      // Half a logical pixel is the threshold: below it the sample is noise,
      // and flipping the prefetch side on noise would thrash the pool.
      final delta = lastPixels == null ? 0.0 : pixels - lastPixels;
      if (delta.abs() > 0.5) {
        final forward = delta > 0 ? 1 : -1;
        _scrollDirection = _reverse ? -forward : forward;
      }
    }
    AcnetUpscaler.notifyScrollActivity();
    // Swipe-past-edge to change chapter only applies in non-seamless mode.
    if (!seamlessChapterReading) {
      _updateSwipeChangeChapter();
    }
    _schedulePositionResolve();
  }

  void _schedulePositionResolve() {
    if (_positionResolveScheduled) return;
    _positionResolveScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _positionResolveScheduled = false;
        // TEMPORARY probe: this runs on the UI isolate right after a frame, so a
      // long one delays the *next* frame's build without showing up in that
      // frame's build span.
      if (mounted) {
        PerfProbe.sync('posSettle', _onScrollPositionSettled);
        PerfProbe.sync('sampleJitter', _sampleJitter);
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// TEMPORARY probe: one post-frame sample per frame while the strip moves.
  ///
  /// See [ReaderJitterProbe]: it compares each visible page's row and the thing
  /// painted inside it against the previous frame, so a jump that the scroll
  /// offset does not explain shows up as a number instead of a description.
  void _sampleJitter() {
    if (!ReaderJitterProbe.enabled) return;
    if (!_scrollController.hasClients) return;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;
    final Rect viewport;
    try {
      viewport = MatrixUtils.transformRect(
        box.getTransformTo(null),
        Offset.zero & box.size,
      );
    } catch (_) {
      return;
    }
    final rows = <(String, String?, RenderBox)>[];
    for (final entry in _entries) {
      if (!entry.isImage) continue;
      final ctx = _itemKeys['${entry.chapter}:${entry.page}']?.currentContext;
      final itemBox = ctx?.findRenderObject();
      if (itemBox is! RenderBox) continue;
      rows.add((
        '${entry.chapter}:${entry.page}',
        entry.imageKey,
        itemBox,
      ));
    }
    _trackJitterScrollDelta();
    ReaderJitterProbe.instance.sample(
      pixels: _scrollController.position.pixels,
      vertical: _axis == Axis.vertical,
      reverse: _reverse,
      viewport: viewport,
      rows: rows,
      // PhotoView wraps the whole strip. If its own transform moves, every page
      // moves with it and the per-row check above sees nothing, because the
      // rows move *together* and their movement is measured against the scroll
      // offset, not against the screen.
      viewScale: photoViewController.scale,
      viewOffset: photoViewController.position,
    );
    // Pixel half: rasterise the reader's own layer and cross-correlate a band
    // against the previous frame, so the movement is measured in physical
    // pixels rather than inferred from geometry. The scroll delta has to come
    // from the position itself, before the sample above advances it.
    ReaderJitterProbe.instance.samplePixels(
      scrollDelta: _jitterScrollDelta,
      devicePixelRatio: _devicePixelRatio,
      vertical: _axis == Axis.vertical,
    );
  }

  /// Scroll movement since the previous jitter sample, in logical pixels.
  double _jitterScrollDelta = 0;
  double? _jitterLastPixels;
  Duration? _jitterLastFrameTs;

  void _trackJitterScrollDelta() {
    if (!_scrollController.hasClients) return;
    final pixels = _scrollController.position.pixels;
    final last = _jitterLastPixels;
    _jitterLastPixels = pixels;
    _jitterScrollDelta = last == null ? 0 : pixels - last;
    if (ReaderJitterProbe.enabled) {
      // Both sides of the same frame: the interval the compositor actually
      // produced and the distance the strip actually advanced. Whether the
      // scroll *steps* can only be decided from these two together — a pixel
      // delta alone means nothing without the time it took.
      final now = WidgetsBinding.instance.currentFrameTimeStamp;
      final dt = _jitterLastFrameTs == null
          ? 0.0
          : (now - _jitterLastFrameTs!).inMicroseconds / 1000.0;
      _jitterLastFrameTs = now;
      ReaderJitterProbe.instance.noteFrame(dt, _jitterScrollDelta, pixels);
    }
  }

  /// Distance from the viewport's leading edge to the line the current page is
  /// resolved against. Normally the leading edge (offset 1). But with
  /// center-on-turn on, a turned-to page is parked at the viewport center,
  /// leaving the *previous* page straddling the leading edge — resolving
  /// against the edge would write the page back to the previous one, so the
  /// next tap re-centers the same target and the reader looks stuck one page
  /// in (issue #117-2 regression). Probe the center instead so the centered
  /// page resolves as current.
  /// Offset of the strip child containing [child], measured from the viewport's
  /// leading edge, plus that child's extent along the strip axis.
  ///
  /// The page's own box is not the sliver's child: `SliverChildBuilderDelegate`
  /// wraps every item in a `RepaintBoundary`, so the box a page's `GlobalKey`
  /// resolves to sits a couple of render objects deeper. Walking up to the box
  /// whose parent data carries `layoutOffset` is a handful of pointer hops;
  /// `localToGlobal`, by contrast, multiplies a matrix for every ancestor, and
  /// that is what made the resolve walk cost ~0.6 ms per laid-out page.
  ///
  /// Direction matters. A sliver that grows upward (the half of the center-keyed
  /// pair before the pivot) stores each child's *trailing* edge in
  /// `layoutOffset`, so the same number runs the other way and its start sits
  /// one child-extent further along the screen. Getting this wrong is not a
  /// subtle drift: the 4.38.1 build measured `fast=4748.4` against
  /// `transform=-5935.5`, i.e. the right magnitude with the wrong sign, on
  /// every single probe.
  static (double, double)? _stripGeometryOf(RenderObject child) {
    RenderObject? node = child;
    while (node != null) {
      final parentData = node.parentData;
      if (parentData is SliverMultiBoxAdaptorParentData &&
          parentData.layoutOffset != null) {
        final sliver = node.parent;
        if (sliver is! RenderSliver || node is! RenderBox || !node.hasSize) {
          return null;
        }
        final extent = node.size.height;
        final along =
            parentData.layoutOffset! - sliver.constraints.scrollOffset;
        return (
          sliver.constraints.growthDirection == GrowthDirection.forward
              ? along
              : -along - extent,
          extent,
        );
      }
      node = node.parent;
    }
    return null;
  }

  double _readingLine(double viewExtent) {
    final center =
        reader.mode == ReaderMode.continuousTopToBottom &&
        appdata.settings.getReaderSetting(
              reader.cid,
              reader.type.sourceKey,
              'readerCenterPageOnTurn',
            ) ==
            true;
    return center ? viewExtent / 2 : 1.0;
  }

  /// The entry [index] reports as the reading position. A separator holding the
  /// anchor (chapter comments at the end) reports the chapter's last image, not
  /// a page number the chapter does not have.
  _ContinuousReaderEntry _entryWithCommentsFallback(int index) {
    final entry = _entries[index];
    final images = _continuousChapterImages[entry.chapter];
    if (entry.isImage || images == null || images.isEmpty) return entry;
    return _ContinuousReaderEntry.image(
      chapter: entry.chapter,
      page: images.length,
      imageKey: images.last,
    );
  }

  /// Resolves the current reading position from render-box geometry (replacing
  /// ScrollablePositionedList's itemPositions listener). Drives the scaffold
  /// page indicator for both modes, and chapter-window loading for seamless.
  void _onScrollPositionSettled() {
    if (_repivoting || !_scrollController.hasClients) return;
    final box = context.findRenderObject();
    if (box is! RenderBox) return;
    final viewportLeadingGlobal = box.localToGlobal(Offset.zero);
    final vertical = reader.mode == ReaderMode.continuousTopToBottom;
    final probe = _readingLine(vertical ? box.size.height : box.size.width);

    _ContinuousReaderEntry? current;
    var onComments = false;
    // Last image whose box lies entirely at/above the leading edge. When the
    // edge falls on a chapter separator (a mid-chapter join page or the final
    // "no next chapter" page) no image straddles it, and the next image begins
    // below it. Snapping to that next image would jump the indicator to the
    // following chapter's P1 (or, at the tail, back to the very first image);
    // instead we keep the finished chapter's last page so the read-complete
    // mark can appear (issue #115, seamless case).
    _ContinuousReaderEntry? lastAbove;
    // Find the image entry whose box straddles the viewport's leading edge.
    if (_entryKeyNames.length != _entries.length) {
      _entryKeyNames = [
        for (final entry in _entries) '${entry.chapter}:${entry.page}',
      ];
    }

    /// Placement of entry [index] relative to the viewport, as
    /// (start, extent), or null when its render box is not laid out yet.
    ///
    /// Vertical at 1× zoom answers from the layout pass's own numbers instead
    /// of projecting to global space (see the branch below). The transform was
    /// the entire cost of the fallback walk: ~0.6 ms per page, 114-151 ms for
    /// a 204-page chapter — that is the 152 ms frame in the 4.38.0 log, and the
    /// 12-14 ms ones are the same walk over ~20 pages.
    final direct =
        vertical && ((photoViewController.scale ?? 1.0) - 1.0).abs() < 0.001;
    // Cross-check budget, spent on the first few probes of each settle: the
    // O(1) pair is only equivalent to the transform when the strip's layout
    // offsets share the viewport's space. If padding or a second sliver breaks
    // that, the transform wins and the walk continues on the old path instead
    // of reporting a wrong page.
    var checks = 0;
    (double, double)? extentOf(int index) {
      final ctx = _itemKeys[_entryKeyNames[index]]?.currentContext;
      if (ctx == null) return null;
      final itemBox = ctx.findRenderObject();
      if (itemBox is! RenderBox || !itemBox.attached || !itemBox.hasSize) {
        return null;
      }
      final extent = vertical ? itemBox.size.height : itemBox.size.width;
      (double, double)? byTransform() {
        final topLeft = itemBox.localToGlobal(Offset.zero);
        final start = vertical
            ? topLeft.dy - viewportLeadingGlobal.dy
            : _reverse
            ? viewportLeadingGlobal.dx +
                  box.size.width -
                  topLeft.dx -
                  itemBox.size.width
            : topLeft.dx - viewportLeadingGlobal.dx;
        return (start, extent);
      }

      if (direct) {
        final strip = _stripGeometryOf(itemBox);
        if (strip != null) {
          final fast = strip.$1;
          if (checks < 4) {
            checks++;
            final slow = byTransform()!.$1;
            if ((fast - slow).abs() > 2.0) {
              Log.info(
                'ReaderResolve',
                'fast=$fast transform=$slow entry=$index '
                    'extent=${strip.$2}',
              );
              return (slow, extent);
            }
          }
          return (fast, strip.$2);
        }
      }
      return byTransform();
    }

    bool resolvable(int index) {
      final entry = _entries[index];
      return !(entry.isSeparator &&
          (entry.chapter == 0 || !reader.showChapterCommentsAtEnd));
    }

    var resolvedIndex = -1;
    _ContinuousReaderEntry? resolvedEntry;
    var resolvedComments = false;
    // Fast path: the entry that straddled the probe last frame usually still
    // does — a page is thousands of pixels tall while the probe advances a few
    // hundred pixels per frame — so one render-box read answers this frame
    // instead of walking every loaded entry.
    final cachedIndex = _lastResolvedIndex;
    if (cachedIndex != null &&
        cachedIndex < _entries.length &&
        resolvable(cachedIndex)) {
      final geo = extentOf(cachedIndex);
      if (geo != null && geo.$1 <= probe && geo.$1 + geo.$2 > probe) {
        resolvedEntry = _entryWithCommentsFallback(cachedIndex);
        resolvedComments = _entries[cachedIndex].isSeparator;
        resolvedIndex = cachedIndex;
      }
    }

    // Fast path 2: look a few entries either side of the last resolved one
    // before walking the whole list.
    //
    // The full walk below costs a findRenderObject + localToGlobal for every
    // entry in the chapter. In a 204-page chapter that measured 114~151 ms per
    // settle — twenty frames of UI time — and it ran whenever the cached index
    // fell out of view, which is roughly once per turned page. The frame it
    // overran is the one that then lands a vsync late and makes the picture
    // look like it was pulled back and snapped forward.
    //
    // Scrolling is continuous, so the entry straddling the probe is nearly
    // always within a few entries of the last one. Only a confirmed straddle
    // is accepted here; every other case falls through to the original walk,
    // so the resolved page cannot differ from what the full scan would give.
    if (resolvedEntry == null && cachedIndex != null) {
      final from = (cachedIndex - _kResolveWindow).clamp(0, _entries.length);
      final to =
          (cachedIndex + _kResolveWindow + 1).clamp(0, _entries.length);
      for (var i = from; i < to; i++) {
        if (!resolvable(i)) continue;
        final geo = extentOf(i);
        if (geo == null) continue;
        if (geo.$1 <= probe && geo.$1 + geo.$2 > probe) {
          resolvedEntry = _entryWithCommentsFallback(i);
          resolvedComments = _entries[i].isSeparator;
          resolvedIndex = i;
          break;
        }
      }
    }

    if (resolvedEntry == null) {
      for (var i = 0; i < _entries.length; i++) {
        if (!resolvable(i)) continue;
        final geo = extentOf(i);
        if (geo == null) continue;
        final start = geo.$1;
        final extent = geo.$2;
        // The entry crossing the anchor line: starts at/above it and ends below.
        if (start <= probe && start + extent > probe) {
          resolvedEntry = _entryWithCommentsFallback(i);
          resolvedComments = _entries[i].isSeparator;
          resolvedIndex = i;
          break;
        }
        final entry = _entries[i];
        if (!entry.isImage) continue;
        if (start <= probe) {
          // Wholly above the anchor; remember as the running "last above".
          lastAbove = entry;
          continue;
        }
        // start > probe: first image beginning below the anchor. If an earlier
        // image sits above it, a separator holds the anchor between them — stay
        // on that finished page rather than advancing into the page below.
        resolvedEntry = lastAbove ?? entry;
        break;
      }
    }
    current = resolvedEntry;
    onComments = resolvedComments;
    _lastResolvedIndex = resolvedIndex >= 0 ? resolvedIndex : null;
    current ??= lastAbove;
    // Scrolled to the very bottom: a final image shorter than the viewport
    // sits fully below the leading edge (its top never reaches it), so the
    // straddle search stops one image early and the indicator sticks at e.g.
    // 29/30 — never equalling maxPage, so the read-complete mark never shows
    // (issue #115, non-seamless case). Snap to the last laid-out image.
    final pos = _scrollController.position;
    if (!onComments &&
        pos.hasContentDimensions &&
        pos.maxScrollExtent > pos.minScrollExtent &&
        pos.pixels >= pos.maxScrollExtent - 1 &&
        !_hasPendingVisibleImages(box)) {
      current = _lastLaidOutImageEntry() ?? current;
    }
    current ??= _entries.firstWhere(
      (e) => e.isImage,
      orElse: () => _entries.isEmpty
          ? const _ContinuousReaderEntry.separator(chapter: 0, hasNext: false)
          : _entries.first,
    );
    _readingComments = onComments;
    if (!current.isImage) return;
    _syncReaderLocation(current);
    if (seamlessChapterReading) {
      _maybeLoadAroundCurrent(current);
      _cacheAround(current);
    } else {
      cacheImages(current.page);
    }
  }

  /// Loading placeholders cannot establish that the chapter end is visible.
  bool _hasPendingVisibleImages(RenderBox viewport) {
    final visible = viewport.localToGlobal(Offset.zero) & viewport.size;
    for (final state in imageStates) {
      if (state is! _ComicImageState ||
          !state.mounted ||
          state._imageInfo != null) {
        continue;
      }
      final box = state.context.findRenderObject();
      if (box is RenderBox &&
          box.attached &&
          box.hasSize &&
          visible.overlaps(box.localToGlobal(Offset.zero) & box.size)) {
        return true;
      }
    }
    for (final state in rawImageStates.whereType<_RawPageImageState>()) {
      if (!state.mounted || !state._isPending) continue;
      final box = state.context.findRenderObject();
      if (box is RenderBox &&
          box.attached &&
          box.hasSize &&
          visible.overlaps(box.localToGlobal(Offset.zero) & box.size)) {
        return true;
      }
    }
    return false;
  }

  /// Loads the previous/next chapter as the current reading position
  /// approaches a chapter boundary.
  void _maybeLoadAroundCurrent(_ContinuousReaderEntry current) {
    final chapterImages = _continuousChapterImages[current.chapter];
    if (chapterImages == null) return;
    const edge = 3; // pages from the boundary that trigger a window slide
    // Near the end -> ensure next chapter.
    if (current.page >= chapterImages.length - _kNextChapterLeadPages) {
      final next = reader.visibleChapterFrom(current.chapter, 1);
      if (next != null) {
        unawaited(
          _ensureContinuousChapterLoaded(next).then((_) {
            if (mounted) _prefetchContinuousChapterHead(next);
          }),
        );
      }
    }
    // Near the start -> ensure previous chapter. At the very top of a chapter
    // the pivot sits at offset 0; loading the previous chapter there makes its
    // tail part of the reverse sliver, and the cache extent immediately builds
    // and downloads those pages as preloads. On a cold open that put another
    // chapter's tail in front of the visible page in the download queue
    // (measured: 11 preloads waiting, 0 page-priority requests in flight).
    // Wait until the reader actually moves upward into the reverse sliver.
    final position = _scrollController.hasClients
        ? _scrollController.position
        : null;
    final movedUp = position != null && position.pixels < -0.5;
    if (current.page <= edge + 1 && (current.page > 1 || movedUp)) {
      final prev = reader.visibleChapterFrom(current.chapter, -1);
      if (prev != null) {
        _ensureContinuousChapterLoaded(prev);
      }
    }
  }

  /// Downloads the first few pages of [chapter] before the reader reaches it.
  ///
  /// The requests stay at [ImageLoadQueue.preload] priority, so a visible page
  /// always wins a slot. This only fills the disk cache; decoding and texture
  /// upload still happen in the normal idle-prefetch window once those pages
  /// are close enough to be built.
  void _prefetchContinuousChapterHead(int chapter) {
    final images = _continuousChapterImages[chapter];
    if (!mounted || images == null || images.isEmpty) return;
    if (!_continuousPrefetchedChapterHeads.add(chapter)) return;
    final pages = <int>[];
    for (final entry in _imageEntries(
      chapter,
      images,
    ).take(_kNextChapterHeadPages)) {
      _preDownloadImageEntry(entry, context, priority: ImageLoadQueue.preload);
      pages.add(entry.page);
      final pairImageKey = entry.pairImageKey;
      if (pairImageKey != null && entry.pairPage > 0) {
        _preDownloadImageEntry(
          _ContinuousReaderEntry.image(
            chapter: chapter,
            page: entry.pairPage,
            imageKey: pairImageKey,
          ),
          context,
          priority: ImageLoadQueue.preload,
        );
        pages.add(entry.pairPage);
      }
    }
    Log.info('ReaderPrefetch', 'next chapter=$chapter head pages=$pages');
  }

  double? _futurePosition;

  void smoothTo(double offset) {
    if (HardwareKeyboard.instance.isShiftPressed) {
      return;
    }
    var currentLocation = scrollController.position.pixels;
    var old = _futurePosition;
    _futurePosition ??= currentLocation;
    double k = (_futurePosition! - currentLocation).abs() / 1600 + 1;
    final customSpeed = appdata.settings.getReaderSetting(
      context.reader.cid,
      context.reader.type.sourceKey,
      "readerScrollSpeed",
    );
    if (customSpeed is num) {
      k *= customSpeed;
    }
    _futurePosition = _futurePosition! + offset * k;
    var beforeOffset = (_futurePosition! - currentLocation).abs();
    _futurePosition = _futurePosition!.clamp(
      scrollController.position.minScrollExtent,
      scrollController.position.maxScrollExtent,
    );
    var afterOffset = (_futurePosition! - currentLocation).abs();
    if (_futurePosition == old) return;
    var target = _futurePosition!;
    var duration = const Duration(milliseconds: 160);
    if (afterOffset < beforeOffset) {
      duration = duration * (afterOffset / beforeOffset);
      if (duration < Duration(milliseconds: 10)) {
        duration = Duration(milliseconds: 10);
      }
    }
    scrollController
        .animateTo(_futurePosition!, duration: duration, curve: Curves.linear)
        .then((_) {
          var current = scrollController.position.pixels;
          if (current == target && current == _futurePosition) {
            _futurePosition = null;
          }
        });
  }

  void onPointerSignal(PointerSignalEvent event) {
    if (event is PointerScrollEvent) {
      if (!_isMouseScrolling) {
        setState(() {
          _isMouseScrolling = true;
        });
      }
      if (isCTRLPressed) {
        return;
      }
      void scroll(PointerSignalEvent _) {
        _cancelProgrammaticPageTurn();
        smoothTo(event.scrollDelta.dy);
      }

      if (_axis == Axis.horizontal && reader.showChapterCommentsAtEnd) {
        // Let the comments' vertical list consume the wheel first.
        GestureBinding.instance.pointerSignalResolver.register(event, scroll);
      } else {
        scroll(event);
      }
    }
  }

  void _cancelProgrammaticPageTurn() {
    _turnInteractionGeneration++;
    _boundaryTurnChapter = null;
    _pageTurnCoordinator.cancel();
  }

  // ----- Auto scroll -----
  // Runs as a scroll activity, so a touch, fling, wheel or page turn simply
  // replaces it; it comes back once the list has been left alone.

  static const _autoScrollResumeDelay = Duration(milliseconds: 600);

  AutoScrollActivity? _autoScrollActivity;
  Timer? _autoScrollResumeTimer;

  /// Holds the last page of a single chapter on screen before moving on.
  Timer? _autoScrollEndTimer;

  /// Sub-pixel distance owed from earlier frames.
  double _autoScrollCarry = 0;

  /// Image extent across the scroll axis; the speed is relative to it.
  double _crossExtent = 0;

  double _devicePixelRatio = 1;

  /// Debug: `autoscroll=<1..30>` in `jitter_flags.txt` starts the auto-scroll
  /// activity by itself once the reader is laid out.
  ///
  /// Auto scroll is the only way to watch this reader move without a finger on
  /// the glass, and that matters: a hand adds 240 Hz pointer batches, fling
  /// velocity estimates and lift-off, so the one motion the user reports — the
  /// strip sliding at a constant, slow, perfectly predictable pace — is the one
  /// no gesture reproduces. With the speed coming from the flag instead of the
  /// reader setting, the motion is identical run to run, which is what makes
  /// two builds comparable frame by frame.
  static final int? _debugAutoScrollLevel = int.tryParse(
    ReaderJitterProbe.flagValue('autoscroll') ?? '',
  );

  bool get _debugAutoScroll => _debugAutoScrollLevel != null;

  /// Whether the scroll offset is kept on the physical pixel grid.
  ///
  /// Off while zoomed in: the picture is being panned inside a scaled
  /// transform, so the offset is no longer the thing that decides the sampling
  /// phase, and snapping it would make the pan feel notched.
  bool get _snapScrollToPixel =>
      !isImageZoomed && ReaderJitterProbe.flag('snap');

  /// Whether drag deltas are spread evenly over frames instead of being applied
  /// in whatever bursts the platform delivers them.
  ///
  /// On by default; `even=off` in `jitter_flags.txt` restores the raw behaviour
  /// for A/B measurement. Off while zoomed in, for the same reason snapping is:
  /// the drag is panning a zoomed picture, not scrolling a strip, and holding
  /// deltas back would only add lag to a pan the finger expects to follow it
  /// exactly.
  bool get _redistributeDeltas =>
      !isImageZoomed && ReaderJitterProbe.flag('even');

  @override
  void syncAutoScroll() {
    if (!mounted || _debugAutoScroll) return;
    if (reader.autoScrollRunning) {
      // A resume already pending keeps its delay, e.g. the beat after a touch.
      if (_autoScrollResumeTimer == null) {
        _scheduleAutoScrollResume(Duration.zero);
      }
    } else {
      _stopAutoScroll();
    }
  }

  void _stopAutoScroll() {
    _autoScrollResumeTimer?.cancel();
    _autoScrollResumeTimer = null;
    _autoScrollEndTimer?.cancel();
    _autoScrollEndTimer = null;
    _autoScrollActivity?.delegate.goBallistic(0.0);
  }

  void _scheduleAutoScrollResume([Duration delay = _autoScrollResumeDelay]) {
    _autoScrollResumeTimer?.cancel();
    _autoScrollResumeTimer = Timer(delay, _resumeAutoScroll);
  }

  void _resumeAutoScroll() {
    _autoScrollResumeTimer = null;
    if (!mounted ||
        !(reader.autoScrollRunning || _debugAutoScroll) ||
        _autoScrollActivity != null ||
        _autoScrollEndTimer != null) {
      return;
    }
    if (!_scrollController.hasClients) {
      _scheduleAutoScrollResume();
      return;
    }
    final position = _scrollController.position;
    // A finger, a fling, the wheel, a page turn or a popup owns the list.
    if (fingers > 0 ||
        position.isScrollingNotifier.value ||
        _pageTurnCoordinator.intendedTarget != null ||
        reader._autoTurnInterrupted) {
      _scheduleAutoScrollResume();
      return;
    }
    // Don't carry the reader past a page that hasn't appeared yet, nor start
    // before the list has its extents: settling then has nothing to go by.
    if (_isVisibleImageLoading() || !position.hasContentDimensions) {
      _scheduleAutoScrollResume(const Duration(milliseconds: 300));
      return;
    }
    if (position.pixels >= position.maxScrollExtent - 0.5) {
      _onAutoScrollReachedEnd();
      return;
    }
    if (position is! ScrollPositionWithSingleContext) return;
    _futurePosition = null;
    final activity = AutoScrollActivity(
      position,
      vsync: position.context.vsync,
      nextPixels: _nextAutoScrollPixels,
      onDispose: _onAutoScrollActivityEnded,
    );
    // Set first: the start notification fires inside beginActivity.
    _autoScrollActivity = activity;
    position.beginActivity(activity);
  }

  void _onAutoScrollActivityEnded() {
    _autoScrollActivity = null;
    if (mounted && (reader.autoScrollRunning || _debugAutoScroll)) {
      _scheduleAutoScrollResume();
    }
  }

  double? _nextAutoScrollPixels(double seconds) {
    if (!mounted ||
        !_scrollController.hasClients ||
        fingers > 0 ||
        (!_debugAutoScroll && reader._autoTurnInterrupted)) {
      return null;
    }
    final position = _scrollController.position;
    // `_isVisibleImageLoading()` used to be part of this guard, and it was the
    // worst thing in the auto-scroll path: it is a full pass over every image
    // state with a `getTransformTo` per unresolved page, run on *every tick*
    // (i.e. every frame), and returning null here does not merely pause — it
    // disposes the activity, and `_onAutoScrollActivityEnded` then waits
    // [autoScrollResumeDelay] = 600 ms before starting a new one. A page whose
    // preview was on screen therefore froze the strip for over half a second,
    // which is the "stops and starts, one step at a time" report.
    //
    // Continuous scrolling does not need the guard at all: a page that is not
    // ready yet shows its placeholder and fills in, which is what every webtoon
    // viewer does. It is kept for *starting* a run (see [_resumeAutoScroll]),
    // where it answers a different question — "is there anything to read yet".
    if (!position.hasContentDimensions ||
        position.pixels >= position.maxScrollExtent - 0.5) {
      return null;
    }
    final (step, carry) = autoScrollStep(
      _autoScrollSpeed() * _evenFrameSeconds(seconds),
      _autoScrollCarry,
      _devicePixelRatio,
    );
    _autoScrollCarry = carry;
    return math.min(position.pixels + step, position.maxScrollExtent);
  }

  /// The last few raw frame intervals, minimum included.
  ///
  /// Auto scroll is time-based: `step = speed * dt`. That is right while frames
  /// arrive on time and wrong the instant one does not — a frame that arrives
  /// after two vsyncs asks for a double step, so the strip stands still for one
  /// vsync and then leaps twice as far. Measured on the tablet (2026-11-24,
  /// 20064 frames of `autoscroll=25`): `missed=249`, i.e. **1.24 % of frames
  /// arrive late, at random** — about 1.8 leaps per second, each one a 26 px
  /// jump. That is the "it still jitters, there is no pattern" report, and no
  /// geometry, layout or sampling probe can see it because the *positions* it
  /// passes are all correct; only the timing of the arrival is not.
  ///
  /// The smallest of the recent intervals is the real refresh interval: a stall
  /// can only lengthen an interval, never shorten one. A frame that arrives
  /// more than 1.5x that late advances by exactly one refresh interval, so the
  /// motion pauses for a vsync instead of leaping to catch up. The distance
  /// then ends up short by the stall itself — invisible — where a leap is not.
  final _autoScrollIntervals = List<double>.filled(8, 0);
  int _autoScrollIntervalIndex = 0;

  /// 240 Hz upper bound: below this, a "frame interval" is a ticker artefact.
  static const double _fastestPlausibleFrame = 1 / 240;

  /// 30 Hz lower bound: above this, an interval is a stall, not a display.
  static const double _slowestPlausibleFrame = 1 / 30;

  double _evenFrameSeconds(double raw) {
    if (!raw.isFinite || raw <= 0) return _fastestPlausibleFrame;
    if (raw >= _fastestPlausibleFrame) {
      _autoScrollIntervals[_autoScrollIntervalIndex] = raw;
      _autoScrollIntervalIndex = (_autoScrollIntervalIndex + 1) & 7;
    }
    var fastest = double.infinity;
    for (final interval in _autoScrollIntervals) {
      if (interval > 0 && interval < fastest) fastest = interval;
    }
    if (!fastest.isFinite) {
      return raw.clamp(_fastestPlausibleFrame, _slowestPlausibleFrame);
    }
    final nominal = fastest.clamp(
      _fastestPlausibleFrame,
      _slowestPlausibleFrame,
    );
    return raw <= nominal * 1.5 ? raw : nominal;
  }

  /// Logical pixels per second.
  double _autoScrollSpeed() {
    final level = autoScrollSpeedOf(
      _debugAutoScrollLevel ?? reader.effectiveSetting('autoScrollSpeed'),
    );
    return autoScrollWidthsPerSecond(level) * _crossExtent;
  }

  void _onAutoScrollReachedEnd() {
    if (seamlessChapterReading) {
      final last = _entries.lastOrNull;
      if (last == null || !last.hasNext) {
        reader.stopAutoPageTurning(
          message: "Reached the end. Auto page turning stopped".tl,
        );
      } else if (last.error != null) {
        reader.stopAutoPageTurning(message: "Auto page turning stopped".tl);
      } else {
        // The next chapter is loading in behind the join page.
        _scheduleAutoScrollResume(const Duration(seconds: 1));
      }
      return;
    }
    // About as long as the last lines had while scrolling into view.
    final viewExtent = _scrollController.position.viewportDimension;
    final speed = _autoScrollSpeed();
    final seconds = speed > 0 ? (viewExtent / speed / 2).clamp(1.5, 6.0) : 3.0;
    _autoScrollEndTimer = Timer(
      Duration(milliseconds: (seconds * 1000).round()),
      _onAutoScrollEndHeld,
    );
  }

  void _onAutoScrollEndHeld() {
    _autoScrollEndTimer = null;
    if (!mounted || !reader.autoScrollRunning) return;
    final position = _scrollController.hasClients
        ? _scrollController.position
        : null;
    if (position == null ||
        position.pixels < position.maxScrollExtent - 0.5 ||
        reader._autoTurnInterrupted) {
      // Scrolled back up meanwhile, or a popup is up: decide again later.
      _scheduleAutoScrollResume();
      return;
    }
    context.readerScaffold.setFloatingButton(0);
    if (!reader.toNextChapter()) {
      reader.stopAutoPageTurning(
        message: "Reached the end. Auto page turning stopped".tl,
      );
    }
  }

  /// Whether a page on screen has nothing at all to paint yet.
  ///
  /// Deliberately not "is still loading its final image": a page showing its
  /// preview has something to read, so waiting for it is waiting for a
  /// sharpness change, not for content. See [_RawPageImageState._isBlank] and
  /// the note in [_nextAutoScrollPixels] for why the distinction matters.
  bool _isVisibleImageLoading() {
    final viewportBox = context.findRenderObject();
    if (viewportBox is! RenderBox || !viewportBox.hasSize) return false;
    final viewport = viewportBox.localToGlobal(Offset.zero) & viewportBox.size;
    for (final state in imageStates.whereType<_ComicImageState>()) {
      if (!state.mounted ||
          state._imageInfo != null ||
          state._lastException != null) {
        continue;
      }
      final box = state.context.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) continue;
      final rect = MatrixUtils.transformRect(
        box.getTransformTo(null),
        Offset.zero & box.size,
      );
      if (rect.isFinite && !rect.isEmpty && rect.overlaps(viewport)) {
        return true;
      }
    }
    for (final state in rawImageStates.whereType<_RawPageImageState>()) {
      if (!state.mounted || !state._isBlank) continue;
      final box = state.context.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) continue;
      final rect = MatrixUtils.transformRect(
        box.getTransformTo(null),
        Offset.zero & box.size,
      );
      if (rect.isFinite && !rect.isEmpty && rect.overlaps(viewport)) {
        return true;
      }
    }
    return false;
  }

  /// Entry [_cacheAround] last ran for; the scroll listener settles every
  /// frame, and the entry list scan is wasted while the page has not moved.
  int _lastCacheAroundChapter = -1;
  int _lastCacheAroundPage = -1;

  /// Entry index [_cacheAround] last downloaded around, used to tell a page
  /// turn (index moves by one) from a fling (it jumps).
  DateTime? _lastCacheAroundAt;

  /// Page [cacheImages] last downloaded around, same purpose.
  int? _lastPrefetchPage;

  Timer? _idlePrecacheTimer;

  /// Decodes the entries just past the viewport while the reader is idle.
  ///
  /// Decoding ahead *during* a fling was tried before and made seamless mode
  /// choppier (issue #260): every page the window slid over decoded mid-fling.
  /// Gating on [AcnetUpscaler.busy] keeps the work in the gaps between flings,
  /// which is where mihon-webdav puts its prefetch too.
  void _scheduleIdlePrecache(_ContinuousReaderEntry current) {
    _idlePrecacheTimer?.cancel();
    _idlePrecacheTimer = Timer(const Duration(milliseconds: 350), () {
      unawaited(_precacheAheadIdle(current));
    });
  }

  /// The enhanced page as a stack of bands, or null when it has none yet.
  ///
  /// Bands keep every texture small: the page arrives one 256 px slice at a
  /// time instead of a single multi-megabyte upload, which is what mihon-webdav
  /// gets from SubsamplingScaleImageView's tile decoding.
  BandedPageData? _enhancedBandsOf(String imageKey, int page) {
    if (appdata.settings['readerAcnetBands'] != true) return null;
    final upscaler = AcnetUpscaler.instance;
    if (!upscaler.isEnabled) return null;
    final reader = context.reader;
    if (reader.mode != ReaderMode.continuousTopToBottom) return null;
    final eid =
        reader.widget.chapters?.ids.elementAtOrNull(reader.chapter - 1) ?? '0';
    final diskKey = ImageDownloader.imageCacheKey(
      imageKey,
      reader.type.comicSource?.key,
      reader.cid,
      eid,
    );
    return upscaler.enhancedBandsSync(diskKey);
  }

  Future<void> _precacheAheadIdle(_ContinuousReaderEntry current) async {
    if (!mounted) return;
    if (AcnetUpscaler.activelyScrolling) {
      // Only an actual movement is a reason to stay off the raster thread.
      // `busy` also covers [AcnetUpscaler.holdAfterOpen], which parks the model
      // for 2.5 s after opening a chapter; treating that as busy meant the
      // first two or three pages were never warmed, so the first fling paid
      // their texture uploads. The scroll-quiet window after a fling is a good
      // time to do this work too.
      _scheduleIdlePrecache(current);
      return;
    }
    final idx = _indexOfEntry(current.chapter, current.page);
    _preDownloadAround(idx);
    // How many pages to prepare is a property of the device, not a constant:
    // a page costs one full-size texture upload on the raster thread, so a slow
    // device prepares none and a fast one may do three. Stretching this to six
    // once measured worse (4.26% vs 2.83% of frames over budget).
    //
    // A device that has never been graded (a fresh install, before the ACNet
    // benchmark ran) reports zero here, which silently turned decode-ahead off
    // altogether: every page was then decoded on the frame it scrolled in. One
    // page is the minimum that keeps the next page prepared without competing
    // with a fling.
    final window = _isCloudLibraryReader
        ? 1
        : math.max(AcnetUpscaler.instance.idleWindow, 1);
    if (window <= 0) return;
    var decoded = 0;
    for (var i = idx + 1; i < _entries.length && decoded < window; i++) {
      final entry = _entries[i];
      if (!entry.isImage) continue;
      if (!mounted || AcnetUpscaler.activelyScrolling) return;
      final rawProvider = _createImageProviderFromKey(
        entry.imageKey!,
        context,
        entry.page,
        chapter: entry.chapter,
        preferRaw: true,
      );
      if (await _prepareRawPageTexture(entry, rawProvider)) {
        decoded++;
        continue;
      }
      final provider = await _precacheImageEntry(entry, context);
      decoded++;
      // Decoding is only half of what a cold page costs: the texture upload
      // happens on the frame the page is first *drawn*, 24~26 ms of raster work
      // on the tablet. Pay it here, while nothing is moving, instead of in the
      // middle of the next fling. See [ImageTextureWarmer].
      if (provider == null || !mounted || AcnetUpscaler.activelyScrolling) {
        continue;
      }
      final warmMs = await ImageTextureWarmer.warm(provider);
      if (warmMs != null) {
        Log.info('ReaderWarmup', 'page=${entry.page} upload=${warmMs}ms');
      }
    }
  }

  /// Pre-download (never decode) around the current entry in seamless mode.
  ///
  /// Decoding is left to the sliver's cacheExtent through [ComicImage], whose
  /// scroll-aware provider holds off during fast flings. Decoding here via
  /// [precacheImage] bypassed that and ran mid-fling on every page the window
  /// slid over, which is what made seamless mode feel choppier (issue #260).
  ///
  /// The window itself is downloaded by [_precacheAheadIdle], not here. Filling
  /// it on every page change queued a hundred requests behind the four download
  /// slots while the reader was moving (measured: 160 waiting, a visible page
  /// waiting 10~50 s for its turn), and the pages being queued for were ones
  /// the fling had already gone past.
  void _cacheAround(_ContinuousReaderEntry current) {
    if (current.chapter == _lastCacheAroundChapter &&
        current.page == _lastCacheAroundPage) {
      return;
    }
    PerfProbe.mark('cacheAround');
    // The visible page is already downloading; this listener only learns its
    // header size so its layout height is right before the codec finishes.
    // The visible page must not start life as a preload. `loadComicImage`
    // deduplicates streams by cache key, so if this call grabs the slot first
    // the reader's own provider reuses a preload-priority download and the
    // visible page waits behind every other preload. Ask for it at page
    // priority; the provider then reuses that stream.
    _preDownloadImageEntry(current, context, priority: ImageLoadQueue.page);
    // The pages directly above and below are the ones whose reflow would move
    // what is on screen, and they are the next to be laid out. Ask for their
    // sizes before they enter the cache extent. `_preDownloadAround` skips the
    // neighbours it already asked for, so this does not duplicate a request.
    final currentIndex = _indexOfEntry(current.chapter, current.page);
    for (var step = -1; step <= 1; step += 2) {
      for (
        var i = currentIndex + step;
        i >= 0 && i < _entries.length;
        i += step
      ) {
        final entry = _entries[i];
        if (!entry.isImage) continue;
        final cacheKey = '${entry.chapter}:${entry.page}:${entry.imageKey}';
        if (_continuousCachedImages.add(cacheKey)) {
          _preDownloadImageEntry(
            entry,
            context,
            priority: step < 0 ? ImageLoadQueue.page : ImageLoadQueue.preload,
          );
        }
        break;
      }
    }
    _lastCacheAroundChapter = current.chapter;
    _lastCacheAroundPage = current.page;
    ImageLoadQueue.noteVisible(
      reader.widget.chapters?.ids.elementAtOrNull(current.chapter - 1) ?? '0',
      current.page,
    );
    final now = DateTime.now();
    final previous = _lastCacheAroundAt;
    _lastCacheAroundAt = now;
    _scheduleIdlePrecache(current);
    // A page turn is at least a few hundred milliseconds of reading; anything
    // faster is a fling, and a fling wants the frame budget, not the network.
    if (previous != null &&
        now.difference(previous) < const Duration(milliseconds: 400)) {
      return;
    }
    // Network lead, not frame budget: the pages the reader will reach next.
    //
    // One page of lead was not enough. A page image takes 1.4~3.1 s to fetch
    // (measured 2026-11-24 on the tablet) and a fast auto-scroll crosses one
    // every 1.6 s, so the texture request for the next page started while its
    // bytes were still arriving: the decode waited on the download, the page
    // entered as a preview, and the swap to its texture then happened on
    // screen. Filling `preCacheCount` pages here — the same window the idle
    // pass fills, just also while moving — keeps the download off the critical
    // path. The requests stay at [ImageLoadQueue.preload] priority (only ±2
    // pages of the visible one are `page`), so they can never delay the row
    // being read, and `_continuousCachedImages` keeps each page to one request.
    final idx = _indexOfEntry(current.chapter, current.page);
    var remaining = preCacheCount.clamp(2, 6);
    for (var i = idx + 1; i < _entries.length && remaining > 0; i++) {
      final entry = _entries[i];
      if (!entry.isImage) continue;
      remaining--;
      if (_continuousCachedImages.add(
        '${entry.chapter}:${entry.page}:${entry.imageKey}',
      )) {
        _preDownloadImageEntry(
          entry,
          context,
          priority: ImageLoadQueue.priorityFor(
            reader.widget.chapters?.ids.elementAtOrNull(entry.chapter - 1) ??
                '0',
            entry.page,
          ),
        );
      }
    }
  }

  /// Downloads the preload window around entry [idx]; called when the reader
  /// has stopped moving.
  void _preDownloadAround(int idx) {
    var remaining = preCacheCount;
    for (var i = idx + 1; i < _entries.length && remaining > 0; i++) {
      final entry = _entries[i];
      if (!entry.isImage) continue;
      remaining--;
      final cacheKey = '${entry.chapter}:${entry.page}:${entry.imageKey}';
      if (_continuousCachedImages.add(cacheKey)) {
        _preDownloadImageEntry(
          entry,
          context,
          priority: ImageLoadQueue.priorityFor(
            reader.widget.chapters?.ids.elementAtOrNull(entry.chapter - 1) ??
                '0',
            entry.page,
          ),
        );
      }
    }
    // At the top of a chapter the previous chapter's last pages are directly
    // above the viewport, so the old symmetric window downloaded them too.
    // On a cold open that put another chapter's tail behind the visible page
    // in the download queue (measured: 25 preloads waiting while page 1 was
    // still loading). Readers move forward; the previous chapter can be
    // fetched when the reader actually reaches that edge.
    final anchor = idx >= 0 && idx < _entries.length ? _entries[idx] : null;
    if (anchor != null && anchor.isImage && anchor.page <= 2) return;
    remaining = preCacheCount;
    for (var i = idx - 1; i >= 0 && remaining > 0; i--) {
      final entry = _entries[i];
      if (!entry.isImage) continue;
      remaining--;
      final cacheKey = '${entry.chapter}:${entry.page}:${entry.imageKey}';
      if (_continuousCachedImages.add(cacheKey)) {
        _preDownloadImageEntry(
          entry,
          context,
          priority: ImageLoadQueue.priorityFor(
            reader.widget.chapters?.ids.elementAtOrNull(entry.chapter - 1) ??
                '0',
            entry.page,
          ),
        );
      }
    }
  }

  /// Pre-download around [current] page in non-seamless (single-chapter) mode.
  void cacheImages(int current) {
    final previousPage = _lastPrefetchPage;
    _lastPrefetchPage = current;
    ImageLoadQueue.noteVisible(reader.eid, current);
    if (current >= 1 && current <= reader.maxPage) {
      _preDownloadImage(current, context, priority: ImageLoadQueue.page);
      _scheduleIdlePrecache(
        _ContinuousReaderEntry.image(
          chapter: reader.chapter,
          page: current,
          imageKey: reader.images!.elementAtOrNull(current - 1),
        ),
      );
    }
    if (previousPage != null && (current - previousPage).abs() > 1) {
      // Flinging: see [_cacheAround]. The idle timer covers the window after.
      return;
    }
    for (int i = current + 1; i <= current + preCacheCount; i++) {
      if (i >= 1 && i <= reader.maxPage && _cachedPages.add(i)) {
        _preDownloadImage(
          i,
          context,
          priority: ImageLoadQueue.priorityFor(reader.eid, i),
        );
      }
    }
  }

  void _updateSwipeChangeChapter() {
    if (prepareToPrevChapter) {
      jumpToNextChapter = false;
      jumpToPrevChapter =
          scrollController.offset <
          scrollController.position.minScrollExtent - _kChangeChapterOffset;
    } else if (prepareToNextChapter) {
      jumpToNextChapter =
          scrollController.offset >
          scrollController.position.maxScrollExtent + _kChangeChapterOffset;
      jumpToPrevChapter = false;
    }
  }

  bool onScaleUpdate([double? scale]) {
    if (AcnetUpscaler.instance.isEnabled) {
      AcnetUpscaler.noteScrollDragging(true);
      AcnetUpscaler.notifyScrollActivity();
    }
    if (prepareToNextChapter || prepareToPrevChapter) {
      setState(() {
        prepareToPrevChapter = false;
        prepareToNextChapter = false;
      });
      context.readerScaffold.setFloatingButton(0);
    }
    var isZoomedIn = (scale ?? photoViewController.scale) != 1.0;
    if (isZoomedIn != this.isZoomedIn) {
      setState(() {
        this.isZoomedIn = isZoomedIn;
      });
    }
    return false;
  }

  Widget _buildChapterJoinPage(
    BuildContext context,
    _ContinuousReaderEntry entry,
  ) {
    if (entry.chapter > 0 && reader.showChapterCommentsAtEnd) {
      final chapters = reader.widget.chapters!;
      final vertical = reader.mode == ReaderMode.continuousTopToBottom;
      final gestures = context.readerScaffold._gestureDetectorState;
      final comments = EmbeddedChapterCommentsPage(
        key: ValueKey('chapter-comments-${entry.chapter}'),
        comicId: reader.cid,
        epId: chapters.ids.elementAt(entry.chapter - 1),
        source: reader.type.comicSource!,
        comicTitle: reader.widget.name,
        chapterTitle: _chapterTitle(entry.chapter),
        scrollWithReader: vertical,
        chapterNavigation: _buildCommentsNavigation(entry),
        onPageTap: gestures?.onChapterCommentsTap,
      );
      return KeyedSubtree(
        key: _itemKeyFor(entry.chapter, 0),
        child: SizedBox(
          width: MediaQuery.sizeOf(context).width,
          height: vertical ? null : MediaQuery.sizeOf(context).height,
          child: gestures?.wrapChapterComments(comments) ?? comments,
        ),
      );
    }
    // chapter == 0 means this is a "previous chapter" separator at the top
    final isPrevChapterSeparator = entry.chapter == 0;
    final title = !entry.hasNext
        ? 'No next chapter'.tl
        : isPrevChapterSeparator
        ? 'Previous Chapter'.tl
        : 'Next Chapter'.tl;
    final subtitle = entry.hasNext && entry.nextChapter != null
        ? _chapterTitle(entry.nextChapter!)
        : reader.widget.name;
    final status = entry.error != null
        ? 'Tap to retry'.tl
        : entry.isLoading
        ? 'Loading'.tl
        : null;
    // Not reader.size: that reads the RenderBox during build, so it returns the
    // previous layout's size and stays stale after a rotation.
    final viewportSize = MediaQuery.sizeOf(context);
    return ColoredBox(
      color: reader.readerBackgroundColor,
      child: SizedBox(
        width: viewportSize.width,
        height: viewportSize.height,
        child: Center(
          child: InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: entry.hasNext && entry.nextChapter != null
                ? () {
                    setState(() {
                      _continuousChapterErrors.remove(entry.nextChapter);
                      _rebuildEntries();
                    });
                    _ensureContinuousChapterLoaded(entry.nextChapter!);
                  }
                : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 28),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    !entry.hasNext
                        ? Icons.done_all_rounded
                        : isPrevChapterSeparator
                        ? Icons.keyboard_arrow_up_rounded
                        : Icons.keyboard_arrow_down_rounded,
                    size: 42,
                    color: context.colorScheme.primary,
                  ),
                  const SizedBox(height: 12),
                  Text(title, style: ts.s18.bold, textAlign: TextAlign.center),
                  const SizedBox(height: 8),
                  Text(
                    subtitle,
                    style: ts.s14.withColor(context.colorScheme.outline),
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (status != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      status,
                      style: ts.s12.withColor(
                        entry.error != null
                            ? context.colorScheme.error
                            : context.colorScheme.outline,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCommentsNavigation(_ContinuousReaderEntry entry) {
    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextButton.icon(
            onPressed: entry.hasNext && !entry.isLoading
                ? () async {
                    final next = entry.nextChapter!;
                    if (seamlessChapterReading) {
                      await _ensureContinuousChapterLoaded(next);
                      if (!mounted ||
                          !_continuousChapterImages.containsKey(next)) {
                        return;
                      }
                    }
                    reader.toChapter(next);
                  }
                : null,
            icon: Icon(
              entry.hasNext
                  ? Icons.arrow_forward_rounded
                  : Icons.done_all_rounded,
            ),
            label: Text(
              entry.error != null
                  ? 'Tap to retry'.tl
                  : entry.isLoading
                  ? 'Loading'.tl
                  : entry.hasNext
                  ? 'Next Chapter'.tl
                  : 'No next chapter'.tl,
            ),
          ),
          if (entry.nextChapter != null)
            Text(
              _chapterTitle(entry.nextChapter!),
              style: ts.s12.withColor(context.colorScheme.outline),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
            ),
        ],
      ),
    );
  }

  /// Builds a single image entry widget, tagged with its position key so the
  /// scroll listener can read its render box.
  /// Wraps [entry]'s page in a listener for [AcnetUpscaler.upgraded].
  ///
  /// A page swaps from the raw scan to the enhanced copy when its enhancement
  /// lands, and the provider key carries a stamp for that swap. Only this page
  /// needs to rebuild for it; see the note in [ReaderState._onPageEnhanced].
  Widget _buildImageEntry(_ContinuousReaderEntry entry) =>
      PerfProbe.sync('entryBuild', () {
        if (!AcnetUpscaler.instance.isEnabled) return _buildImageEntryBody(entry);
        // `nowatch=on` A/B: the watcher is one more StatefulWidget (and one
        // more listener) per page; does removing it move the page-entry frame?
        if (ReaderJitterProbe.flag('nowatch', fallback: false)) {
          return _buildImageEntryBody(entry);
        }
        return _PageUpgradeWatcher(
          page: entry.page,
          stampOf: () => _entryUpgradeStamp(entry),
          builder: () => _buildImageEntryBody(entry),
        );
      });

  /// How far this entry's picture has moved from the raw scan.
  ///
  /// A landing bumps the shared [AcnetUpscaler.upgraded] notifier, and every
  /// entry that is built (the sliver keeps a screen and a half of them alive)
  /// used to rebuild on it. When five pages landed together that was five full
  /// passes over the cache extent: measured 13 UI stalls of up to 62 ms in one
  /// second, 15.8% janky frames for the landing window. The stamp changes only
  /// for the page that actually landed, so the rest keep their built subtree.
  int _entryUpgradeStamp(_ContinuousReaderEntry entry) {
    final key = entry.imageKey;
    if (key == null) return 0;
    final eid =
        reader.widget.chapters?.ids.elementAtOrNull(entry.chapter - 1) ?? '0';
    final diskKey = ImageDownloader.imageCacheKey(
      key,
      reader.type.comicSource?.key,
      reader.cid,
      eid,
    );
    final upscaler = AcnetUpscaler.instance;
    // Lets a key-only status change (slot recycle, encoded fallback written)
    // wake exactly the entry that shows this page.
    upscaler.rememberPageForKey(upscaler.cacheKeyOf(diskKey), entry.page);
    // Rebuild only when this page's enhanced copy (or the texture standing in
    // for it) changes. The scroll state is deliberately *not* part of this
    // value: rebuilding every page when a fling starts and again when it
    // settles re-binds the visible image twice, which is what made the content
    // pop and stutter instead of following the finger.
    return upscaler.upgradeStampFor(diskKey, entry.page) * 2 +
        (upscaler.textureFor(diskKey) != null ? 1 : 0);
  }

  /// Reserves the height an undecoded page will eventually occupy.
  ///
  /// A fixed 1.5 ratio is only correct for a typical portrait scan. Landscape
  /// spreads and long-strip pages would otherwise change the sliver's row
  /// height on decode and shift the content under a slow scroll. Use a nearby
  /// known page first, then the chapter's median known ratio; this mirrors the
  /// `knownAspectRatio` reservation in mihon-webdav's WebtoonPageHolder.
  ///
  /// When the chapter has no measured page yet (every reader session starts
  /// that way, because [ComicImage.clear] drops the previous session's sizes),
  /// fall back to the median of every page this reader has measured instead of
  /// the fixed constant: pages of one comic share a scan run, and the constant
  /// is 5% off the real 1.58 shape on this device.
  double _placeholderAspectRatioFor(int chapter, int page, String key) {
    // Only a ratio derived from a measured page is cached. Caching the
    // fallback would freeze a page to whatever estimate was current at its
    // first build, and the measurements that arrive a frame later — the very
    // next page's, usually — could never reach it.
    final images = _continuousChapterImages[chapter];
    if (images == null || images.isEmpty) {
      return ComicImage.defaultAspectRatio;
    }
    final cached = _placeholderAspectRatios[key];
    if (cached != null) return cached;
    final index = (page - 1).clamp(0, images.length - 1);
    double? nearby;
    for (
      var distance = 1;
      distance < images.length && nearby == null;
      distance++
    ) {
      for (final candidate in [index - distance, index + distance]) {
        if (candidate < 0 || candidate >= images.length) continue;
        final size = ComicImage.knownPageSize(images[candidate]);
        if (size == null || size.width <= 0 || size.height <= 0) continue;
        final ratio = size.height / size.width;
        if (ratio.isFinite && ratio >= 0.2 && ratio <= 12) {
          nearby = ratio;
          break;
        }
      }
    }
    if (nearby != null) {
      _placeholderAspectRatios[key] = nearby;
      return nearby;
    }
    final known = <double>[];
    for (final image in images) {
      final size = ComicImage.knownPageSize(image);
      if (size == null || size.width <= 0 || size.height <= 0) continue;
      final ratio = size.height / size.width;
      if (ratio.isFinite && ratio >= 0.2 && ratio <= 12) known.add(ratio);
    }
    if (known.isEmpty) return ComicImage.defaultAspectRatio;
    known.sort();
    final ratio = known[known.length ~/ 2];
    _placeholderAspectRatios[key] = ratio;
    return ratio;
  }

  /// Native banded raw rendering for very tall vertical strips.
  ///
  /// Only pages already present in the disk cache are routed here: the native
  /// decoder needs a file path, and a page that is still downloading must keep
  /// the normal Flutter path. Enhanced copies and their texture/band layers
  /// win over this, because those already avoid the full-page upload.
  Widget? _bandedRawFor(_ContinuousReaderEntry entry, Widget fallback) {
    if (!App.isAndroid ||
        reader.mode != ReaderMode.continuousTopToBottom ||
        entry.imageKey == null) {
      return null;
    }
    final key = entry.imageKey!;
    final size = ComicImage.knownPageSize(key);
    if (size == null || size.width <= 0) return null;
    if (size.height / size.width < 4) return null;
    // Whole-page decode is the default: one decode and one texture upload when
    // the page enters, instead of a native region decode per 768 px strip while
    // it scrolls past. Bands remain for the pages where one texture is simply
    // too big: the decoder caps a resized page at [BaseImageProvider.
    // maxDecodePixels], so past that point a single image is both a ~48 MB
    // texture and a page drawn softer than its own pixels.
    //
    // Reference: mihon-webdav measured SubsamplingScaleImageView holding one
    // ~26 MB w*h*4 buffer per *bound* page and OOM'd a 512 MB heap at 13 bound
    // pages; that is the same per-page cost this threshold is bounding.
    final pixels = size.width * size.height;
    if (appdata.settings['readerTallRawPageSingle'] != false &&
        pixels <= BaseImageProvider.maxDecodePixels) {
      return null;
    }
    final eid =
        reader.widget.chapters?.ids.elementAtOrNull(entry.chapter - 1) ?? '0';
    final diskKey = ImageDownloader.imageCacheKey(
      key,
      reader.type.comicSource?.key,
      reader.cid,
      eid,
    );
    final upscaler = AcnetUpscaler.instance;
    if (upscaler.textureFor(diskKey) != null ||
        _enhancedBandsOf(key, entry.page) != null) {
      return null;
    }
    final future = _bandedFiles.putIfAbsent(
      diskKey,
      () => _bandedFileFor(diskKey, key),
    );
    return FutureBuilder<String?>(
      future: future,
      builder: (context, snapshot) {
        final path = snapshot.data;
        if (path == null) return fallback;
        return BandedRawImage(
          path: path,
          imageWidth: size.width.round(),
          imageHeight: size.height.round(),
          backgroundColor: reader.readerBackgroundColor,
        );
      },
    );
  }

  Future<String?> _bandedFileFor(String diskKey, String imageKey) async {
    if (imageKey.startsWith('file://')) return imageKey.substring(7);
    try {
      final file = await CacheManager().findCache(diskKey);
      return file?.path;
    } catch (_) {
      return null;
    }
  }

  /// A page slot with no content, for A/B measurement only.
  ///
  /// The per-layer timers already say the page's own code is fast, so the
  /// question left is where the rest of the frame goes when a page enters the
  /// strip. `lean=on` makes every page a bare reserved box: if the build stays
  /// at ~10 ms, the cost is the sliver/delegate machinery and not the page's
  /// widget tree; if it collapses, the tree is the cost and the next bisect is
  /// inside it.
  Widget _buildLeanEntry(_ContinuousReaderEntry entry) {
    final size = MediaQuery.maybeSizeOf(context);
    final cross = size?.width ?? 400.0;
    final ratio = _placeholderAspectRatioFor(
      entry.chapter,
      entry.page,
      entry.imageKey ?? '',
    );
    return KeyedSubtree(
      key: _itemKeyFor(entry.chapter, entry.page),
      child: reader.mode == ReaderMode.continuousTopToBottom
          ? SizedBox(height: cross * ratio)
          : SizedBox(width: (size?.height ?? 600.0) * ratio),
    );
  }

  Widget _buildImageEntryBody(_ContinuousReaderEntry entry) =>
      PerfProbe.sync('imgBody', () => _buildImageEntryBodyImpl(entry));

  Widget _buildImageEntryBodyImpl(_ContinuousReaderEntry entry) {
    PerfProbe.hit('img');
    if (ReaderJitterProbe.flag('lean', fallback: false)) {
      return _buildLeanEntry(entry);
    }
    double? width, height;
    if (reader.mode == ReaderMode.continuousLeftToRight ||
        reader.mode == ReaderMode.continuousRightToLeft) {
      height = double.infinity;
    } else {
      width = double.infinity;
    }
    Widget imageOf(String key, int page) {
      final upscaler = AcnetUpscaler.instance;
      final eid =
          reader.widget.chapters?.ids.elementAtOrNull(entry.chapter - 1) ?? '0';
      final diskKey = ImageDownloader.imageCacheKey(
        key,
        reader.type.comicSource?.key,
        reader.cid,
        eid,
      );
      Widget bitmap({
        required bool preferRaw,
        VoidCallback? onImageReady,
      }) => ComicImage(
        // The image key is what the preloader knows the header size under, and
        // it survives the raw -> enhanced provider swap unchanged.
        pageKey: key,
        gaplessPlayback: true,
        // Pages are decoded close to their display size (the provider caps
        // them at the reader width), so the sampler almost never minifies and
        // a mipmap chain is pure overhead: a third more texture memory per
        // page, and on this device it showed up as repeated 7~11ms raster
        // frames while a freshly loaded page sat on screen. With plain
        // bilinear the same chapter measures raster90=1~2ms, and at a ~1.1x
        // scale the picture is identical.
        filterQuality: FilterQuality.low,
        image: _createImageProviderFromKey(
          key,
          context,
          page,
          chapter: entry.chapter,
          preferRaw: preferRaw,
        ),
        width: width,
        height: height,
        fit: BoxFit.contain,
        placeholderAspectRatio: _placeholderAspectRatioFor(
          entry.chapter,
          page,
          key,
        ),
        // The sliver's cacheExtent already bounds how many pages are built, so
        // let every one of them start loading immediately. Flutter's
        // ScrollAwareImageProvider would otherwise postpone the page that is
        // about to enter until the drag slows down, and it arrives as a blank
        // placeholder that pops in afterwards.
        deferImageLoading: false,
        widePageSplit: _widePageSplit,
        onInit: (state) => imageStates.add(state),
        onDispose: (state) => imageStates.remove(state),
        onImageReady: onImageReady,
      );
      // The raw scan is the one layer that is always present, always the same
      // provider, and never replaced when the enhanced copy arrives. This is
      // the mihon-webdav invariant: the visible page view is not re-bound, so
      // there is no frame in which it has no bitmap to paint.
      //
      // Building that raw subtree is the expensive half of this function: two
      // providers, a list lookup per chapter, the placeholder-ratio search and
      // a `RawPageImage`. A rebuild that only happens because the enhanced
      // copy advanced must not redo it, so it is memoized per entry.
      // The cache key carries the split setting: changing "split wide pages"
      // must produce a differently-built raw layer.
      // The placeholder ratio is part of the identity, not just decoration:
      // it is what the page's row height is first reserved at, and the row is
      // pinned to whatever value that first build used. A cache key without it
      // froze the very first build's guess — which on a cold chapter is the
      // fixed 1.5 fallback, taken before any page had been measured — into the
      // widget for the rest of the session. The chapter's real pages are 1.55
      // to 1.60, so every page then drew a few percent narrower than its row,
      // by a different amount each, and the left edge of each page's content
      // landed on a different sub-pixel phase: the seam between two pages was
      // never on one line, and it re-sampled as the scroll moved.
      final placeholderRatio = _placeholderAspectRatioFor(
        entry.chapter,
        page,
        key,
      );
      final rawCacheKey =
          '$key|${_widePageSplit.name}|${placeholderRatio.toStringAsFixed(4)}';
      if (_rawLayerCache.length > 64) _rawLayerCache.clear();
      final rawAndProvider = _rawLayerCache.putIfAbsent(
        rawCacheKey,
        () {
          final provider = _createImageProviderFromKey(
            key,
            context,
            page,
            chapter: entry.chapter,
            preferRaw: true,
          );
          final raw = _canUseRawPageTexture(provider, key)
              ? RawPageImage(
                  provider: provider,
                  pageKey: key,
                  width: width,
                  height: height,
                  fit: BoxFit.contain,
                  placeholderAspectRatio: placeholderRatio,
                  widePageSplit: _widePageSplit,
                  onInit: (state) => rawImageStates.add(state),
                  onDispose: (state) => rawImageStates.remove(state),
                )
              : bitmap(preferRaw: true);
          return (widget: raw, provider: provider);
        },
      );
      final Widget raw = rawAndProvider.widget;
      if (!upscaler.isEnabled) return raw;

      final sharpStamp = upscaler.upgradeStampFor(diskKey, page);
      PageTextureSlot? textureSlot;
      if (_kUsePageTextures) {
        // Vertical scrolling only: the texture path needs a bounded width to
        // work out the page height from its aspect ratio.
        textureSlot = _textureSlotForKey(
          key,
          context,
          page,
          chapter: entry.chapter,
          provider: rawAndProvider.provider,
        );
      }
      final bands = textureSlot == null
          ? _enhancedBandsOf(key, page)
          : null;
      final _SharpLayerKind? kind = textureSlot != null
          ? _SharpLayerKind.texture
          : bands != null
          ? _SharpLayerKind.bands
          : sharpStamp != 0
          ? _SharpLayerKind.bitmap
          : null;
      // Even a page that has no enhanced copy yet keeps this shape. The raw
      // image therefore stays the same element when the enhanced copy lands,
      // instead of being torn down and resolved again (which is a blank frame
      // whenever the image cache no longer holds it).
      return _PageLayers(
        base: raw,
        sharpKind: kind,
        // A texture or band layer paints its pixels the moment it is built;
        // only the bitmap variant has to tell us when its decode finished.
        initiallyReady: kind != null && kind != _SharpLayerKind.bitmap,
        // Changes only when the enhanced copy itself changes. Re-using the
        // same value across rebuilds is what keeps the raw layer faded out.
        sharpIdentity: textureSlot?.textureId ?? sharpStamp,
        // A page that finishes while the view is moving must not start a
        // full-screen 120 ms opacity animation: that is a saveLayer plus a
        // compositing pass on every frame of the fling. Snap instead; the
        // fade is only worth it when the reader is still.
        snapWhen: _snapLayerReveal,
        sharpBuilder: (onReady) {
          switch (kind) {
            case _SharpLayerKind.texture:
              return PageTextureView(slot: textureSlot!);
            case _SharpLayerKind.bands:
              return BandedPage(
                data: bands!,
                width: width,
                height: height,
                fit: BoxFit.contain,
              );
            case _SharpLayerKind.bitmap:
              return bitmap(preferRaw: false, onImageReady: onReady);
            case null:
              return null;
          }
        },
      );
    }

    final pairKey = entry.pairImageKey;
    Widget content;
    if (pairKey == null) {
      final fallback = imageOf(entry.imageKey!, entry.page);
      content = _scaleSingleImage(_bandedRawFor(entry, fallback) ?? fallback);
    } else {
      // A merged spread: two pages inside the column this entry occupies. A
      // vertical strip has room beside each other; a horizontal one stacks them
      // instead, since its width is unbounded. The size slider scales the
      // spread around the column's centre: below 1 it shrinks with a margin on
      // both sides, above 1 it grows past the column and the outer edges are
      // clipped. UnconstrainedBox is what lets the spread exceed the column
      // while the entry still reports the scaled height to the scroll view.
      final merge = reader.doublePageMerge;
      final first = imageOf(entry.imageKey!, entry.page);
      final second = imageOf(pairKey, entry.pairPage);
      final left = merge.rightToLeft ? second : first;
      final right = merge.rightToLeft ? first : second;
      final vertical = reader.mode == ReaderMode.continuousTopToBottom;
      content = LayoutBuilder(
        builder: (context, constraints) {
          final factor = _mergeSpreadWidthFactor;
          if (vertical) {
            final width = constraints.maxWidth;
            return UnconstrainedBox(
              constrainedAxis: Axis.vertical,
              alignment: Alignment.center,
              clipBehavior: Clip.hardEdge,
              child: SizedBox(
                width: width * factor,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: left),
                    Expanded(child: right),
                  ],
                ),
              ),
            );
          }
          final height = constraints.maxHeight;
          return UnconstrainedBox(
            constrainedAxis: Axis.horizontal,
            alignment: Alignment.center,
            clipBehavior: Clip.hardEdge,
            child: SizedBox(
              height: height.isFinite ? height * factor : null,
              child: Column(
                children: [
                  Expanded(child: left),
                  Expanded(child: right),
                ],
              ),
            ),
          );
        },
      );
    }
    // The page background is painted once for the whole viewport (see
    // [_buildScrollView]); painting it per page added a full-screen opaque
    // layer for every visible entry. mihon-webdav records the same lesson
    // (ReaderPageImageView: a frame-level background layer left on every page
    // "会让条漫滚动掉帧" on high-DPI tablets because of the extra fill).
    return KeyedSubtree(
      key: _itemKeyFor(entry.chapter, entry.page),
      child: content,
    );
  }

  /// Applies the reader-wide "图片缩放" factor to a single (non-merged) page.
  /// 1 fills the column as before; below 1 the page shrinks with a margin on
  /// both sides; above 1 it grows past the column and the overhang is clipped.
  /// Whether an enhanced layer should replace its raw scan without the fade.
  bool _snapLayerReveal() {
    if (AcnetUpscaler.activelyScrolling) return true;
    if (!_scrollController.hasClients) return false;
    return _scrollController.position.isScrollingNotifier.value;
  }

  Widget _scaleSingleImage(Widget child) {
    final factor = _mergeSpreadWidthFactor;
    if ((factor - 1.0).abs() < 0.005) return child;
    final vertical = reader.mode == ReaderMode.continuousTopToBottom;
    return LayoutBuilder(
      builder: (context, constraints) {
        if (vertical) {
          final width = constraints.maxWidth;
          if (!width.isFinite || width <= 0) return child;
          return UnconstrainedBox(
            constrainedAxis: Axis.vertical,
            alignment: Alignment.center,
            clipBehavior: Clip.hardEdge,
            child: SizedBox(width: width * factor, child: child),
          );
        }
        final height = constraints.maxHeight;
        if (!height.isFinite || height <= 0) return child;
        return UnconstrainedBox(
          constrainedAxis: Axis.horizontal,
          alignment: Alignment.center,
          clipBehavior: Clip.hardEdge,
          child: SizedBox(height: height * factor, child: child),
        );
      },
    );
  }

  /// Builds the widget for a flat entry (image, chapter-join separator, or a
  /// non-seamless single page).
  Widget _buildEntry(_ContinuousReaderEntry entry) {
    // PerfProbe counters: the slow-frame line reports these as `entry=N`,
    // which is what says whether a 13 ms build was one page or five.
    PerfProbe.hit('entry');
    if (entry.isSeparator) {
      if (seamlessChapterReading &&
          entry.hasNext &&
          entry.nextChapter != null) {
        Future.microtask(
          () => _ensureContinuousChapterLoaded(entry.nextChapter!),
        );
      }
      return _buildChapterJoinPage(context, entry);
    }
    Widget child = _buildImageEntry(entry);
    // 相邻图片之间的可选间隙(issue #117-3)。沿主轴在图片后加内边距，间隙区域
    // 由外层 ColoredBox 背景色填充。仅图片条目加，衔接页不受影响。
    final rawSpacing =
        (appdata.settings.getReaderSetting(
                  reader.cid,
                  reader.type.sourceKey,
                  'readerPageSpacing',
                )
                as num?)
            ?.toDouble() ??
        0.0;
    // Snapped for the same reason the row height is: the gap accumulates into
    // the origin of every page below it, so a fractional one puts the whole
    // strip on a phase that the scroll offset alone cannot be aligned to.
    final spacing = ComicImage.snapToPhysicalPixels(
      rawSpacing,
      MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0,
    );
    if (spacing > 0) {
      child = reader.mode == ReaderMode.continuousTopToBottom
          ? child.paddingBottom(spacing)
          : child.paddingRight(spacing);
    }
    return child;
  }

  ScrollPhysics get _physics {
    if (isCTRLPressed || _isMouseScrolling || disableScroll) {
      return const NeverScrollableScrollPhysics();
    }
    return _SnapStopScrollPhysics(
      parent: isZoomedIn
          ? const ClampingScrollPhysics()
          : const BouncingScrollPhysics(),
    );
  }

  ScrollBehavior get _scrollBehavior => const MaterialScrollBehavior().copyWith(
    scrollbars: false,
    dragDevices: _kTouchLikeDeviceTypes,
  );

  Axis get _axis => reader.mode == ReaderMode.continuousTopToBottom
      ? Axis.vertical
      : Axis.horizontal;

  /// Entry index for a child key, or null when the child is no longer in
  /// [_entries].
  ///
  bool get _reverse => reader.mode == ReaderMode.continuousRightToLeft;

  /// How many viewports of children the sliver may build/decode ahead.
  ///
  /// The user's preload setting still controls the network window. This cap
  /// only limits how many pages enter the widget tree at once, which is the
  /// part that shows up as build/lateUi stalls. A very tall strip page already
  /// occupies several viewports by itself; pulling four more screens into the
  /// tree cannot make that page arrive sooner, it only multiplies layout work.
  double _effectiveBuildScreens(double requested) {
    if (_isCloudLibraryReader) return math.min(requested, 2.0);
    final index = _lastResolvedIndex ?? _anchorIndex;
    if (index < 0 || index >= _entries.length) return requested;
    final key = _entries[index].imageKey;
    if (key == null) return requested;
    final size = ComicImage.knownPageSize(key);
    if (size == null || size.width <= 0) return requested;
    final aspect = size.height / size.width;
    // Capped at three screens, not the user's full preload window.
    //
    // `preloadImageCount` defaults to 4, so the build window was 4 screens =
    // ~4.6 pages of this book. `SliverList` lays out every child inside
    // `cacheExtent` in one pass, so a page entering that window arrives
    // together with the ones already there — measured `build=13 ms` against a
    // 6.9 ms budget, i.e. two dropped frames, on pages 116 / 118 / 121 / 124.
    // That is the "one step per page" the reader feels while scrolling.
    //
    // This cap only bounds the *widget tree*. Network prefetch and texture
    // preparation are driven separately by `_cacheAround`, so a page's content
    // is still ready before the sliver builds it.
    if (aspect >= 3) return math.min(requested, 2.0);
    if (aspect >= 2) return math.min(requested, 2.5);
    return math.min(requested, 3.0);
  }

  /// Center-keyed scroll view used by both seamless and single-chapter modes.
  ///
  /// The pivot entry ([_anchorIndex]) carries [_centerKey]. Entries *before*
  /// the pivot live in the first sliver, which (being before center) is laid
  /// out toward the leading edge; entries from the pivot onward live in the
  /// second sliver after the center. Two payoffs:
  ///  - Opening at a restored page lands exactly on it (the pivot sits at
  ///    offset 0) regardless of the variable image heights above it.
  ///  - Prepending an earlier chapter only grows the first sliver away from the
  ///    pivot, so the content the user is looking at stays pinned — no jump.
  Widget _buildScrollView({Size? viewport}) {
    final before = _anchorIndex; // entries strictly before the pivot
    final afterCount = _entries.length - _anchorIndex; // pivot + following
    // 连续滚动模式的卡顿主因：cacheExtent 决定 SliverList 在视口外提前多远
    // 构建并解码 item。原值仅 1.5 个视口，而漫画竖图常达 1~3 屏高，往往连下一
    // 张完整图都覆盖不到 —— 该图滚入视口时才在主 isolate 即时解码大图，导致掉帧
    // (issue #32 上下滚动卡顿)。按用户的预加载页数放大提前量(默认4→4屏)，
    // 并设 2 屏下限，使后续若干长图在进入视口前已解码就绪。continuous 模式
    // enableResize=true 已降采样，单张解码成本可控，放大提前量代价主要是内存，
    // 由 imageCache 的 LRU(按可用RAM 100~500MB)约束。
    final axisExtent = viewport == null
        ? (_axis == Axis.vertical ? reader.size.height : reader.size.width)
        : (_axis == Axis.vertical ? viewport.height : viewport.width);
    // mihon-webdav's webtoon viewer binds about two screens of extra layout
    // space (its RecyclerView cache holds three holders), but a comic page is
    // often 1.4 screens tall, so two screens barely covers the page about to
    // enter. At a fast drag the next page then starts decoding on the frame it
    // becomes visible. Keep the user's full preload window (default four
    // screens) so the page after next is already decoded before it arrives.
    final requestedScreens = preCacheCount.clamp(2, 6).toDouble();
    final cacheExtent = axisExtent * _effectiveBuildScreens(requestedScreens);
    // Page background painted once for the viewport instead of once per page:
    // see the note in [_buildImageEntry].
    return ColoredBox(
      color: reader.readerBackgroundColor,
      child: _layoutProbe(
        CustomScrollView(
        controller: _scrollController,
        // Left uncut so [_SmoothScrollShift] can translate the strip by a few
        // pixels without exposing the background. The clip still happens, one
        // layer up, at the viewport's own bounds — what is outside the viewport
        // is already inside `cacheExtent` and painted anyway, so not cutting
        // here costs nothing and buys the translation below.
        clipBehavior: Clip.none,
        center: _centerKey,
        scrollDirection: _axis,
        reverse: _reverse,
        physics: _physics,
        scrollBehavior: _scrollBehavior,
        anchor: 0.0,
        scrollCacheExtent: ScrollCacheExtent.pixels(cacheExtent),
        slivers: [
          // Leading sliver: entries before the pivot, in reverse so element 0 of
          // the builder is the entry immediately above the pivot.
          SliverList(
            key: ValueKey('lead$_pivotGeneration'),
            delegate: SliverChildBuilderDelegate(
              (context, i) => _buildEntry(_entries[before - 1 - i]),
              childCount: before,
              // No `findChildIndexCallback` here, deliberately.
              //
              // Every page is keyed by a `GlobalKey` — the reader needs
              // `currentContext` to measure and to reveal a page — and Flutter
              // documents exactly one way to combine that with a `SliverList`:
              // key the child, let `updateChildren` match it globally, and do
              // *not* hand the sliver an index lookup. With both, a pivot change
              // makes the sliver move an element to the index the callback
              // returns while `GlobalKey` independently reparents its render
              // object; `RenderSliverMultiBoxAdaptor`'s `firstChild` chain is
              // not part of that move, so `paint` walks a child whose
              // `_childScrollOffset` no longer exists and throws out of
              // `childMainAxisPosition`.
              //
              // Measured on device (2026-11-24 16:18:35-16:19:06): 4406
              // exceptions in 31 s, 142/s — every frame of that window. A
              // throwing `paint` aborts `drawFrame`, so the screen keeps the
              // previous picture and the next good frame snaps back: the
              // "jumps up and comes straight back" report, plus the stall the
              // finger feels on the same frame.
              addAutomaticKeepAlives: false,
              addSemanticIndexes: false,
              // One RepaintBoundary per page (see
              // [_usePerPageRepaintBoundaries]).
              addRepaintBoundaries: _usePerPageRepaintBoundaries,
            ),
          ),
          // Trailing sliver (the center): pivot entry and everything after it.
          SliverList(
            key: _centerKey,
            delegate: SliverChildBuilderDelegate(
              (context, i) => _buildEntry(_entries[before + i]),
              childCount: afterCount,
              // See the note on the leading sliver: `GlobalKey` and
              // `findChildIndexCallback` must not both be in play.
              addAutomaticKeepAlives: false,
              addSemanticIndexes: false,
              // See the note on the leading sliver: one paint layer for the
              // whole viewport instead of one cached picture per page.
              addRepaintBoundaries: _usePerPageRepaintBoundaries,
            ),
          ),
        ],
        ),
      ),
    );
  }

  /// Only installed for `phase=on`: an extra render box around the viewport is
  /// harmless but pointless in a shipping build.
  Widget _layoutProbe(Widget child) =>
      ReaderJitterProbe.flag('phase', fallback: false)
          ? PerfLayoutProbe(child: child)
          : child;

  @override
  Widget build(BuildContext context) =>
      PerfProbe.sync('cmBuild', () => _build(context));

  /// Timed as a whole by [build].
  ///
  /// The slow-frame lines carry `build=10..12` on frames with `entry=1`, i.e.
  /// one page built and far more time than that page costs (`imgBody` never
  /// crossed 4 ms). `cmBuild` settles where the rest goes: if it stays small
  /// while the frame reports 12 ms, the cost is not in the widget phase at all,
  /// and the next suspects are sliver layout, layer commit and semantics —
  /// not the page widget, which three earlier releases went after.
  Widget _build(BuildContext context) {
    // Reuse the scroll view across rebuilds.
    //
    // `_buildScrollView` returns a `CustomScrollView` that only depends on the
    // pivot generation, the entry list and the user's window settings. A
    // rebuild caused by a page landing re-created it with everything else
    // unchanged, and since the instance differed by identity Flutter walked
    // the whole sliver, every built row and every `LayoutBuilder` inside them
    // — the 10~16 ms `build` frames that survive even after the per-entry work
    // was memoized. Handing back the same instance lets the element short-
    // circuit the subtree entirely.
    final media = MediaQuery.sizeOf(context);
    final viewKey =
        '${_pivotGeneration}_${_entries.length}_${_anchorIndex}_'
        '${reader.mode.key}_${media.width}x${media.height}_'
        '${_effectiveBuildScreens(preCacheCount.clamp(2, 6).toDouble()).toStringAsFixed(2)}';
    if (_scrollViewCache == null || _scrollViewKey != viewKey) {
      _scrollViewKey = viewKey;
      _scrollViewCache = _buildScrollView(viewport: media);
    }
    Widget widget = _scrollViewCache!;

    widget = Stack(
      children: [
        Positioned.fill(child: buildBackground(context)),
        Positioned.fill(child: widget),
      ],
    );

    // Pointer handling wraps PhotoView instead of living inside its child:
    // capping the image width letterboxes that child, and handlers confined to
    // it leave the margins dead to the wheel and trackpad.
    Widget buildPointerLayer(Widget child) => Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (event) {
        if (AcnetUpscaler.instance.isEnabled) {
          AcnetUpscaler.noteScrollDragging(true);
          AcnetUpscaler.notifyScrollActivity();
        }
        _increaseFingers();
        if (fingers > 1 && !disableScroll) {
          setState(() {
            disableScroll = true;
          });
        }
        // Don't leave the chapter from under a finger; releasing re-decides.
        _autoScrollEndTimer?.cancel();
        _autoScrollEndTimer = null;
        _futurePosition = null;
        if (_isMouseScrolling) {
          setState(() {
            _isMouseScrolling = false;
          });
        }
      },
      onPointerUp: (event) {
        AcnetUpscaler.noteScrollDragging(false);
        _decreaseFingers();
        if (fingers <= 1 && disableScroll) {
          setState(() {
            disableScroll = false;
          });
        }
        if (fingers == 0 && reader.autoScrollRunning) {
          _scheduleAutoScrollResume();
        }
        if (!seamlessChapterReading && fingers == 0) {
          if (jumpToPrevChapter) {
            context.readerScaffold.setFloatingButton(0);
            reader.toPrevChapter(toLastPage: true);
          } else if (jumpToNextChapter) {
            context.readerScaffold.setFloatingButton(0);
            reader.toNextChapter();
          }
        }
      },
      onPointerCancel: (event) {
        AcnetUpscaler.noteScrollDragging(false);
        _decreaseFingers();
        if (fingers <= 1 && disableScroll) {
          setState(() {
            disableScroll = false;
          });
        }
        if (fingers == 0 && reader.autoScrollRunning) {
          _scheduleAutoScrollResume();
        }
      },
      onPointerPanZoomUpdate: (event) {
        if (event.scale == 1.0) {
          _cancelProgrammaticPageTurn();
          smoothTo(0 - event.panDelta.dy);
        }
      },
      onPointerMove: (event) {
        // The scroll listener already pauses inference and refreshes its idle
        // timer; repeating it for every raw touch sample is pure overhead at
        // the panel's ~286 move events per second.
        Offset value = event.delta;
        if (photoViewController.scale == 1 || fingers != 1) {
          return;
        }
        Offset offset;
        var sp = scrollController.position;
        if (sp.pixels <= sp.minScrollExtent ||
            sp.pixels >= sp.maxScrollExtent) {
          offset = Offset(value.dx, value.dy);
        } else {
          if (reader.mode == ReaderMode.continuousTopToBottom) {
            offset = Offset(value.dx, 0);
          } else {
            offset = Offset(0, value.dy);
          }
        }
        if (isLongPressing) {
          offset += value;
        }
        photoViewController.updateMultiple(
          position: photoViewController.position + offset,
        );
      },
      onPointerSignal: onPointerSignal,
      child: child,
    );

    widget = NotificationListener<ScrollMetricsNotification>(
      onNotification: (notification) {
        if (notification.depth == 0 && !_repivoting) {
          _schedulePositionResolve();
        }
        return false;
      },
      child: widget,
    );
    widget = NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (notification is ScrollStartNotification ||
            notification is ScrollUpdateNotification ||
            notification is OverscrollNotification) {
          if (AcnetUpscaler.instance.isEnabled) {
            AcnetUpscaler.notifyScrollActivity();
          }
        }
        if (_repivoting) return true;
        if (notification is ScrollStartNotification) {
          // A tap during auto scroll should open the menu, not just stop a
          // fling the way it does after a swipe.
          if (_autoScrollActivity == null) delayedSetIsScrolling(true);
          if (notification.dragDetails != null) {
            _cancelProgrammaticPageTurn();
          }
        } else if (notification is ScrollEndNotification) {
          AcnetUpscaler.noteScrollDragging(false);
          AcnetUpscaler.noteScrollVelocity(0);
          _lastScrollPixels = null;
          _lastScrollAtUs = null;
          delayedSetIsScrolling(false);
          _scheduleTextureWarmup();
          ReaderJitterProbe.instance.flush('scroll-end');
          if (reader.autoScrollRunning) _scheduleAutoScrollResume();
        }

        var scale = photoViewController.scale ?? 1.0;

        if (!seamlessChapterReading &&
            notification is ScrollUpdateNotification &&
            (scale - 1).abs() < 0.05) {
          if (!scrollController.hasClients) return false;
          if (scrollController.position.pixels <=
                  scrollController.position.minScrollExtent &&
              !reader.isFirstChapterOfGroup) {
            if (!prepareToPrevChapter) {
              jumpToPrevChapter = false;
              jumpToNextChapter = false;
              context.readerScaffold.setFloatingButton(-1);
              setState(() {
                prepareToPrevChapter = true;
              });
            }
          } else if (scrollController.position.pixels >=
                  scrollController.position.maxScrollExtent &&
              !reader.isLastChapterOfGroup) {
            if (!prepareToNextChapter) {
              jumpToPrevChapter = false;
              jumpToNextChapter = false;
              context.readerScaffold.setFloatingButton(1);
              setState(() {
                prepareToNextChapter = true;
              });
            }
          } else {
            context.readerScaffold.setFloatingButton(0);
            if (prepareToPrevChapter || prepareToNextChapter) {
              jumpToPrevChapter = false;
              jumpToNextChapter = false;
              setState(() {
                prepareToPrevChapter = false;
                prepareToNextChapter = false;
              });
            }
          }
        }

        return true;
      },
      child: widget,
    );
    final viewportSize = MediaQuery.sizeOf(context);
    // Pages span the whole viewport: the old "limit image width" cap narrowed
    // wide pages to a fraction of the screen height, which also defeated any
    // zoom-in from the reader's image scale setting.
    var width = viewportSize.width;
    var height = viewportSize.height;
    _crossExtent = _axis == Axis.vertical ? width : height;
    _devicePixelRatio = MediaQuery.devicePixelRatioOf(context);

    Widget painted = buildPointerLayer(
      // Tell photo_view that the scrollable inside it owns one-finger drags.
      // Without this scope its ScaleGestureRecognizer competes with the
      // scroll view's drag recognizer for every pan; at scale 1 it can delay or
      // interrupt scrolling, which reads as images not following the finger
      // smoothly. The scope accepts pinch/pan only when the content actually
      // needs it (zoom or a zoomed-in pan at the edge).
      PhotoViewGestureDetectorScope(
        axis: _axis,
        child: _photoViewHost(widget, width, height),
      ),
    );
    // TEMPORARY probe host: the pixel probe needs a repaint boundary whose
    // layer it can rasterise every frame (see [ReaderJitterProbe.samplePixels]).
    // It sits above the scroll view but below the pointer layer's own logic, so
    // adding it changes nothing about what is painted.
    if (ReaderJitterProbe.enabled &&
        (ReaderJitterProbe.flag('pixel', fallback: false) ||
            ReaderJitterProbe.flag('content', fallback: false))) {
      painted = ProbeRepaintBoundary(
        key: ReaderJitterProbe.boundaryKey,
        child: painted,
      );
    }
    return painted;
  }

  /// Wraps the strip in PhotoView, or not.
  ///
  /// PhotoView draws its child through a `Transform` anchored at
  /// `Alignment.center`. Its `basePosition` is `Alignment.center`, and the
  /// delegate turns that into `halfWidth` / `halfHeight` offsets — which are
  /// fractional whenever the viewport is an odd number of logical pixels. A
  /// `Transform` whose translation is not on a whole physical pixel resamples
  /// everything below it, and that resampling happens *after* the pixel snapping
  /// in [_PixelSnappedScrollPosition], so it can put the fractional phase back.
  ///
  /// At 100% zoom PhotoView has nothing to do — the scroll view owns the
  /// movement and its own inertia is already suppressed — so `zoom=off` drops
  /// it entirely and the strip is painted straight. That is the A/B for whether
  /// this layer is involved.
  Widget _photoViewHost(Widget child, double width, double height) {
    final host = SizedBox(
      width: width,
      height: height,
      child: _SmoothScrollShift(
        controller: _scrollController,
        axis: _axis,
        child: child,
      ),
    );
    if (!ReaderJitterProbe.flag('zoom', fallback: true)) {
      return ColoredBox(color: reader.readerBackgroundColor, child: host);
    }
    return PhotoView.customChild(
      backgroundDecoration: BoxDecoration(color: reader.readerBackgroundColor),
      childSize: Size(width, height),
      minScale: 1.0,
      maxScale: 2.5,
      strictScale: true,
      controller: photoViewController,
      onScaleUpdate: onScaleUpdate,
      // Swallow PhotoView's own end-of-gesture inertia.
      //
      // At the default scale the scroll view is what moves, and it has
      // already applied the finger travel. PhotoView's `onScaleEnd` then
      // adds its image-viewer inertia — `position + direction * 200` played
      // as a 0.4 fling whenever the release speed is over 400 px/s, which
      // any ordinary drag is. The result is a whole-screen shift on release
      // that the scroll view then has to catch up with: the picture is
      // pulled one way and snaps back, several times a page, in every
      // scroll direction and in both the vertical and horizontal readers.
      // Returning true means "handled", which is PhotoView's documented
      // way to skip that block.
      onScaleEnd: (context, details, value) {
        // Only suppress it while the reader is not zoomed: once the user
        // has zoomed in, the pan inertia is the useful behaviour.
        final scale = value.scale ?? 1.0;
        return (scale - 1.0).abs() < 0.01;
      },
      child: host,
    );
  }

  Widget buildBackground(BuildContext context) {
    return Column(
      children: [
        SizedBox(height: context.padding.top + 16),
        if (prepareToPrevChapter)
          _SwipeChangeChapterProgress(
            controller: scrollController,
            isPrev: true,
          ),
        const Spacer(),
        if (prepareToNextChapter)
          _SwipeChangeChapterProgress(
            controller: scrollController,
            isPrev: false,
          ),
        SizedBox(height: 36),
      ],
    );
  }

  /// Resolves the scroll-offset delta needed to bring (chapter,page)'s leading
  /// edge to the viewport's leading edge, or null if that item isn't currently
  /// laid out. The returned value is added to the current pixels.
  double? _offsetDeltaToEntry(int chapter, int page) {
    if (!_scrollController.hasClients) return null;
    final key = _itemKeys['$chapter:$page'];
    final ctx = key?.currentContext;
    final selfBox = context.findRenderObject();
    if (ctx == null || selfBox is! RenderBox) return null;
    final itemBox = ctx.findRenderObject();
    if (itemBox is! RenderBox || !itemBox.attached) return null;
    final vertical = reader.mode == ReaderMode.continuousTopToBottom;
    final viewportLeading = selfBox.localToGlobal(Offset.zero);
    final itemLeading = itemBox.localToGlobal(Offset.zero);
    return vertical
        ? itemLeading.dy - viewportLeading.dy
        : _reverse
        ? viewportLeading.dx +
              selfBox.size.width -
              itemLeading.dx -
              itemBox.size.width
        : itemLeading.dx - viewportLeading.dx;
  }

  /// Scrolls (animated or instant) so that (chapter,page) sits at the leading
  /// edge.
  ///
  /// Explicit jumps (no [maxStepExtent]) re-pivot the scroll view onto the
  /// target instead of scrolling to it — see [_repivot]. Scrolling can only be
  /// exact for the pivot itself: the extent of every entry between the pivot
  /// and the target is baked into the target's offset, and until an image has
  /// loaded its entry is a fixed placeholder, so those offsets are wrong by
  /// pages and keep shifting as the images arrive.
  ///
  /// Tap-to-turn keeps the scrolling path: its target is the adjacent entry,
  /// laid out or at most a couple of viewports away, and rapid taps are meant
  /// to advance gradually rather than teleport. For an off-screen target we
  /// iterate: estimate a scroll offset from the index distance to a laid-out
  /// reference item, jump, let the frame lay out, then read the real delta
  /// and correct.
  Future<void> _goToEntry(
    int chapter,
    int page, {
    required bool animate,
    bool center = false,
    bool lowerHalf = false,
    bool Function()? isCurrent,
    double? maxStepExtent,
  }) async {
    bool isStale() => isCurrent != null && !isCurrent();
    if (isStale()) return;

    if (maxStepExtent == null) {
      if (_indexOfEntry(chapter, page) != _anchorIndex) {
        _repivot(chapter, page);
        return;
      }
      // The pivot is the one entry whose offset is exact by construction.
      await _applyScroll(
        _landingOffset(chapter, page, center, lowerHalf),
        animate: animate,
      );
      return;
    }

    if (!_scrollController.hasClients) return;

    // Fast path: target already laid out — one precise move.
    final delta = _offsetDeltaToEntry(chapter, page);
    if (delta != null) {
      await _applyScroll(
        _scrollController.position.pixels +
            delta +
            _landingOffset(chapter, page, center, lowerHalf),
        animate: animate,
      );
      return;
    }

    // Iterative approach for off-screen targets.
    final targetIdx = _indexOfEntry(chapter, page);
    final currentIdx = _indexOfEntry(reader.chapter, reader.page);
    final maxAttempts = math.min(
      32,
      math.max(6, (targetIdx - currentIdx).abs() * 2),
    );
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      if (!_scrollController.hasClients || !mounted || isStale()) return;
      final pos = _scrollController.position;

      // Find any currently laid-out image entry to use as a reference point.
      final ref = _firstLaidOutEntry();
      if (ref == null) {
        // Nothing measurable yet: step toward the target so an unresolved
        // middle target cannot be mistaken for the scroll tail.
        await _applyScroll(
          pos.pixels +
              (targetIdx < currentIdx ? -maxStepExtent : maxStepExtent),
          animate: false,
        );
        await WidgetsBinding.instance.endOfFrame;
        if (isStale()) return;
        continue;
      }

      final refDelta = _offsetDeltaToEntry(ref.chapter, ref.page) ?? 0;
      final refIdx = _indexOfEntry(ref.chapter, ref.page);
      if (refIdx == targetIdx) {
        await _applyScroll(
          pos.pixels +
              refDelta +
              _landingOffset(chapter, page, center, lowerHalf),
          animate: animate,
        );
        return;
      }
      // Estimate per-entry extent from the reference item's own size.
      final unit = _entryExtent(ref) ?? (reader.size.height);
      final estimate = estimateContinuousTurnOffset(
        currentPixels: pos.pixels,
        referenceDelta: refDelta,
        targetIndex: targetIdx,
        referenceIndex: refIdx,
        itemExtent: unit,
        minScrollExtent: pos.minScrollExtent,
        maxScrollExtent: pos.maxScrollExtent,
        maxStepExtent: maxStepExtent,
      );
      await _applyScroll(estimate, animate: false);
      await WidgetsBinding.instance.endOfFrame;
      if (isStale()) return;

      // Did the target come into layout? If so, finish precisely.
      final d = _offsetDeltaToEntry(chapter, page);
      if (d != null) {
        await _applyScroll(
          _scrollController.position.pixels +
              d +
              _landingOffset(chapter, page, center, lowerHalf),
          animate: animate,
        );
        return;
      }
    }
  }

  /// Makes (chapter, page) the pivot and shows it at the leading edge.
  ///
  /// The pivot is laid out at scroll offset 0 and entries before it grow into
  /// negative offsets, so no image loading anywhere can move it — the same
  /// guarantee that makes opening the reader on a restored page exact. Both
  /// slivers are re-keyed so their children are rebuilt for the new index
  /// mapping; the per-entry GlobalKeys carry the already-decoded images over.
  void _repivot(int chapter, int page) {
    if (!mounted || _entries.isEmpty) return;
    // _indexOfEntry falls back to the chapter's first image; anchor on what
    // it resolved to, so later _rebuildEntries calls agree with it.
    final index = _indexOfEntry(chapter, page);
    final entry = _entries[index];
    if (entry.isImage) {
      chapter = entry.chapter;
      page = entry.page;
    }
    _cancelProgrammaticPageTurn();
    if (prepareToPrevChapter || prepareToNextChapter) {
      prepareToPrevChapter = false;
      prepareToNextChapter = false;
      jumpToPrevChapter = false;
      jumpToNextChapter = false;
      context.readerScaffold.setFloatingButton(0);
    }
    setState(() {
      _anchorChapter = chapter;
      _anchorPage = page;
      _anchorIndex = index;
      _pivotGeneration++;
      _centerKey = GlobalKey();
    });
    // The offset may already be 0, in which case jumpTo stays silent and the
    // scroll listener would never re-read the page under the new layout.
    _schedulePositionResolve();
    if (!_scrollController.hasClients) return;
    _repivoting = true;
    try {
      _scrollController.jumpTo(0);
    } finally {
      _repivoting = false;
    }
  }

  /// Where the viewport's leading edge comes to rest relative to the target
  /// page's: half way down for the [lowerHalf] of a page turned by halves, and
  /// with [center] on, above it so a page — or the half of one — shorter than
  /// the viewport sits vertically centered. Taller pages stay pinned to the top
  /// so their top isn't clipped (issue #117-2).
  double _landingOffset(int chapter, int page, bool center, bool lowerHalf) {
    if ((!center && !lowerHalf) ||
        reader.mode != ReaderMode.continuousTopToBottom) {
      return 0;
    }
    final ctx = _itemKeys['$chapter:$page']?.currentContext;
    final box = ctx?.findRenderObject();
    if (box is! RenderBox || !box.attached) return 0;
    final halves = _turnsByHalves(ctx!, box);
    final stopExtent = halves ? box.size.height / 2 : box.size.height;
    var offset = halves && lowerHalf ? stopExtent : 0.0;
    final viewExtent = reader.size.height;
    if (center && stopExtent < viewExtent) {
      offset -= (viewExtent - stopExtent) / 2;
    }
    return offset;
  }

  /// Whether a page turn stops on each half of this page: it is shown split
  /// and too tall for one screen, so a turn to the next page would skip the
  /// part of its lower half that never came into view.
  bool _turnsByHalves(BuildContext pageContext, RenderBox box) {
    if (box.size.height <= reader.size.height) return false;
    var split = false;
    void visit(Element element) {
      if (element is StatefulElement && element.state is _ComicImageState) {
        split = (element.state as _ComicImageState).isShownSplit;
        return;
      }
      element.visitChildren(visit);
    }

    (pageContext as Element).visitChildren(visit);
    return split;
  }

  bool _entryTurnsByHalves(_ContinuousReaderEntry entry) {
    if (!entry.isImage || _widePageSplit == WidePageSplit.off) return false;
    final ctx = _itemKeys['${entry.chapter}:${entry.page}']?.currentContext;
    final box = ctx?.findRenderObject();
    if (box is! RenderBox || !box.attached) return false;
    return _turnsByHalves(ctx!, box);
  }

  bool _isOnLowerHalf(_ContinuousReaderEntry entry) {
    final ctx = _itemKeys['${entry.chapter}:${entry.page}']?.currentContext;
    final box = ctx?.findRenderObject();
    final start = _offsetDeltaToEntry(entry.chapter, entry.page);
    if (box is! RenderBox || start == null) return false;
    final viewExtent = reader.size.height;
    return isReadingLowerHalf(
      pageStart: start,
      pageExtent: box.size.height,
      viewExtent: viewExtent,
      readingLine: _readingLine(viewExtent),
    );
  }

  /// Continuous-mode page turn: move to the adjacent *image* entry in the flat
  /// [_entries] list, skipping chapter-join separators and crossing chapter
  /// boundaries (seamless). Scrolling — never a page-number rebuild — so it
  /// neither reloads the chapter (issue #117-4) nor stalls on a join page
  /// (issue #117-5). Returns false at a hard boundary (no adjacent image) so
  /// the caller falls back to chapter navigation.
  @override
  bool turnPage(bool forward) {
    if (_entries.isEmpty) return false;
    final intended = _pageTurnCoordinator.intendedTarget;
    final curIdx = intended == null
        ? _indexOfEntry(reader.chapter, reader.page)
        : _indexOfEntry(intended.entry.chapter, intended.entry.page);
    final current = intended?.entry ?? _entries[curIdx];
    final fromComments = intended == null && _readingComments;
    if (fromComments && !forward && current.isImage) {
      // Back from the chapter comments shows the chapter's last page.
      _requestTurn((entry: current, lowerHalf: true));
      return true;
    }
    // A split page taller than the screen takes two turns, one per half.
    if (!fromComments && _entryTurnsByHalves(current)) {
      final onLower = intended?.lowerHalf ?? _isOnLowerHalf(current);
      if (forward != onLower) {
        _requestTurn((entry: current, lowerHalf: forward));
        return true;
      }
    }
    final step = forward ? 1 : -1;
    for (var i = curIdx + step; i >= 0 && i < _entries.length; i += step) {
      final entry = _entries[i];
      if (!entry.isImage) continue;
      // Turning back lands on the previous page's last half.
      _requestTurn((entry: entry, lowerHalf: !forward));
      return true;
    }
    if (seamlessChapterReading) {
      final chapterImages = _continuousChapterImages[current.chapter];
      final atBoundary =
          current.isImage &&
          chapterImages != null &&
          (forward ? current.page >= chapterImages.length : current.page <= 1);
      final adjacentChapter = reader.visibleChapterFrom(
        current.chapter,
        forward ? 1 : -1,
      );
      if (atBoundary && adjacentChapter != null) {
        _requestBoundaryTurn(adjacentChapter, forward: forward);
        return true;
      }
    }
    // No adjacent image in the loaded window — let the caller try chapter nav.
    return false;
  }

  void _requestTurn(_TurnStop stop) {
    if (_boundaryTurnChapter != null) {
      _turnInteractionGeneration++;
      _boundaryTurnChapter = null;
    }
    _futurePosition = null;
    unawaited(_pageTurnCoordinator.request(stop));
  }

  Future<void> _prepareTurnTarget(
    _TurnStop stop,
    bool Function() isCurrent,
  ) async {
    final entry = stop.entry;
    if (!mounted || !entry.isImage) return;
    try {
      await _precacheImageEntry(entry, context);
    } catch (_) {
      // Keep the normal image error UI reachable when warm-up fails.
    }
  }

  Future<void> _navigateTurnTarget(_TurnStop stop, bool Function() isCurrent) {
    final entry = stop.entry;
    if (!mounted || !entry.isImage || !isCurrent()) return Future.value();
    final center =
        appdata.settings.getReaderSetting(
          reader.cid,
          reader.type.sourceKey,
          'readerCenterPageOnTurn',
        ) ==
        true;
    final animate = reader.enablePageAnimation(reader.cid, reader.type);
    _futurePosition = null;
    return _goToEntry(
      entry.chapter,
      entry.page,
      animate: animate,
      center: center,
      lowerHalf: stop.lowerHalf,
      isCurrent: isCurrent,
      maxStepExtent:
          (reader.mode == ReaderMode.continuousTopToBottom
              ? reader.size.height
              : reader.size.width) *
          2,
    );
  }

  void _requestBoundaryTurn(int chapter, {required bool forward}) {
    if (_boundaryTurnChapter != null) return;
    _boundaryTurnChapter = chapter;
    final generation = _turnInteractionGeneration;
    unawaited(
      _ensureContinuousChapterLoaded(chapter)
          .then((_) {
            if (!mounted ||
                generation != _turnInteractionGeneration ||
                _boundaryTurnChapter != chapter) {
              return;
            }
            final images = _continuousChapterImages[chapter];
            if (images == null || images.isEmpty) return;
            final targetPage = forward ? 1 : images.length;
            final targets = _entries.where(
              (entry) =>
                  entry.isImage &&
                  entry.chapter == chapter &&
                  entry.page == targetPage,
            );
            if (targets.isEmpty) return;
            final stop = (entry: targets.first, lowerHalf: !forward);
            unawaited(_pageTurnCoordinator.request(stop));
          })
          .whenComplete(() {
            if (_boundaryTurnChapter == chapter) {
              _boundaryTurnChapter = null;
            }
          }),
    );
  }

  @override
  bool jumpToChapter(int chapter, {bool toLastPage = false}) {
    // Non-seamless is keyed by chapter and remounts via the caller's rebuild.
    if (!seamlessChapterReading) return false;
    // Scrollable only if the chapter is already loaded; else fall back to a
    // remount+reload (return false) since scrolling can't reach an unloaded one.
    final images = _continuousChapterImages[chapter];
    if (images == null || images.isEmpty) return false;
    final targetPage = toLastPage ? images.length : 1;
    reader.chapter = chapter;
    reader.images = images;
    reader.page = targetPage;
    context.readerScaffold.update();
    final animate = reader.enablePageAnimation(reader.cid, reader.type);
    _futurePosition = null;
    _goToEntry(chapter, targetPage, animate: animate);
    return true;
  }

  /// Scroll-axis extent of a laid-out entry, or null if not laid out.
  double? _entryExtent(_ContinuousReaderEntry entry) {
    final ctx = _itemKeys['${entry.chapter}:${entry.page}']?.currentContext;
    final box = ctx?.findRenderObject();
    if (box is! RenderBox || !box.attached) return null;
    return reader.mode == ReaderMode.continuousTopToBottom
        ? box.size.height
        : box.size.width;
  }

  /// The first image entry that currently has an attached render box.
  _ContinuousReaderEntry? _firstLaidOutEntry() {
    for (final entry in _entries) {
      if (!entry.isImage) continue;
      final ctx = _itemKeys['${entry.chapter}:${entry.page}']?.currentContext;
      final box = ctx?.findRenderObject();
      if (box is RenderBox && box.attached) return entry;
    }
    return null;
  }

  /// The last image entry that currently has an attached render box — the
  /// trailing edge of laid-out content. Used to resolve the reading position
  /// when scrolled to the very bottom, where a short final image sits below the
  /// viewport's leading edge and the straddle search misses it (issue #115).
  _ContinuousReaderEntry? _lastLaidOutImageEntry() {
    for (var i = _entries.length - 1; i >= 0; i--) {
      final entry = _entries[i];
      if (!entry.isImage) continue;
      final ctx = _itemKeys['${entry.chapter}:${entry.page}']?.currentContext;
      final box = ctx?.findRenderObject();
      if (box is RenderBox && box.attached) return entry;
    }
    return null;
  }

  Future<void> _applyScroll(double offset, {required bool animate}) async {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    final target = offset.clamp(pos.minScrollExtent, pos.maxScrollExtent);
    if (animate) {
      await _scrollController.animateTo(
        target,
        duration: const Duration(milliseconds: 200),
        curve: Curves.ease,
      );
    } else {
      _scrollController.jumpTo(target);
    }
  }

  @override
  Future<void> animateToPage(int page) {
    return _goToEntry(reader.chapter, page, animate: true);
  }

  @override
  void handleDoubleTap(Offset location) {
    if (reader.effectiveSetting('quickCollectImage') == 'DoubleTap') {
      context.readerScaffold.addImageFavorite();
      return;
    }
    double target;
    if (photoViewController.scale !=
        photoViewController.getInitialScale?.call()) {
      target = photoViewController.getInitialScale!.call()!;
    } else {
      target = photoViewController.getInitialScale!.call()! * 1.75;
    }
    var size = MediaQuery.sizeOf(context);
    photoViewController.animateScale?.call(
      target,
      Offset(size.width / 2 - location.dx, size.height / 2 - location.dy),
    );
    onScaleUpdate(target);
  }

  @override
  void handleLongPressDown(Offset location) {
    if (!reader.effectiveSetting('enableLongPressToZoom') ||
        delayedIsScrolling) {
      return;
    }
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
    onScaleUpdate(target);
    isLongPressing = true;
  }

  @override
  void handleLongPressUp(Offset location) {
    if (!reader.effectiveSetting('enableLongPressToZoom')) {
      return;
    }
    double target = photoViewController.getInitialScale!.call()!;
    photoViewController.animateScale?.call(target);
    onScaleUpdate(target);
    isLongPressing = false;
  }

  @override
  void toPage(int page) {
    _futurePosition = null;
    _goToEntry(reader.chapter, page, animate: false);
  }

  @override
  void handleKeyEvent(KeyEvent event) {
    if (event.logicalKey == LogicalKeyboardKey.controlLeft ||
        event.logicalKey == LogicalKeyboardKey.controlRight) {
      setState(() {
        if (event is KeyDownEvent) {
          isCTRLPressed = true;
        } else if (event is KeyUpEvent) {
          isCTRLPressed = false;
        }
      });
    }
    if (event is KeyUpEvent) {
      return;
    }
    bool? forward;
    if (reader.mode == ReaderMode.continuousLeftToRight &&
        event.logicalKey == LogicalKeyboardKey.arrowRight) {
      forward = true;
    } else if (reader.mode == ReaderMode.continuousRightToLeft &&
        event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      forward = true;
    } else if (reader.mode == ReaderMode.continuousTopToBottom &&
        event.logicalKey == LogicalKeyboardKey.arrowDown) {
      forward = true;
    } else if (reader.mode == ReaderMode.continuousTopToBottom &&
        event.logicalKey == LogicalKeyboardKey.arrowUp) {
      forward = false;
    } else if (reader.mode == ReaderMode.continuousLeftToRight &&
        event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      forward = false;
    } else if (reader.mode == ReaderMode.continuousRightToLeft &&
        event.logicalKey == LogicalKeyboardKey.arrowRight) {
      forward = false;
    }
    if (forward == true) {
      scrollController.animateTo(
        scrollController.offset + context.height * 0.25,
        duration: const Duration(milliseconds: 200),
        curve: Curves.ease,
      );
    } else if (forward == false) {
      scrollController.animateTo(
        scrollController.offset - context.height * 0.25,
        duration: const Duration(milliseconds: 200),
        curve: Curves.ease,
      );
    }
  }

  @override
  bool handleOnTap(Offset location) {
    if (delayedIsScrolling) {
      return true;
    }
    return false;
  }

  @override
  Future<Uint8List?> getImageByOffset(Offset offset) async {
    var imageKey = getImageKeyByOffset(offset);
    if (imageKey == null) return null;
    if (imageKey.startsWith("file://")) {
      return await File(imageKey.substring(7)).readAsBytes();
    } else {
      final cache = await CacheManager().findCache(
        "$imageKey@${context.reader.type.sourceKey}@${context.reader.cid}@${context.reader.eid}",
      );
      return cache?.readAsBytes();
    }
  }

  @override
  String? getImageKeyByOffset(Offset offset) {
    String? imageKey;
    for (final state in rawImageStates.whereType<_RawPageImageState>()) {
      if (state.containsPoint(offset)) {
        imageKey = state.widget.provider.imageKey;
      }
    }
    for (var imageState in imageStates) {
      if ((imageState as _ComicImageState).containsPoint(offset)) {
        imageKey = (imageState.widget.image as ReaderImageProvider).imageKey;
      }
    }
    return imageKey;
  }
}

class _SwipeChangeChapterProgress extends StatefulWidget {
  const _SwipeChangeChapterProgress({this.controller, required this.isPrev});

  final ScrollController? controller;

  final bool isPrev;

  @override
  State<_SwipeChangeChapterProgress> createState() =>
      _SwipeChangeChapterProgressState();
}

class _SwipeChangeChapterProgressState
    extends State<_SwipeChangeChapterProgress> {
  double value = 0;

  late final isPrev = widget.isPrev;

  ScrollController? controller;

  @override
  void initState() {
    super.initState();
    if (widget.controller != null) {
      controller = widget.controller;
      controller!.addListener(onScroll);
    }
  }

  @override
  void didUpdateWidget(covariant _SwipeChangeChapterProgress oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      controller?.removeListener(onScroll);
      controller = widget.controller;
      controller?.addListener(onScroll);
      if (value != 0) {
        setState(() {
          value = 0;
        });
      }
    }
  }

  @override
  void dispose() {
    super.dispose();
    controller?.removeListener(onScroll);
  }

  void onScroll() {
    var position = controller!.position.pixels;
    var offset = isPrev
        ? controller!.position.minScrollExtent - position
        : position - controller!.position.maxScrollExtent;
    var newValue = offset / _kChangeChapterOffset;
    newValue = newValue.clamp(0.0, 1.0);
    if (newValue != value) {
      setState(() {
        value = newValue;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final msg = widget.isPrev
        ? "Swipe down for previous chapter".tl
        : "Swipe up for next chapter".tl;

    return CustomPaint(
      painter: _ProgressPainter(
        value: value,
        backgroundColor: context.colorScheme.surfaceContainerLow,
        color: context.colorScheme.surfaceContainerHighest,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            widget.isPrev ? Icons.arrow_downward : Icons.arrow_upward,
            color: context.colorScheme.onSurface,
            size: 16,
          ),
          const SizedBox(width: 4),
          Flexible(child: Text(msg)),
        ],
      ).paddingVertical(6).paddingHorizontal(16),
    );
  }
}

class _ProgressPainter extends CustomPainter {
  final double value;

  final Color backgroundColor;

  final Color color;

  const _ProgressPainter({
    required this.value,
    required this.backgroundColor,
    required this.color,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = backgroundColor
      ..style = PaintingStyle.fill;
    canvas.drawRRect(
      RRect.fromLTRBR(0, 0, size.width, size.height, Radius.circular(16)),
      paint,
    );

    paint.color = color;
    canvas.drawRRect(
      RRect.fromLTRBR(
        0,
        0,
        size.width * value,
        size.height,
        Radius.circular(16),
      ),
      paint,
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) {
    return oldDelegate is! _ProgressPainter ||
        oldDelegate.value != value ||
        oldDelegate.backgroundColor != backgroundColor ||
        oldDelegate.color != color;
  }
}

/// Reveals the enhanced page underneath the raw scan.
///
/// This follows mihon-webdav's layer order: the enhanced image is the bottom
/// layer and the raw page stays fully opaque on top until the enhanced image
/// has actually decoded. Then only the top layer fades out (120ms), so there is
/// no transparent frame and no second independently-sized image appearing
/// over the first one.
enum _SharpLayerKind { texture, bands, bitmap }

/// Keeps the scroll offset on the physical pixel grid.
///
/// This is the other half of [ComicImage.snapToPhysicalPixels]. That one puts
/// each page's *height* on the grid, so the seams between pages meet exactly.
/// It does not stop the whole strip from being drawn at a fractional physical
/// offset: the scroll position moves by finger deltas and fling velocities that
/// have nothing to do with the device's pixel grid, so `pixels * dpr` lands on
/// an arbitrary fraction — measured on the tablet, **84% of frames**, mean
/// offset 0.225 px, worst 0.43 px.
///
/// A fractional offset does not move anything: every rect stays exactly where
/// it should be, which is why every geometry probe reported zero while the
/// picture still shimmered. What it does is change the *sampling phase* — the
/// raster resamples the whole strip at a different sub-pixel phase every frame.
/// On soft gradients that is invisible. On a page boundary, which is a hard
/// high-contrast edge between two independent images, it reads as the edge
/// flickering: exactly the reported "the seam jitters when it enters the
/// viewport", in both scroll axes, on every render path (the phase is applied
/// after whatever drew the page), and at any display scale.
///
/// Snapping at rest only would leave the phase changing throughout the drag, so
/// the correction is applied on every position update. It costs at most half a
/// physical pixel (0.2 logical px on this device) — far below anything visible
/// as movement, and the point is that it is constant instead of varying.
class _PixelSnappedScrollController extends ScrollController {
  _PixelSnappedScrollController(this._owner);

  final _ContinuousModeState _owner;

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) {
    return _PixelSnappedScrollPosition(
      physics: physics,
      context: context,
      initialPixels: initialScrollOffset,
      keepScrollOffset: keepScrollOffset,
      oldPosition: oldPosition,
      debugLabel: debugLabel,
      devicePixelRatio: () => _owner._devicePixelRatio,
      enabled: () => _owner._snapScrollToPixel,
      redistribute: () => _owner._redistributeDeltas,
    );
  }
}

class _PixelSnappedScrollPosition extends ScrollPositionWithSingleContext {
  _PixelSnappedScrollPosition({
    required super.physics,
    required super.context,
    super.initialPixels,
    super.keepScrollOffset,
    super.oldPosition,
    super.debugLabel,
    required this._devicePixelRatio,
    required this._enabled,
    required this._redistribute,
  });

  final double Function() _devicePixelRatio;
  final bool Function() _enabled;
  final bool Function() _redistribute;

  /// Records every change of the scrollable's content size.
  ///
  /// A page entering the viewport is when a sliver may swap an estimated row
  /// height for a real one; that changes the content extent, and the position
  /// is then corrected to keep the view still. If the correction is imperfect
  /// the picture jumps — and this is the only place that jump is visible as a
  /// number, because the position probe runs after it has already happened.
  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    final had = hasContentDimensions;
    final oldMin = had ? this.minScrollExtent : 0.0;
    final oldMax = had ? this.maxScrollExtent : 0.0;
    final oldPixels = pixels;
    final ok = super.applyContentDimensions(minScrollExtent, maxScrollExtent);
    if (had) {
      final dMin = this.minScrollExtent - oldMin;
      final dMax = this.maxScrollExtent - oldMax;
      if (dMin.abs() > 0.01 || dMax.abs() > 0.01) {
        ReaderJitterProbe.instance.noteExtent(
          dMin: dMin,
          dMax: dMax,
          pixelsBefore: oldPixels,
          pixelsAfter: pixels,
          tag:
              'min=${minScrollExtent.toStringAsFixed(1)}'
              ',max=${maxScrollExtent.toStringAsFixed(1)}',
        );
      }
    }
    return ok;
  }

  /// Whether a drag or a fling is moving the strip right now.
  ///
  /// [setPixels] reads it to decide between the two conflicting requirements
  /// described in [_settleOnPixelGrid]: exact fractional motion while the
  /// finger is on the glass, device-pixel alignment once it is not.
  bool _moving = false;

  @override
  void beginActivity(ScrollActivity? newActivity) {
    _moving = newActivity != null && newActivity is! IdleScrollActivity;
    super.beginActivity(newActivity);
  }

  @override
  void goIdle() {
    _moving = false;
    super.goIdle();
    _settleOnPixelGrid();
  }

  @override
  double setPixels(double newPixels) {
    if (!_enabled()) return super.setPixels(newPixels);
    // In motion the offset is passed through untouched. Rounding it here is
    // what every 4.31.x build did, and it is the one thing in this file that
    // changes *when* the picture moves rather than *where* it ends up — which
    // is exactly why every geometry probe read zero while the picture still
    // looked like it was shivering.
    //
    // At 144 Hz a slow drag covers ~0.3 logical px per frame = 0.7 physical px.
    // Rounding that to the grid turns it into 0 / 1 / 0 / 1 physical px: motion
    // that is correct in total but arrives as a one-pixel buzz at the refresh
    // rate. It is invisible on a soft gradient and glaring on the one edge the
    // reader always has on screen — the full-width, high-contrast seam between
    // two pages, which is precisely what is "entering and leaving the
    // viewport" when the complaint is about the next/previous page.
    //
    // `snapMoving=on` in `jitter_flags.txt` restores the old behaviour for A/B.
    //
    // 4.37.0 — the paragraph above is wrong about the direction of the
    // tradeoff, and this is the mistake that survived eight releases.
    //
    // Passing the offset through untouched does *not* buy continuous motion:
    // the compositor can only sample the texture at whole-pixel destinations,
    // so a fractional offset becomes a *bilinear resample of the entire page*
    // whose interpolation weights are the fractional part. At 25 / auto-scroll
    // the step is 5.6 logical = 13.02 physical px, so the phase advances by
    // 0.02 per frame and completes one cycle every 50 frames — **2.9 Hz**.
    // That is square in the band the eye is most sensitive to, and it reads as
    // the whole picture breathing in sharpness. At 15 (7.81 physical px) the
    // phase advances 0.81 per frame, i.e. ~29 Hz, above the flicker band, which
    // is exactly why that speed looked fine. No geometry probe can see this:
    // the offset is correct, only its sub-pixel phase moves.
    //
    // Snapping every frame to the physical grid pins the sampling phase to a
    // constant, so the picture becomes a pure translation of whole pixels.
    // The cost is at most half a device pixel of positional error per frame,
    // and it is not cumulative: the value is rounded from the absolute offset,
    // never accumulated.
    //
    // `pxsnap=off` restores 4.36.2 for A/B.
    final snapping =
        ReaderJitterProbe.flag('pxsnap', fallback: true) ||
        ReaderJitterProbe.flag('snapMoving', fallback: false);
    final dpr = _devicePixelRatio();
    if (!dpr.isFinite || dpr <= 0) return super.setPixels(newPixels);
    if (!snapping) return super.setPixels(newPixels);
    // Too slow to be worth snapping — see [minSnapPhysical]. A sub-pixel glide
    // is continuous and aliases out of sight; snapping it would turn the motion
    // into a 0 / 1 px stutter. Fast motion is the opposite case, and it is the
    // one that was making the picture breathe.
    final step = (newPixels - (hasPixels ? pixels : newPixels)).abs() * dpr;
    if (_moving && step < minSnapPhysical) {
      return super.setPixels(newPixels);
    }
    return super.setPixels(_onGrid(newPixels, dpr));
  }

  /// [value] with its sub-pixel phase removed.
  ///
  /// Deliberately unbounded: this list is two-way (`center` is anchored with a
  /// negative min extent), so clamping here would pin the strip at the pivot.
  double _onGrid(double value, double dpr) {
    final physical = value * dpr;
    final snapped = physical.roundToDouble();
    // A sub-pixel fling tail would otherwise be frozen on the grid entirely.
    if ((snapped - physical).abs() < 0.05) return value;
    return snapped / dpr;
  }

  /// Puts the resting offset on the device pixel grid.
  ///
  /// This is where alignment belongs. At rest it makes the whole strip share
  /// one sub-pixel phase, so every page seam is rasterised on whole device
  /// pixels and does not shimmer the next time it scrolls into view — the
  /// original reason the rounding exists. It costs at most half a device pixel
  /// (0.2 logical px here), applied once, after the picture has stopped.
  void _settleOnPixelGrid() {
    if (!_enabled() || !hasPixels || !hasContentDimensions) return;
    final dpr = _devicePixelRatio();
    if (!dpr.isFinite || dpr <= 0) return;
    final physical = pixels * dpr;
    final snapped = physical.roundToDouble();
    // Only the rounding itself. A larger difference means a correction that is
    // not this one, and moving the strip for it here would be a visible jump.
    if ((snapped - physical).abs() < 1e-6) return;
    if ((snapped - physical).abs() > 0.5 + 1e-6) return;
    final target = (snapped / dpr).clamp(minScrollExtent, maxScrollExtent);
    if ((target - pixels).abs() < 1e-6) return;
    correctPixels(target);
  }

  // ----- Even-time redistribution of drag deltas -----
  //
  // Measured on the tablet with a real finger (2026-11-24, 391 frames over
  // 2.86 s): 12 frames had `d == 0`, and every one of them was followed by a
  // frame whose `dt` was 2-3 vsync periods and whose `d` was 2-3x the running
  // average. The worst pair was `d = 0` then `d = -39.1` logical px in 20.8 ms
  // — 91 physical px, about 6 mm, in a single frame.
  //
  // That was *not* a rendering stall: build p50 1 ms, raster p50 2 ms, janky 0,
  // lateRaster 0, p99 6-10 ms against a 6.94 ms budget. It was also not tied to
  // a page entering the viewport — only 2 of 11 such frames were within 50 ms
  // of an `ENTER`. The offset was always *correct*: geometry probes, the
  // in-row check, the content check and the pixel-band alignment all read zero.
  // The movement simply *arrived in bursts*, because Android delivers pointer
  // samples in batches that do not line up with a 144 Hz vsync, and a frame
  // that happens to receive none sits still while the next one receives three.
  //
  // Since the total is right and only the distribution is wrong, the fix cannot
  // live in the painting layer (translating the picture re-introduces the
  // sub-pixel resampling that `setPixels` above exists to avoid, and rounding
  // that translation to whole pixels flips it between 0 and 1 px every frame).
  // It has to happen here: hold the received delta, walk towards it with a
  // smoothed velocity, and let the remainder settle over the following frames.
  // Nothing is ever skipped and nothing is ever added — the sum applied equals
  // the sum received.
  double _carry = 0;

  /// Bumped whenever the drag that owns [_carry] ends.
  ///
  /// A frame callback scheduled by [_pump] cannot be cancelled, so it carries
  /// the generation it was created in and turns itself into a no-op once the
  /// finger is up. Without this, a delta held back on the last drag frame is
  /// applied on top of the fling on the first ballistic frame.
  int _stepGeneration = 0;

  /// Test/diagnostic accessor for the held-back delta.
  double get currentCarry => _carry;

  /// Sum of the deltas [applyUserOffset] was handed since the last frame
  /// sample. Diagnostics only: it separates "the finger stopped" from "the
  /// frame arrived with nothing to move by" — see [ReaderMotionTrace].
  double _received = 0;

  double takeReceived() {
    final value = _received;
    _received = 0;
    return value;
  }

  Duration? _lastStep;
  bool _pumping = false;
  bool _disposed = false;

  /// Portion of the held-back displacement applied each frame.
  ///
  /// The steady state is `carry == d / _gain`, so each frame applies exactly
  /// `d` — the distance the finger actually covered — no matter how many
  /// samples arrived. That is the whole point: on a frame that received no
  /// sample at all, `carry` still holds `d / _gain`, so `step` is `d` and the
  /// picture keeps moving at the average speed instead of stopping. A burst
  /// frame that received three samples raises `carry` to `d/_gain + 3d` and
  /// only applies `d + 1.2d`, so the surplus lands over the next few frames.
  ///
  /// 0.4 costs about two and a half frames (~17 ms at 144 Hz) of following
  /// distance. Smaller values smooth more but feel laggier; this is the point
  /// where the measured 0 / 3x step is gone while the drag still reads as
  /// direct.
  static const double _gain = 0.4;

  @override
  void dispose() {
    _disposed = true;
    _carry = 0;
    _stopOwnFling();
    super.dispose();
  }

  @override
  void applyUserOffset(double delta) {
    // The finger owns the offset from here on; the own fling must stop before
    // the drag's first delta lands, or the two would both write this frame.
    _stopOwnFling();
    _received += delta;
    final redistribute = _redistribute();
    if (!redistribute) {
      // A frame callback may already be queued from while it was on; let it
      // land before handing the raw delta through, so the sum stays exact.
      if (_carry != 0) _flushCarry();
      super.applyUserOffset(delta);
      return;
    }
    if (_carry == 0) {
      // ⚠️ 4.40.8 — preload the steady state instead of ramping into it.
      //
      // With `_carry == 0` the first frame applies only `delta * _gain`
      // (40 %), the second 64 %, … so a drag reaches full speed after about
      // five frames. Measured on device as `d = 8.2, 13.3, 16.3, 18.1, 19.4`
      // against a constant `r = -20.8`: 35 ms during which the picture trails
      // the finger by up to 12 px, every time the finger goes down.
      //
      // Starting from the steady state (`delta / _gain`) makes the first frame
      // apply exactly `delta` — the same distance the finger covered — while
      // leaving the smoothing intact for every frame after it, because
      // `_carry == 0` only happens on the first frame of a gesture.
      _carry = delta / _gain;
      // Reset here, not on every delta: pointer samples keep arriving until the
      // finger lifts, so clearing per delta would hand the release a zero.
      _contentSpeed = 0;
      _recentSteps.clear();
      _recentDts.clear();
    } else {
      _carry += delta;
    }
    _pump();
  }

  void _pump() {
    if (_pumping) return;
    _pumping = true;
    // ⚠️ 4.40.2: the callback has to be able to tell whether the drag it was
    // scheduled for is still the live one. `goBallistic` bumps this counter,
    // so a callback queued a frame before the finger lifted becomes a no-op
    // instead of applying a leftover delta into the fling.
    final generation = _stepGeneration;
    SchedulerBinding.instance.scheduleFrameCallback((stamp) {
      if (generation != _stepGeneration) {
        _pumping = false;
        return;
      }
      _onStep(stamp);
    });
    // The callback above runs on the next vsync, but only if one is scheduled.
    // While a drag is in progress the scrollable schedules frames anyway; the
    // explicit request is what keeps the last few remaining pixels from
    // waiting for an unrelated repaint.
    SchedulerBinding.instance.scheduleFrame();
  }

  void _onStep(Duration stamp) {
    _pumping = false;
    if (_disposed || !hasPixels) return;
    // ⚠️ 4.40.1: the finger may lift while a callback is already queued.
    // `_pump` stamps each callback with [_stepGeneration] and `goBallistic`
    // bumps it, so the guard lives there; reaching this point means the drag
    // is still the live one.
    final last = _lastStep;
    _lastStep = stamp;
    final dt = last == null ? 0.0 : (stamp - last).inMicroseconds / 1000000.0;
    if (dt > 0 && dt <= 0.05) _lastStepDt = dt;
    if (dt <= 0 || dt > 0.05) {
      // First frame of a drag, or a genuine stall: hand everything over at once
      // rather than pretending to smooth a gap the finger did not make.
      _flushCarry();
      return;
    }
    // Converged: land the remainder exactly once, so the offset ends on the
    // real total instead of approaching it asymptotically and leaving the strip
    // on a fractional pixel.
    if (_carry.abs() <= 0.01) {
      _flushCarry();
      return;
    }
    final step = _carry * _gain;
    final before = pixels;
    super.applyUserOffset(step);
    // At an edge the physics clamps the offset, so the carry would never drain
    // and this loop would spin forever. Drop it there.
    if (pixels == before) {
      _flushCarry(discard: true);
      return;
    }
    _carry -= step;
    // Speed the *picture* was moving at, as opposed to the speed the framework
    // infers from the pointer samples. Diagnostics only: at release they can
    // disagree, and a fling that starts slower than the drag was moving is the
    // other half of "stops dead when I let go".
    _contentSpeed = _contentSpeed * 0.6 + (-step / dt) * 0.4;
    _lastAppliedStep = -step;
    _recordStep(-step, dt);
    _pump();
  }

  void _flushCarry({bool discard = false}) {
    final rest = _carry;
    _carry = 0;
    // ⚠️ 4.40.5 — DO NOT clear `_lastStep` here. That single line was the
    // whole bug: [_onStep] treats `last == null` as "first frame of a drag",
    // forces `dt = 0`, and lands in the `dt <= 0` branch which calls *this*
    // method again. So every frame cleared the stamp, every next frame saw
    // `null` again, and the entire redistribution never smoothed anything —
    // it just dumped the whole `_carry` in one frame, which is exactly the
    // raw 0 / 3x delivery it exists to remove. Measured on device:
    // `ReaderStep dt=0.00ms last=null` + `ReaderFlush rest=-20.84` on every
    // single frame of a drag.
    //
    // Restarting the clock belongs to the *gesture*, not to a flush: see
    // [goBallistic], which nulls it when the finger lifts.
    if (discard || rest == 0) return;
    _lastAppliedStep = -rest;
    if (_lastStepDt > 0) _recordStep(-rest, _lastStepDt);
    super.applyUserOffset(rest);
  }

  @override
  void goBallistic(double velocity) {
    // ⚠️ 4.40.17 measured: one swipe produced *four* goBallistic calls with a
    // decaying velocity (2812 → 2347 → 1463 → 1221 px/s) and 200-580 px of
    // travel between them, i.e. the framework re-creates the fling while one is
    // already running. Shaping those too re-applies the lead from an offset
    // that is already mid-fling, which produced `d = 0.0, 32.3, 15.5, …` — a
    // dead frame followed by a double-length one, exactly the "顿一下再窜一下"
    // this whole change set is meant to remove. Only the end of a *drag* is a
    // release; anything else is passed straight through.
    final fromDrag = activity is DragScrollActivity;
    if (ReaderJitterProbe.flag('relprobe', fallback: false)) {
      Log.info(
        'ReaderRel',
        'enter v=${velocity.toStringAsFixed(1)} act=${activity.runtimeType}',
      );
    }
    if (!fromDrag) {
      // `ScrollPosition.applyNewDimensions` re-activates the fling whenever the
      // list measures a page and the scroll extent changes — several times per
      // swipe here. When the own fling is in charge this never reaches
      // `BallisticScrollActivity`: see [_OwnFlingScrollActivity], whose
      // `applyNewDimensions` is deliberately a no-op, so an extent change
      // cannot restart the motion mid-flight (and therefore cannot drop its
      // first tick). Without the own fling, the framework gets the plain call.
      super.goBallistic(velocity);
      return;
    }
    // The finger is up. Anything still held back has to land before the fling
    // is created from the current offset, or the picture would jump by exactly
    // that remainder the moment the fling takes over.
    //
    // ⚠️ 这里**不能**复用 [_flushCarry]：framework 的
    // ScrollDragController.end() 是**先** `_lastDetails = DragEndDetails`、
    // **再**调本方法，而 activity 此刻仍是 DragScrollActivity。于是
    // applyUserOffset → setPixels → dispatchScrollUpdateNotification 会执行
    // `DragEndDetails as DragUpdateDetails` 强转而抛 TypeError，异常一路冒泡到
    // ScrollableState._handleDragEnd，把紧随其后的 `super.goBallistic`（惯性）
    // 和 `_drag.dispose()` 一起掐掉 —— 表现就是**松手即停**、拖拽控制器残留。
    // 4.39.7 实测：连拖 6 次命中 2 次（约 1/3 的松手丢掉惯性）。
    //
    // 补偿位移纯属内部账、不需要对外广播，直接按物理规则落地，重绘与页码交给
    // 紧接着创建出来的 fling / idle 活动接管。
    // ⚠️ 4.40.5 — the remaining `_carry` is NOT applied here any more.
    //
    // Now that the redistribution actually runs (see [_flushCarry]), `_carry`
    // reaches a steady state of `d / _gain` — about **-51 logical px** at the
    // observed 20.4 px/frame. It used to be zero on every frame, so dumping it
    // here was free; with the fix in place it is one extra 51 px jump on the
    // exact frame the finger lifts, measured as `d=40.3` between frames of
    // `d=21.1` (`ReaderMotion break`, 4.40.5 build). Three times a normal step
    // on the frame the eye is most likely to notice.
    //
    // Dropping it costs one drag 51 px of travel — 2.8 % of the screen width,
    // and only the last part of the *last* frame of the gesture, since the
    // fling takes over from the current offset immediately after. It does not
    // accumulate: `_carry` restarts at zero on every new drag.
    //
    // But dropping the *whole* thing also froze the release frame itself:
    // `ReaderMotion break` then read `d=0.0` next to `r=-11.9`, i.e. the last
    // delta the finger delivered was thrown away on the frame where the fling
    // had not started yet. So exactly one frame's worth — `_carry * _gain`,
    // the same amount [_onStep] would have applied — is landed here, and only
    // the surplus is discarded. That keeps the release frame indistinguishable
    // from the ones before it while still capping the correction at ~20 px.
    //
    // `correctPixels` is used rather than `applyUserOffset` for the reason in
    // the original note below: framework's ScrollDragController.end() assigns
    // `_lastDetails = DragEndDetails` *before* calling this, while the activity
    // is still DragScrollActivity, so `applyUserOffset` → `setPixels` →
    // `dispatchScrollUpdateNotification` throws `DragEndDetails as
    // DragUpdateDetails`; the exception aborts `super.goBallistic` and the
    // fling is lost (measured 2/6 drags on 4.39.7). `correctPixels` never goes
    // through `setPixels`, so it cannot raise that cast.
    //
    // ⚠️ 4.40.1: the clear has to happen even when `_redistribute()` is off or
    // `_carry` happens to be zero-but-`_lastStep`-set. Leaving either behind
    // lets [_onStep] apply a leftover delta into the fling, and leaving
    // `_lastStep` would make the next drag's first frame compute a `dt` from a
    // stamp taken before the gesture started.
    _stepGeneration++;
    final carry = _carry;
    _carry = 0;
    // 4.40.24 — land exactly one frame of the drag's smoothing lag.
    //
    // `_onStep` holds `d / _gain` in `_carry` at steady state and applies
    // `carry * _gain == d` every frame. 4.40.11 dropped the whole remainder on
    // release because a `correctPixels` there used to stack with the fling's
    // own first step; 4.40.12 replaced it with a primed simulation, and 4.40.21
    // removed that simulation entirely (the own fling moves on frame one).
    // Nothing landed the carry since. On a quick flick it is ~2.5 drag frames
    // of travel, so the release loses one frame's step while the fling starts
    // at full speed — the residual "stop, then lurch". Land one frame only and
    // discard the rest; `correctPixels` keeps the DragEndDetails cast out of
    // the picture (see the note above).
    if (ReaderJitterProbe.flag('carryland', fallback: true) &&
        carry != 0 &&
        hasPixels) {
      final lastStep = carry * _gain;
      final target = pixels - lastStep;
      correctPixels(target.clamp(minScrollExtent, maxScrollExtent).toDouble());
    }
    _lastStep = null;
    final picture = _pictureVelocity();
    // `ScrollDragController.cancel` (the other half of the same
    // applyNewDimensions path) ends the drag with velocity 0 while the picture
    // is still moving at `picture` — six times in one recording. Handing 0 to
    // the physics stops the strip dead on the frame the finger is still on the
    // glass, which is reported as "顿住". A finger that genuinely stopped has
    // `picture ≈ 0` and still gets 0.
    final flingVelocity = velocity.abs() < 1 && picture.abs() >= 80
        ? picture
        : _matchFlingToPicture(velocity, picture);
    _startReleaseProbe(carry, velocity, flingVelocity, picture);
    // ⚠️ 4.40.21 — 松手后的运动交给 [_OwnFlingScrollActivity]，不再走
    // `BallisticScrollActivity`。
    //
    // 那条路径上有两个无法从外面关掉的不连续，二者都只在松手后才显形：
    //
    //  1. 每次滚动范围变化（连续阅读边滚边测页高，一次滑动七八次）
    //     `applyNewDimensions` 都会 `delegate.goBallistic(velocity)` 重建一条
    //     fling。重建 = 新 `AnimationController` = 新 ticker，首帧
    //     `simulation.x(0)` 恒等于当前 `pixels`，于是**冻结一帧**。上一版用
    //     `_AdvanceSimulation` 把整条曲线前移一帧来补，但那个补丁本身又引入
    //     了新的相位差：`x(0)` 不再是 `pixels`，而 `setPixels` 的边界判定、
    //     `_SnapStopSimulation` 的 60 px/s 截止阈值全都按 `x` 走，于是
    //     "提前一帧"会随重建次数累加，读起来就是松手后**猛地一窜**。
    //
    //  2. `BallisticScrollActivity._tick` 只要 `setPixels` 返回一次 overscroll
    //     就 `goIdle()`，而 `x(t)` 是时间的函数，位置一旦被边缘吃掉，剩下的
    //     时间仍在流逝——下一个 tick 的 `x` 已经跑到更远的地方。
    //
    // 自己驱动就没有这两个问题：每帧只有 `pixels += v * dt`，`v` 指数衰减，
    // 起点永远是"此刻的 pixels"。范围变化不重建（activity 的
    // `applyNewDimensions` 是空实现），撞边则把速度清零停在边上。
    if (_ownFling && flingVelocity.abs() >= 1) {
      _startOwnFling(flingVelocity);
      return;
    }
    super.goBallistic(flingVelocity);
  }

  // ----- Own fling -----
  //
  // A fling the position drives itself, instead of letting
  // `BallisticScrollActivity` drive a `Simulation` off a `Ticker`:
  //
  //   `pixels += v * dt`   every frame, `v` decaying exponentially,
  //
  // and nothing else. Three properties fall out of writing it this way, and
  // they are exactly the three things that were reported as wrong:
  //
  //  - The *first* frame after the lift already moves: `dt` comes from the
  //    ticker's own timestamps, not from a simulation evaluated at `t = 0`
  //    (a fresh `AnimationController` reports zero elapsed on its first tick,
  //    so `x(0)` is where the drag stopped and the frame paints still).
  //  - A change of content extent cannot restart it. The activity's
  //    `applyNewDimensions` is a no-op, so the seven-odd page measurements a
  //    swipe triggers no longer rebuild the motion (each rebuild used to move
  //    the curve forward a frame, which is the "猛一冲" this replaces).
  //  - Reaching an edge decelerates to a stop instead of leaving a debt. The
  //    origin of every frame is the current `pixels`, so a strip that was
  //    clamped at `maxScrollExtent` cannot later jump to wherever an
  //    independent time curve had got to.
  Ticker? _flingTicker;
  double _flingSpeed = 0;
  int _flingLastMicros = 0;
  double _flingNominalDt = 0.008;

  /// Last fling frame displacements, oldest first, for anomaly detection.
  /// Fixed-size so the per-frame path allocates nothing. Only printed when a
  /// 0/2x pair is actually seen — a plain logcat then tells us whether a
  /// residual stutter came from here or from a layout change further up.
  static const int _flingHistory = 12;
  final List<double> _flingFrameD = List<double>.filled(_flingHistory, 0);
  final List<double> _flingFrameDt = List<double>.filled(_flingHistory, 0);
  int _flingFrameCount = 0;
  int _flingAnomalyLogs = 0;

  void _recordOwnFlingFrame(double d, double dt, double speed) {
    final n = _flingFrameCount;
    if (n < _flingHistory) {
      _flingFrameD[n] = d;
      _flingFrameDt[n] = dt;
      _flingFrameCount = n + 1;
    } else {
      for (var i = 1; i < _flingHistory; i++) {
        _flingFrameD[i - 1] = _flingFrameD[i];
        _flingFrameDt[i - 1] = _flingFrameDt[i];
      }
      _flingFrameD[_flingHistory - 1] = d;
      _flingFrameDt[_flingHistory - 1] = dt;
    }
    if (n < 3 || _flingAnomalyLogs >= 12) return;
    // A frame that barely moved, sandwiched between two normal ones, is the
    // exact signature of "停一拍". Report it with the surrounding cadence so
    // we can tell a ticker gap from a position correction or a snapped step.
    final i = math.min(_flingFrameCount, _flingHistory) - 2;
    final mid = _flingFrameD[i].abs();
    final before = _flingFrameD[i - 1].abs();
    final after = _flingFrameD[i + 1].abs();
    final scale = math.max(before, after);
    if (scale < 6 || mid > scale * 0.55) return;
    _flingAnomalyLogs++;
    Log.info(
      'ReaderFling',
      'ANOM ${_formatFlingFrames()} v=${speed.toStringAsFixed(0)} '
          'ext=[${minScrollExtent.toStringAsFixed(0)},'
          '${maxScrollExtent.toStringAsFixed(0)}]',
    );
  }

  /// Every fling's last [_flingHistory] frames, formatted for the log.
  /// Called once when a fling stops, not per frame, so the allocation is free.
  String _formatFlingFrames() {
    final ds = StringBuffer();
    final dts = StringBuffer();
    final count = math.min(_flingFrameCount, _flingHistory);
    for (var k = 0; k < count; k++) {
      if (k > 0) {
        ds.write(',');
        dts.write(',');
      }
      ds.write(_flingFrameD[k].toStringAsFixed(1));
      dts.write((_flingFrameDt[k] * 1000).toStringAsFixed(1));
    }
    return 'd=[$ds] dt=[$dts]';
  }

  /// Reported through [_OwnFlingScrollActivity.velocity]; see the note there.
  double get _ownFlingVelocity => _flingSpeed;

  /// Silent position corrections during a fling are the exact signature of the
  /// `velocity == 0` bug fixed in 4.40.22. Log the first few so a regression is
  /// visible in a plain logcat, with no flag to enable.
  int _correctionLogs = 0;

  @override
  void correctPixels(double value) {
    // `ScrollPositionWithSingleContext`'s constructor calls this before
    // `initialPixels` is stored, so `pixels` is still null there.
    if (hasPixels && _flingTicker != null) {
      final delta = value - pixels;
      if (delta.abs() > 0.5 && _correctionLogs < 20) {
        _correctionLogs++;
        Log.info(
          'ReaderFling',
          'CORRECT d=${delta.toStringAsFixed(2)} '
              'v=${_flingSpeed.toStringAsFixed(1)} '
              'act=${activity.runtimeType}',
        );
      }
    }
    super.correctPixels(value);
  }

  /// 1/s. Chosen so a 2000 px/s flick travels ~590 px and reaches the 60 px/s
  /// stop threshold in about a second — the same envelope the clamping physics
  /// produced, which is what the hand is used to.
  static const double _flingFriction = 3.4;

  /// `ownfling=off` in `jitter_flags.txt` restores the framework's ballistic
  /// activity for A/B.
  bool get _ownFling => ReaderJitterProbe.flag('ownfling', fallback: true);

  @override
  Drag drag(DragStartDetails details, VoidCallback dragCancelCallback) {
    // A touch during the fling takes over: stop before the drag's first delta,
    // otherwise the two write the same frame.
    _stopOwnFling();
    return super.drag(details, dragCancelCallback);
  }

  void _startOwnFling(double velocity) {
    _stopOwnFling();
    if (!hasPixels || velocity.abs() < 1) {
      goIdle();
      return;
    }
    // Already at the edge the velocity points at: there is nothing to travel.
    if (velocity > 0 ? pixels >= maxScrollExtent : pixels <= minScrollExtent) {
      goIdle();
      return;
    }
    // Match the cadence the drag was running at, so the release frame and the
    // first fling frame cover the same distance.
    var nominal = _recentDts.isNotEmpty ? _recentDts.last : _lastStepDt;
    if (!(nominal > 0)) nominal = 0.008;
    _flingNominalDt = nominal.clamp(0.004, 0.020);
    _flingSpeed = velocity;
    _flingLastMicros = 0;
    _flingFrameCount = 0;
    beginActivity(_OwnFlingScrollActivity(this));
    _flingTicker = context.vsync.createTicker(_onOwnFlingTick)..start();
  }

  void _onOwnFlingTick(Duration stamp) {
    if (!hasPixels) {
      _stopOwnFling();
      return;
    }
    final micros = stamp.inMicroseconds;
    final last = _flingLastMicros;
    _flingLastMicros = micros;
    var dt = last == 0 ? _flingNominalDt : (micros - last) / 1000000.0;
    if (dt <= 0 || dt > 0.05) dt = _flingNominalDt;
    final rawDt = dt;
    // 4.40.26 — a missed vsync doubles the ticker interval. Measured on device:
    //   d=[16.8,15.9,15.1,14.6,13.8,13.3,13.3,25.8]
    //   dt=[ 6.9, 6.9, 6.9, 6.9, 6.9, 6.9, 7.0,13.9]
    // The last step is 1.9x its neighbour because the strip was given a whole
    // extra frame's worth of time. That is the "猛一冲" the user still felt
    // after the position-layer bugs were fixed: `pixels` is exactly right, the
    // *cadence* is not. Cap a single frame at a small multiple of the drag's
    // own cadence so a skipped vsync costs a little travel instead of dumping
    // it all into one visible step. The fling is short by that one frame; the
    // eye reads continuity, not total distance.
    // `rawDt` still goes to the frame recorder so the log keeps the evidence.
    // `dtclamp=off` restores the unbounded behaviour for A/B.
    if (ReaderJitterProbe.flag('dtclamp', fallback: true)) {
      final hi = _flingNominalDt * 1.3;
      final lo = _flingNominalDt * 0.5;
      if (dt > hi) dt = hi;
      if (dt < lo) dt = lo;
    }
    final speed = _flingSpeed;
    final before = pixels;
    final target = before + speed * dt;
    final lo = minScrollExtent;
    final hi = maxScrollExtent;
    final atEdge = target <= lo || target >= hi;
    if (atEdge) {
      // Land exactly on the edge and stop. Note what is *not* done here: the
      // speed is not kept, so a strip that reaches the end of the loaded pages
      // stays there even after the next chapter appends and moves the extent.
      final edge = target.clamp(lo, hi);
      if ((edge - before).abs() > 0.001) setPixels(edge);
    } else {
      setPixels(target);
    }
    _recordOwnFlingFrame(pixels - before, rawDt, speed);
    if (atEdge) {
      _stopOwnFling();
      goIdle();
      return;
    }
    _flingSpeed *= math.exp(-_flingFriction * dt);
    if (_flingSpeed.abs() < _SnapStopScrollPhysics.snapStopVelocity) {
      _stopOwnFling();
      goIdle();
    }
  }

  int _flingSummaryLogs = 0;

  void _stopOwnFling() {
    final ticker = _flingTicker;
    _flingTicker = null;
    _flingSpeed = 0;
    _flingLastMicros = 0;
    if (ticker == null) return;
    // Record every fling, not just detected anomalies: an A/B on a rare
    // stutter needs the complete frame sequence to know which layer moved.
    // One line per fling, capped, and only built once the motion is over.
    if (_flingFrameCount >= 3 && _flingSummaryLogs < 200) {
      _flingSummaryLogs++;
      Log.info('ReaderFling', 'FLING ${_formatFlingFrames()}');
    }
    // `stop` first: disposing an active ticker trips an assert, and this is
    // reachable from inside the tick callback. Not `canceled`, because nothing
    // awaits this ticker's future and a cancelled one completes with an error
    // that would surface as an unhandled async exception.
    ticker.stop(canceled: false);
    ticker.dispose();
  }

  /// Frame interval of the last drag frame, in seconds. The fling is primed
  /// with `velocity * this`, so it matches the cadence the drag was running at.
  double _lastStepDt = 0;

  /// Exponentially smoothed speed of the picture during the drag, for the
  /// release diagnostic. See [_onStep].
  double _contentSpeed = 0;

  /// Pixel displacement the last drag frame actually applied. Compared against
  /// `velocity * dt` at release: a fling that starts slower than the picture
  /// was already moving is a visible deceleration on the lift frame.
  double _lastAppliedStep = 0;

  /// The last few drag frames: signed displacement and the interval that
  /// produced it. Their ratio is the speed the *picture* was moving at, which
  /// is what the eye tracks — the framework's fling velocity is derived from
  /// raw pointer samples and routinely disagrees by 50-80 % in either
  /// direction (measured), which is the "lurch" at release.
  final List<double> _recentSteps = <double>[];
  final List<double> _recentDts = <double>[];

  static const int _recentWindow = 3;

  int _relProbeFrames = 0;
  Duration? _relProbeStamp;
  double? _relProbePixels;

  void _recordStep(double step, double dt) {
    _recentSteps.add(step);
    _recentDts.add(dt);
    if (_recentSteps.length > _recentWindow) {
      _recentSteps.removeAt(0);
      _recentDts.removeAt(0);
    }
  }

  /// Signed speed of the picture over the last [_recentWindow] drag frames.
  ///
  /// A single frame is a bad estimator — Android delivers pointer samples in
  /// batches, so one frame takes 0 px and the next takes 3x — which is exactly
  /// why the window is more than one. Returns 0 when there is nothing to go on.
  double _pictureVelocity() {
    if (_recentSteps.isEmpty) return 0;
    double sum = 0;
    double time = 0;
    for (var i = 0; i < _recentSteps.length; i++) {
      sum += _recentSteps[i];
      time += _recentDts[i];
    }
    if (time <= 0) return 0;
    return sum / time;
  }

  /// Caps the framework's fling velocity so the first fling frame does not move
  /// further than the frames before it.
  ///
  /// Releasing a drag hands the fling whatever `VelocityTracker` made of the
  /// raw pointer samples. Measured against the picture's own speed on this
  /// device, that number came out anywhere between 0.74x and 1.83x — and the
  /// high side is the "窜一下" at release: the eye is following a picture that
  /// moves a constant amount per frame, and then one frame moves 80 % further
  /// and the next *slows down again* as the fling decays from that inflated
  /// start. Capping at 1.3x keeps the take-off continuous while still letting a
  /// real flick carry (`_gain` smoothing means the picture always trails the
  /// pointer slightly, so the tail of a *fast* flick reads a little low).
  ///
  /// Deliberately one-sided: a fling slower than the picture only decelerates,
  /// which reads as the fling doing its job, and lifting the speed would make
  /// short drags coast when the finger meant to stop.
  static double _matchFlingToPicture(double velocity, double picture) {
    if (velocity.abs() <= 1) return velocity;
    // Below this, the window is noise (a near-stopped finger), not a speed.
    if (picture.abs() < 80) return velocity;
    // Opposite signs mean the two disagree about direction, not about speed.
    if (velocity.sign != picture.sign) return velocity;
    final cap = picture.abs() * 1.3 + 40;
    if (velocity.abs() <= cap) return velocity;
    return velocity.sign * cap;
  }

  void _startReleaseProbe(
    double carry,
    double velocity,
    double flingVelocity,
    double picture,
  ) {
    // Deliberately *not* gated on `motion`: that switch also turns on the
    // per-frame trace, which walks every page's render box and would be
    // measuring itself. This probe only chains eight post-frame callbacks, so
    // it can be left on for a real-finger test.
    if (!ReaderJitterProbe.flag('relprobe', fallback: false)) return;
    Log.info(
      'ReaderRel',
      'carry=${carry.toStringAsFixed(2)} v=${velocity.toStringAsFixed(1)} '
          'vPic=${picture.toStringAsFixed(1)} '
          'vFling=${flingVelocity.toStringAsFixed(1)} '
          'vContent=${_contentSpeed.toStringAsFixed(1)} '
          'lastStep=${_lastAppliedStep.toStringAsFixed(2)} '
          'dt=${(_lastStepDt * 1000).toStringAsFixed(2)}ms '
          'px=${pixels.toStringAsFixed(1)}',
    );
    _relProbeFrames = 8;
    _relProbeStamp = null;
    _relProbePixels = pixels;
    SchedulerBinding.instance.scheduleFrame();
    SchedulerBinding.instance.addPostFrameCallback(_releaseProbeStep);
  }

  void _releaseProbeStep(Duration stamp) {
    if (_relProbeFrames <= 0 || _disposed) return;
    _relProbeFrames--;
    final p = hasPixels ? pixels : 0.0;
    final lastStamp = _relProbeStamp;
    final lastPixels = _relProbePixels;
    _relProbeStamp = stamp;
    _relProbePixels = p;
    final dtMs = lastStamp == null
        ? 0.0
        : (stamp - lastStamp).inMicroseconds / 1000.0;
    final d = lastPixels == null ? 0.0 : p - lastPixels;
    Log.info(
      'ReaderRel',
      'left=$_relProbeFrames dt=${dtMs.toStringAsFixed(2)} '
          'd=${d.toStringAsFixed(1)} px=${p.toStringAsFixed(1)} '
          'act=${activity.runtimeType}',
    );
    if (_relProbeFrames > 0) {
      SchedulerBinding.instance.scheduleFrame();
      SchedulerBinding.instance.addPostFrameCallback(_releaseProbeStep);
    }
  }
}

/// Ends a fling once its velocity has decayed to [snapStopVelocity].
///
/// This is what decides whether a fling reads as "gliding" or as "stuttering to
/// a halt". It used to cut at 200 px/s, which stops the picture while it is
/// still moving several pixels per frame, so the last part of every swipe looked
/// like it advanced in steps.
///
/// Measured on the tablet by counting the frames of a recorded fling whose
/// content actually changed (screenrecord at 60 fps, identical swipe each time):
///
/// | cutoff | frames that moved |
/// |---|---|
/// | 200 px/s (previous) | 31% |
/// | **60 px/s (this)** | **41%** |
/// | no cutoff | 55% |
/// | mihon-webdav native webtoon viewer | 44% |
///
/// 60 px/s lands just under the native reader while keeping the long slow tail
/// (which moves less than a pixel per frame and only delays the next drag) out
/// of the experience. Raising it brings the staircase back; setting it to 0
/// restores the full tail.
class _SnapStopScrollPhysics extends ScrollPhysics {
  const _SnapStopScrollPhysics({super.parent});

  static const double snapStopVelocity = 60;

  @override
  _SnapStopScrollPhysics applyTo(ScrollPhysics? ancestor) =>
      _SnapStopScrollPhysics(parent: buildParent(ancestor));

  @override
  Simulation? createBallisticSimulation(
    ScrollMetrics position,
    double velocity,
  ) {
    final simulation = super.createBallisticSimulation(position, velocity);
    if (simulation == null) return null;
    if (!ReaderJitterProbe.flag('snapstop', fallback: true)) return simulation;
    return _SnapStopSimulation(
      simulation,
      snapStopVelocity,
      min: position.minScrollExtent,
      max: position.maxScrollExtent,
    );
  }
}

/// The activity that owns the [Ticker] behind [_PixelSnappedScrollPosition]'s
/// own fling.
///
/// Two overrides matter, and both are about *not* doing what the framework
/// activity does:
///
///  - [applyNewDimensions] is empty. `BallisticScrollActivity` re-creates the
///    whole simulation there (which is what made a page measurement mid-fling
///    freeze a frame and, with the previous release's lead compensation,
///    accumulate a jump per measurement).
///  - [isScrolling] stays true for the whole fling, so `ScrollStart/End`
///    notifications keep their meaning: the strip is still gliding, the reader
///    must not treat the lift as "settled" and snap the page indicator.
class _OwnFlingScrollActivity extends ScrollActivity {
  _OwnFlingScrollActivity(super.delegate);

  @override
  bool get isScrolling => true;

  @override
  bool get shouldIgnorePointer => true;

  /// ⚠️ 4.40.22 — must be the live fling speed, never a constant 0.
  ///
  /// `ScrollPosition.correctForNewDimensions` passes this to
  /// `ScrollPhysics.adjustPositionForNewDimensions`, and
  /// `RangeMaintainingScrollPhysics` reads it like this:
  ///
  /// ```dart
  /// if (velocity != 0.0) {
  ///   // Don't try to adjust an animating position, the jumping around
  ///   // would be distracting.
  ///   maintainOverscroll = false;
  ///   enforceBoundary = false;
  /// }
  /// ```
  ///
  /// With a hardcoded 0 the framework treats every page measurement during a
  /// fling as "the strip is at rest" and silently `correctPixels`es it back
  /// into range — `correctPixels` does **not** call `notifyListeners`, so the
  /// viewport keeps painting the old offset for that frame ("停一拍") and the
  /// next tick has to cover both the correction and its own step ("猛一冲").
  /// `BallisticScrollActivity` reports `_controller.velocity` here for exactly
  /// this reason.
  @override
  double get velocity {
    final d = delegate;
    return d is _PixelSnappedScrollPosition ? d._ownFlingVelocity : 0;
  }

  @override
  void applyNewDimensions() {}

  @override
  void dispose() {
    final d = delegate;
    if (d is _PixelSnappedScrollPosition) d._stopOwnFling();
    super.dispose();
  }
}

class _SnapStopSimulation extends Simulation {
  _SnapStopSimulation(
    this.inner,
    this.stopVelocity, {
    required this.min,
    required this.max,
  });

  final Simulation inner;
  final double stopVelocity;
  final double min;
  final double max;

  bool _stopped = false;
  double _stopAt = 0;

  bool _shouldStop(double time) {
    if (_stopped) return true;
    if (inner.dx(time).abs() > stopVelocity) return false;
    final value = inner.x(time);
    // Never freeze an overscroll: the bounce still has to bring it back.
    if (value < min || value > max) return false;
    _stopped = true;
    _stopAt = value;
    return true;
  }

  @override
  double x(double time) => _shouldStop(time) ? _stopAt : inner.x(time);

  @override
  double dx(double time) => _shouldStop(time) ? 0 : inner.dx(time);

  @override
  bool isDone(double time) => _shouldStop(time) || inner.isDone(time);

  @override
  Tolerance get tolerance => inner.tolerance;
}

/// One page, in the same widget shape for its whole life.
///
/// [base] (the raw scan) is always in the tree and always on top. The enhanced
/// layer is inserted *underneath* it, and the raw layer is faded out only once
/// the enhanced layer has actually been painted. If the enhanced layer later
/// disappears (its texture slot was recycled), the raw layer is put back in the
/// same frame instead of leaving a transparent one.
///
/// This mirrors mihon-webdav's `setProcessedSource`: the view that is already
/// showing the page is never re-bound, and the incoming copy is only revealed
/// after its own ready callback. Nothing here depends on the scroll state, so a
/// fling never rebuilds or re-binds the visible image.
class _PageLayers extends StatefulWidget {
  const _PageLayers({
    required this.base,
    required this.sharpKind,
    required this.initiallyReady,
    required this.sharpIdentity,
    required this.sharpBuilder,
    this.snapWhen,
  });

  final Widget base;
  final _SharpLayerKind? sharpKind;

  /// Texture and band layers paint their pixels as soon as they are built;
  /// the bitmap variant reports readiness through the builder's callback.
  final bool initiallyReady;

  /// Identifies the enhanced copy itself. A new value means a different copy
  /// is being installed underneath, so the raw layer has to cover it again
  /// until it is painted.
  final Object? sharpIdentity;

  final Widget? Function(VoidCallback onReady) sharpBuilder;

  /// Whether the incoming layer should replace the base without fading. The
  /// continuous reader passes its scroll state here so a landing page does not
  /// start a full-screen opacity animation mid-fling.
  final bool Function()? snapWhen;

  bool get hasSharp => sharpKind != null;

  @override
  State<_PageLayers> createState() => _PageLayersState();
}

class _PageLayersState extends State<_PageLayers> {
  bool _baseVisible = true;
  bool _instant = true;
  int _revealRequest = 0;
  void Function(List<FrameTiming>)? _revealCallback;

  @override
  void initState() {
    super.initState();
    if (widget.hasSharp && widget.initiallyReady) _revealAfterRaster();
  }

  @override
  void didUpdateWidget(covariant _PageLayers oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.hasSharp) {
      // No enhanced copy any more. Snap the raw layer back; fading here would
      // expose an empty layer for 120 ms.
      _cancelReveal();
      _baseVisible = true;
      _instant = true;
      return;
    }
    final changed =
        !oldWidget.hasSharp ||
        oldWidget.sharpKind != widget.sharpKind ||
        oldWidget.sharpIdentity != widget.sharpIdentity;
    if (!changed) return;
    _cancelReveal();
    _baseVisible = true;
    _instant = true;
    if (widget.initiallyReady) _revealAfterRaster();
  }

  @override
  void dispose() {
    _cancelReveal();
    super.dispose();
  }

  void _cancelReveal() {
    _revealRequest++;
    final callback = _revealCallback;
    if (callback != null) {
      SchedulerBinding.instance.removeTimingsCallback(callback);
      _revealCallback = null;
    }
  }

  void _reveal() {
    if (!mounted || !widget.hasSharp || !_baseVisible) return;
    _cancelReveal();
    setState(() {
      _instant = widget.snapWhen?.call() ?? false;
      _baseVisible = false;
    });
  }

  void _onSharpReady() {
    if (!mounted || !widget.hasSharp) return;
    _reveal();
  }

  /// Waits for a rasterized frame that can actually contain the new layer.
  ///
  /// A post-frame callback only proves the layer was built. For an external
  /// texture, being built is not enough: the producer may not have a buffer
  /// until a later compositor frame samples it. The old 80 ms timer could hide
  /// the raw layer while the texture was still white under load. This now
  /// waits until the first frame *after* the build frame has finished on the
  /// raster thread; frame timing is the positive proof, not elapsed time.
  void _revealAfterRaster() {
    if (!mounted || !widget.hasSharp) return;
    _cancelReveal();
    final request = _revealRequest;
    final scheduler = SchedulerBinding.instance;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || request != _revealRequest || !widget.hasSharp) return;
      // Ignore timings that were already in flight before this layer's build
      // frame; only a later vsync proves the new layer reached the raster.
      final baseline = scheduler.currentFrameTimeStamp.inMicroseconds;
      var done = false;

      void finish() {
        if (done) return;
        done = true;
        final callback = _revealCallback;
        if (callback != null) {
          scheduler.removeTimingsCallback(callback);
          _revealCallback = null;
        }
        if (!mounted || request != _revealRequest || !widget.hasSharp) return;
        _reveal();
      }

      void onTimings(List<FrameTiming> timings) {
        for (final timing in timings) {
          final start = timing.timestampInMicroseconds(FramePhase.vsyncStart);
          if (start > baseline) {
            finish();
            return;
          }
        }
      }

      _revealCallback = onTimings;
      scheduler.addTimingsCallback(onTimings);
      // The texture is now in the layer tree. Force the first frame that
      // samples it; its timing callback is the reveal gate.
      scheduler.scheduleFrame();
    });
  }

  @override
  Widget build(BuildContext context) {
    final sharp = widget.hasSharp ? widget.sharpBuilder(_onSharpReady) : null;
    // Nothing to cross-fade yet: keep the raw page as a plain child instead of
    // wrapping every built (but not enhanced) page in an extra opacity layer.
    // The sliver keeps several screens alive, so this is one less compositing
    // node per page during a scroll.
    if (sharp == null) {
      // `noclip=on` A/B: is the per-page ClipRect worth a layer?
      if (ReaderJitterProbe.flag('noclip', fallback: false)) return widget.base;
      return ClipRect(child: widget.base);
    }
    return ClipRect(
      child: Stack(
        alignment: Alignment.topCenter,
        children: [
          Positioned.fill(child: IgnorePointer(child: sharp)),
          AnimatedOpacity(
            opacity: _baseVisible ? 1 : 0,
            duration: _instant
                ? Duration.zero
                : const Duration(milliseconds: 120),
            curve: Curves.easeOut,
            child: widget.base,
          ),
        ],
      ),
    );
  }
}

/// Rebuilds one page only when that page's enhanced copy changes.
class _PageUpgradeWatcher extends StatefulWidget {
  const _PageUpgradeWatcher({
    required this.page,
    required this.stampOf,
    required this.builder,
  });

  /// The page number this entry shows, used to tell its own landing apart
  /// from a landing somewhere else in the window.
  final int page;

  final int Function() stampOf;

  final Widget Function() builder;

  @override
  State<_PageUpgradeWatcher> createState() => _PageUpgradeWatcherState();
}

class _PageUpgradeWatcherState extends State<_PageUpgradeWatcher> {
  late int _stamp;

  int get _page => widget.page;

  @override
  void initState() {
    super.initState();
    _stamp = widget.stampOf();
    AcnetUpscaler.instance.landingTick.addListener(_onUpgraded);
  }

  @override
  void didUpdateWidget(covariant _PageUpgradeWatcher oldWidget) {
    super.didUpdateWidget(oldWidget);
    _stamp = widget.stampOf();
  }

  @override
  void dispose() {
    AcnetUpscaler.instance.landingTick.removeListener(_onUpgraded);
    super.dispose();
  }

  void _onUpgraded() {
    if (!mounted) return;
    // A landing for a different page is not this page's business: rebuilding
    // here would re-resolve a disk key and a texture slot that did not change.
    // The reader calls [rebuildOnOwnChange] when this page's own state moves.
    if (AcnetUpscaler.instance.landedPage != _page) return;
    final stamp = widget.stampOf();
    if (stamp == _stamp) return;
    setState(() => _stamp = stamp);
  }

  @override
  Widget build(BuildContext context) {
    return widget.builder();
  }
}

/// Removes the per-frame step in the scroll position.
///
/// Flutter applies every pointer event that arrived since the last vsync in
/// one go, so how far the offset advances in a frame depends on how many
/// events happened to land inside it. On this 144 Hz panel the touch
/// controller reports at about 120 Hz, so one frame consumes a single event
/// and the next consumes two: the offset advances 6 px, then 13 px, then 6 px
/// again. Every frame is drawn in exactly the right place — which is why every
/// geometry probe here reads zero — but the *speed* alternates by a factor of
/// two, and the eye reads that as the picture being shoved forward and then
/// dragging. Measured from a finger drag: `dP50=6.45 dP90=12.47 dMax=20.22`,
/// exactly 1x/2x/3x of one event's travel, with `dtP50` steady at 6.94 ms.
///
/// Flutter's own `GestureBinding.resamplingEnabled` exists for this and cannot
/// be used: its sample clock is hard-coded to 16667 µs, so it resamples onto a
/// 60 Hz grid that a 144 Hz display never lands on. Switching it on measured
/// 948 frames where the picture trailed the offset, up from zero.
///
/// So this integrates a smoothed velocity against real frame time and paints
/// the difference between that and what the scroll view produced. The strip is
/// built with `Clip.none` and this clips at the viewport instead, so a few
/// pixels of translation reveal the background the reader already paints —
/// layout, extents and hit testing are untouched.
class _SmoothScrollShift extends StatefulWidget {
  const _SmoothScrollShift({
    required this.controller,
    required this.axis,
    required this.child,
  });

  final ScrollController controller;
  final Axis axis;
  final Widget child;

  @override
  State<_SmoothScrollShift> createState() => _SmoothScrollShiftState();
}

class _SmoothScrollShiftState extends State<_SmoothScrollShift>
    with SingleTickerProviderStateMixin {
  /// Portion of the instantaneous velocity taken per frame. Large enough to
  /// follow a flick's ramp, small enough that a single step does not pass
  /// straight through.
  static const double _velocityGain = 0.35;

  /// Portion of the leftover position error removed per frame.
  ///
  /// This is what stops the integral drifting once the velocity settles. It is
  /// deliberately small — a large value re-introduces the step it hides.
  static const double _positionGain = 0.12;

  /// Anything further than this in one frame is a jump (chapter change,
  /// tap-to-turn, edge snap), not a drag, and is followed exactly.
  static const double _maxJump = 200;

  /// Hard limit on the translation, in logical pixels. One fast frame moves
  /// ~30 px; the clamp only matters if the smoother is ever fed a stall.
  static const double _maxShift = 32;

  final ValueNotifier<double> _shift = ValueNotifier<double>(0);
  late final Ticker _ticker;
  double? _lastPixels;
  double _smooth = 0;
  double _velocity = 0;
    Duration _lastStamp = Duration.zero;
    int _idleFrames = 0;
    double _dpr = 1.0;

    @override
    void didChangeDependencies() {
      super.didChangeDependencies();
      // Read once per dependency change: [MediaQuery] inherited lookups are only
      // legal during build or here, and the ticker needs it every frame.
      _dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;
    }

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick)..start();
    // A ticker left running while the reader is still would keep the engine
    // rendering at the display rate for the whole session.
    _ticker.muted = true;
  }

  @override
  void dispose() {
    _ticker.dispose();
    _shift.dispose();
    super.dispose();
  }

  void _wake() {
    _idleFrames = 0;
    if (!_ticker.muted) return;
    _lastPixels = null;
    _lastStamp = Duration.zero;
    _velocity = 0;
    _ticker.muted = false;
  }

  void _reset(double pixels) {
    _smooth = pixels;
    _velocity = 0;
    if (_shift.value != 0) _shift.value = 0;
  }

  void _onTick(Duration stamp) {
    if (!mounted) return;
    final controller = widget.controller;
    if (!controller.hasClients) return;
    final actual = controller.position.pixels;
    final previous = _lastPixels;
    final dt = _lastStamp == Duration.zero
        ? 0.0
        : (stamp - _lastStamp).inMicroseconds / 1000000.0;
    _lastStamp = stamp;
    _lastPixels = actual;
    if (previous == null || dt <= 0 || dt > 0.05) {
      _reset(actual);
      return;
    }
    final delta = actual - previous;
    if (delta.abs() > _maxJump) {
      _reset(actual);
      return;
    }
    _velocity += (delta / dt - _velocity) * _velocityGain;
    _smooth += _velocity * dt + (actual - _smooth) * _positionGain;
      var shift = _smooth - actual;
      // Land the translation on a whole physical pixel.
      //
      // A fractional translation resamples the entire strip, and that
      // resampling is exactly what [_PixelSnappedScrollPosition] and
      // [ComicImage.snapToPhysicalPixels] exist to avoid: at a page seam it
      // makes the boundary shimmer. Rounding here costs at most half a physical
      // pixel of smoothing granularity, which is an order of magnitude finer
      // than the step being removed.
      final dpr = _dpr;
      if (shift.abs() < 0.5 / dpr) {
        shift = 0;
      } else {
        shift = (shift * dpr).roundToDouble() / dpr;
        if (shift > _maxShift) {
          shift = _maxShift;
        } else if (shift < -_maxShift) {
          shift = -_maxShift;
        }
      }
    if ((shift - _shift.value).abs() > 0.01) _shift.value = shift;
    // Stop painting once the picture and the offset agree again. The next
    // scroll notification wakes it back up.
    if (shift == 0 && _velocity.abs() < 2) {
      if (++_idleFrames > 12) {
        _ticker.muted = true;
        _idleFrames = 0;
      }
    } else {
      _idleFrames = 0;
    }
  }

  bool _onNotification(ScrollNotification notification) {
    if (notification is ScrollStartNotification ||
        notification is ScrollUpdateNotification ||
        notification is ScrollEndNotification ||
        notification is OverscrollNotification) {
      _wake();
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    // Off by default.
    //
    // The smoother integrates velocity and then rounds the leftover translation
    // to a whole physical pixel. With a 144 Hz panel and 6-13 px per frame the
    // leftover is always smaller than one pixel, so the rounded value flips
    // between 0 and ±1 px every frame: it replaced a 6 px step with a 1-pixel
    // buzz at the frame rate, which is worse than what it was meant to hide.
    // Kept behind `smooth=on` so the idea can be measured again with a
    // sub-pixel-preserving compositing path, but it must not ship on.
    if (!ReaderJitterProbe.flag('smooth', fallback: false)) {
      return widget.child;
    }
    final vertical = widget.axis == Axis.vertical;
    return NotificationListener<ScrollNotification>(
      onNotification: _onNotification,
      child: ClipRect(
        child: ValueListenableBuilder<double>(
          valueListenable: _shift,
          builder: (context, shift, child) {
            if (shift == 0) return child!;
            return Transform.translate(
              offset: vertical ? Offset(0, shift) : Offset(shift, 0),
              child: child,
            );
          },
          child: widget.child,
        ),
      ),
    );
  }
}
