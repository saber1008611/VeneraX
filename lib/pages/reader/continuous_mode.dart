part of 'reader.dart';

const Set<PointerDeviceKind> _kTouchLikeDeviceTypes = <PointerDeviceKind>{
  PointerDeviceKind.touch,
  PointerDeviceKind.mouse,
  PointerDeviceKind.stylus,
  PointerDeviceKind.invertedStylus,
  PointerDeviceKind.unknown,
};

/// Only thin the estimator's history. Every event still reaches the drag
/// position. A burst of same-timestamp updates can otherwise use all 20
/// velocity samples in under 5 ms and fail Flutter's fling distance check.
class ReaderVelocityTracker extends VelocityTracker {
  ReaderVelocityTracker(super.kind) : super.withKind();

  int? _lastSample;
  @override
  void addPosition(Duration time, Offset position) {
    final micros = time.inMicroseconds;
    final previous = _lastSample;
    if (previous != null && micros >= previous && micros - previous < 2000) {
      return;
    }
    _lastSample = micros;
    super.addPosition(time, position);
  }
}

/// Keep the velocity estimate consistent with [ReaderScrollController] on
/// both the cover grid and the reading strip.
final readerScrollBehavior = const AppScrollBehavior().copyWith(
  scrollbars: false,
  dragDevices: _kTouchLikeDeviceTypes,
);

class AppScrollBehavior extends MaterialScrollBehavior {
  const AppScrollBehavior();

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) {
    final platform = super.getScrollPhysics(context);
    final view = context.widget;
    if (view is! Scrollable ||
        view.axis != Axis.vertical ||
        view.controller is ReaderScrollController ||
        view.controller is PageController ||
        view.controller is FixedExtentScrollController ||
        view.physics is AppTouchPhysics) {
      return platform;
    }
    return AppTouchPhysics(parent: platform);
  }

  @override
  GestureVelocityTrackerBuilder velocityTrackerBuilder(BuildContext context) {
    final fallback = super.velocityTrackerBuilder(context);
    final platform = getPlatform(context);
    final native = platform == TargetPlatform.iOS || platform == TargetPlatform.macOS;
    // Flutter asks for a tracker at pointer down, before the first delta.
    // Capture the current setting once, separately for each scroll position.
    return (event) {
      if (context is StatefulElement && context.state is ScrollableState) {
        final position = (context.state as ScrollableState).position;
        if (position is! _PixelSnappedScrollPosition &&
            position.axis == Axis.vertical) {
          AppTouchPhysics._speed[position] =
              event.kind == PointerDeviceKind.touch ? _listTouchSpeed() : null;
        }
      }
      if (!native && (event.kind == PointerDeviceKind.touch ||
          event.kind == PointerDeviceKind.mouse)) {
        return ReaderVelocityTracker(event.kind);
      }
      return fallback(event);
    };
  }
}

/// Read both sides of the centre sliver in one pass. Each row already has a
/// layout offset in strip coordinates, so the hot path needs neither GlobalKey
/// lookups per row nor a walk up each page's render tree.
@visibleForTesting
({int first, int last, int? focus})? readerStripWindow(
  RenderSliverMultiBoxAdaptor center, {
  required int anchor,
  required double offset,
  required double viewportExtent,
  required double readingLine,
}) {
  final viewport = center.parent;
  if (viewport is! RenderViewport) return null;
  final preceding = viewport.childBefore(center);
  if (preceding is! RenderSliverMultiBoxAdaptor) return null;
  int? first, last, focus;
  final end = offset + viewportExtent;
  final probe = offset + readingLine;
  for (var side = 0; side < 2; side++) {
    final forward = side == 0;
    if (forward ? end <= 0 : offset >= 0) continue;
    final list = forward ? center : preceding;
    for (var row = list.firstChild; row != null; row = list.childAfter(row)) {
      final data = row.parentData as SliverMultiBoxAdaptorParentData;
      final distance = data.layoutOffset;
      final index = data.index;
      if (distance == null || index == null || !row.hasSize) return null;
      final height = row.size.height;
      final start = forward ? distance : -distance - height;
      if (forward ? start >= end : start + height <= offset) break;
      if (start + height <= offset || start >= end) continue;
      final i = forward ? anchor + index : anchor - 1 - index;
      if (first == null || i < first) first = i;
      if (last == null || i > last) last = i;
      if (start <= probe && probe < start + height) focus = i;
    }
  }
  if (first == null || last == null) return null;
  return (first: first, last: last, focus: focus);
}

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
    ReaderRawTexturePool.instance.isSupported && ReaderJitterProbe.flag('rawtex', fallback: true);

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
  late final _scrollController = ReaderScrollController(
    devicePixelRatio: () => _devicePixelRatio,
    refreshRate: () => View.of(context).display.refreshRate,
    handlesWheel: true,
    touchSpeed: () {
      if (isImageZoomed) return 1.0;
      final speed = reader.effectiveSetting('readerTouchSpeed');
      return speed is num ? speed.toDouble() : 1.5;
    },
    wheelSpeed: () {
      final speed = appdata.settings.getReaderSetting(
        reader.cid,
        reader.type.sourceKey,
        'readerScrollSpeed',
      );
      return speed is num && speed.isFinite ? speed.toDouble() : 1.0;
    },
    enabled: () => _snapScrollToPixel,
    redistribute: () => _redistributeDeltas,
  );

  ScrollController get scrollController => _scrollController;

  var photoViewController = PhotoViewController();

  var isCTRLPressed = false;

  var fingers = 0;
  bool disableScroll = false;

  int get preCacheCount => reader.preloadCount;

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
    int? idleGeneration,
  }) async {
    final pageKey = entry.imageKey!;
    if (!_canUseRawPageTexture(provider, pageKey)) return false;
    final started = DateTime.now();
    try {
      final path = await resolveReaderRawFile(provider, download: download);
      if (!mounted || path == null) return false;
      // A range read may outlive the entire next fling. Keep the encoded
      // bytes, but let the current viewport decide what to upload.
      if (idleGeneration != null && !_canWarm(idleGeneration)) return false;
      unawaited(enqueueReaderRawEnhancement(provider, path));
      final texture = await ReaderRawTexturePool.instance.prepare(
        provider: provider,
        path: path,
        urgent: idleGeneration == null,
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
    late final origin = box.localToGlobal(Offset.zero);
    final vertical = _axis == Axis.vertical;
    final extent = vertical ? box.size.height : box.size.width;
    int? first;
    int? last;
    // A sliver only mounts a contiguous interval around the viewport.
    // Walk those children, even when a WebDAV volume has thousands of pages.
    final center = _centerKey.currentContext?.findRenderObject();
    final viewport = center?.parent;
    var from = 0;
    var to = _entryKeyNames.length;
    if (center is RenderSliverMultiBoxAdaptor && viewport is RenderViewport) {
      final lead = viewport.childBefore(center);
      final low = lead is RenderSliverMultiBoxAdaptor ? lead.lastChild : null;
      final high = center.lastChild;
      final lowIndex = (low?.parentData as SliverMultiBoxAdaptorParentData?)?.index;
      final highIndex = (high?.parentData as SliverMultiBoxAdaptorParentData?)?.index;
      from = math.max(0, _anchorIndex - 1 - (lowIndex ?? -1));
      to = math.min(to, _anchorIndex + 1 + (highIndex ?? -1));
      if (low == null && center.firstChild != null) {
        from = _anchorIndex + center.indexOf(center.firstChild!);
      } else if (high == null && lead is RenderSliverMultiBoxAdaptor && lead.firstChild != null) {
        to = _anchorIndex - lead.indexOf(lead.firstChild!);
      }
    }
    final direct = vertical && ((photoViewController.scale ?? 1) - 1).abs() < 0.001;
    for (var i = from; i < to; i++) {
      final ctx = _itemKeys[_entryKeyNames[i]]?.currentContext;
      final itemBox = ctx?.findRenderObject();
      if (itemBox is! RenderBox || !itemBox.attached || !itemBox.hasSize) {
        continue;
      }
      final strip = direct ? _stripGeometryOf(itemBox) : null;
      late final topLeft = itemBox.localToGlobal(Offset.zero);
      final double start;
      if (strip != null) {
        start = strip.$1;
      } else if (vertical) {
        start = topLeft.dy - origin.dy;
      } else if (_reverse) {
        start = origin.dx + box.size.width - topLeft.dx - itemBox.size.width;
      } else {
        start = topLeft.dx - origin.dx;
      }
      final size = strip?.$2 ?? (vertical ? itemBox.size.height : itemBox.size.width);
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

  void _protectRawTexturesAround(
    _ContinuousReaderEntry entry,
    (int, int)? visibleRows,
  ) {
    if (!_useRawPageTextures || !App.isAndroid) return;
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
    final visible = visibleRows ?? _visibleEntryRange();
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
    final base = _indexOfEntry(entry.chapter, entry.page);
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
    ReaderRawTexturePool.instance.updateWindow(keys, wanted);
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
    final cached = _textureCache[provider.enhancementKey];
    if (cached != null) return cached;
    final slot = _pageTextureFromKey(provider.enhancementKey, context, page, chapter: chapter);
    if (slot != null) _textureCache[provider.enhancementKey] = slot;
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
        if (reader.showChapterCommentsAtEnd || reader._canContinueCloud)
          _ContinuousReaderEntry.separator(
            chapter: reader.chapter,
            hasNext: reader.visibleChapterFrom(reader.chapter, 1) != null,
            nextChapter: reader.visibleChapterFrom(reader.chapter, 1),
          ),
      ];
    }
    _lastResolvedIndex = null;
    _lastPrefetchPage = null;
    _lastRawProtectChapter = -1;
    _cachedPages.clear();
    _anchorIndex = _indexOfEntry(_anchorChapter, _anchorPage);
    _entryKeyNames = [
      for (final entry in _entries) '${entry.chapter}:${entry.page}',
    ];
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
    reader._manualScroll = false;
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
      reader.book.chapters != null &&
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
    return reader.book.chapters?.titles.elementAtOrNull(chapter - 1) ??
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
    // Reuse the reading line unless comments or end snapping selected
    // another entry. Long archives otherwise need repeated linear scans.
    final index = _lastResolvedIndex;
    if (index != null && index >= 0 && index < _entries.length) {
      final entry = _entries[index];
      if (entry.isImage && entry.chapter == chapter && entry.holds(page)) {
        return index;
      }
    }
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
        .whenComplete(() {
          _continuousChapterLoads.remove(chapter);
        })
        .then((images) {
          if (!mounted) {
            return;
          }
          if (images.isEmpty) throw 'This chapter has no readable pages'.tl;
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
    final eid = reader.book.chapters?.ids.elementAtOrNull(chapter - 1) ?? '0';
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
    // Entering the previous volume from below needs its last images first.
    final back = chapter < reader.chapter;
    unawaited(
      RemoteSizePrefetch.run(
        back ? images.reversed.take(3).toList(growable: false) : images,
        startPage: 0,
        isCurrent: () => mounted && identical(_continuousChapterImages[chapter], images),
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
          reader.book.chapters,
        )) {
      return LocalManager().getImages(reader.cid, reader.type, chapter,direct:true);
    }
    final chapterId = reader.book.chapters?.ids.elementAtOrNull(chapter - 1);
    final res = await reader.type.comicSource!.loadComicPages!(
      reader.book.cid,
      chapterId,
    );
    if (res.error) {
      throw res.errorMessage ?? 'Failed to load next chapter';
    }
    return res.data;
  }

  void _syncReaderLocation(
    _ContinuousReaderEntry entry,
    (int, int)? visibleRows,
  ) {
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
      _protectRawTexturesAround(entry, visibleRows);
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
  int _warmGeneration = 0;

  bool _canWarm(int generation) =>
      mounted &&
      generation == _warmGeneration &&
      _scrollController.hasClients &&
      !_pageMotion(_scrollController.position).value &&
      !AcnetUpscaler.activelyScrolling;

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
    final generation = _warmGeneration;
    if (_warmingTextures || !_canWarm(generation)) return;
    _warmingTextures = true;
    try {
      final base =
          _lastResolvedIndex ?? _indexOfEntry(reader.chapter, reader.page);
      if (base < 0) return;
      final lookAhead = _isCloudLibraryReader ? 1 : 2;
      final direction = _isCloudLibraryReader ? _cloudDirection : 1;
      for (var distance = 1; distance <= lookAhead; distance++) {
        final i = base + distance * direction;
        if (!_canWarm(generation) || i < 0 || i >= _entries.length) break;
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
            idleGeneration: generation,
          );
          if (!_canWarm(generation)) break;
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
    _textureWarmTimer = null;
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
  (double, double)? _stripGeometryOf(RenderObject child) {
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
        // Both slivers share the pivot at offset zero. The individual
        // sliver's scrollOffset is clamped to zero when the other side of
        // the pivot is visible. Use the viewport offset for both halves.
        final start = sliver.constraints.growthDirection == GrowthDirection.forward
            ? parentData.layoutOffset!
            : -parentData.layoutOffset! - extent;
        return (start - _scrollController.position.pixels, extent);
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
    late final viewportLeadingGlobal = box.localToGlobal(Offset.zero);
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
          return strip;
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
    (int, int)? visibleRows;
    if (direct) {
      final center = _centerKey.currentContext?.findRenderObject();
      if (center is RenderSliverMultiBoxAdaptor) {
        final span = readerStripWindow(
          center,
          anchor: _anchorIndex,
          offset: _scrollController.position.pixels,
          viewportExtent: box.size.height,
          readingLine: probe,
        );
        if (span != null && span.first >= 0 && span.last < _entries.length) {
          visibleRows = (span.first, span.last);
          final index = span.focus;
          if (index != null && resolvable(index)) {
            resolvedIndex = index;
            resolvedEntry = _entryWithCommentsFallback(index);
            resolvedComments = _entries[index].isSeparator;
          }
        }
      }
    }
    final cachedIndex = _lastResolvedIndex;
    if (resolvedEntry == null && cachedIndex != null &&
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
    _syncReaderLocation(current, visibleRows);
    if (_isCloudLibraryReader && !reader.showChapterCommentsAtEnd &&
        _entries.last.isSeparator && !_entries.last.hasNext &&
        _entries.last.chapter == reader.chapter &&
        _itemKeyFor(reader.chapter, 0).currentContext != null &&
        pos.extentAfter < .5 && pos.extentBefore > 0 && !isZoomedIn) {
      reader._advanceCloud(stillAtEdge: () => mounted &&
          _scrollController.hasClients && _scrollController.position.extentAfter < .5);
    }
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
      if (next != null &&
          !_continuousPrefetchedChapterHeads.contains(next) &&
          !_continuousChapterLoads.containsKey(next) &&
          !_continuousChapterErrors.containsKey(next)) {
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
    final needPrevious = _isCloudLibraryReader
        ? _scrollDirection < 0 || (movedUp && current.page == 1)
        : current.page > 1 || movedUp;
    if (current.page <= edge + 1 && needPrevious) {
      final prev = reader.visibleChapterFrom(current.chapter, -1);
      if (prev != null &&
          !_continuousChapterImages.containsKey(prev) &&
          !_continuousChapterLoads.containsKey(prev) &&
          !_continuousChapterErrors.containsKey(prev)) {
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
        // _preDownloadImageEntry already includes the paired page.
        pages.add(entry.pairPage);
      }
    }
    Log.info('ReaderPrefetch', 'next chapter=$chapter head pages=$pages');
  }

  void smoothTo(double offset) {
    if (HardwareKeyboard.instance.isShiftPressed) {
      return;
    }
    if (!scrollController.hasClients) return;
    _scrollController.applyWheelScroll(offset);
  }

  void onPointerSignal(PointerSignalEvent event) {
    if (event is PointerScrollEvent) {
      if (!scrollController.hasClients) return;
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
    if (!position.hasContentDimensions ||
        !position.hasViewportDimension ||
        _crossExtent <= 0 ||
        _visiblePagesBlank()) {
      _scheduleAutoScrollResume(const Duration(milliseconds: 300));
      return;
    }
    if (position.pixels >= position.maxScrollExtent - 0.5) {
      _onAutoScrollReachedEnd();
      return;
    }
    if (position is! ScrollPositionWithSingleContext) return;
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
    if (reader._advanceCloud()) return;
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

  /// Whether loading pages are visible without any readable page.
  ///
  /// Deliberately not "is still loading its final image": a page showing its
  /// preview has something to read, so waiting for it is waiting for a
  /// sharpness change, not for content. See [_RawPageImageState._isBlank] and
  /// the note in [_nextAutoScrollPixels] for why the distinction matters.
  bool _visiblePagesBlank() {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return true;
    final viewport = box.localToGlobal(Offset.zero) & box.size;
    bool visible(State state) {
      final child = state.context.findRenderObject();
      if (child is! RenderBox || !child.attached || !child.hasSize) {
        return false;
      }
      final rect = MatrixUtils.transformRect(
        child.getTransformTo(null),
        Offset.zero & child.size,
      );
      return rect.isFinite && !rect.isEmpty && rect.overlaps(viewport);
    }

    // A slow adjacent page at the bottom edge must not block a readable page.
    var blank = false;
    for (final state in rawImageStates.whereType<_RawPageImageState>()) {
      if (!state.mounted || !visible(state)) continue;
      if (!state._isBlank) return false;
      blank = true;
    }
    for (final state in imageStates.whereType<_ComicImageState>()) {
      if (!state.mounted || !visible(state)) continue;
      if (state._imageInfo != null || state._lastException != null) {
        return false;
      }
      blank = true;
    }
    return blank;
  }

  /// Entry [_cacheAround] last ran for; the scroll listener settles every
  /// frame, and the entry list scan is wasted while the page has not moved.
  int _lastCacheAroundChapter = -1;
  int _cloudDirection = 1;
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
  /// Recheck the gesture after asynchronous reads, including the slow tail
  /// and the hold between two drags.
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
        reader.book.chapters?.ids.elementAtOrNull(reader.chapter - 1) ?? '0';
    final diskKey = ImageDownloader.imageCacheKey(
      imageKey,
      reader.type.comicSource?.key,
      reader.cid,
      eid,
    );
    return upscaler.enhancedBandsSync(diskKey);
  }

  Future<void> _precacheAheadIdle(_ContinuousReaderEntry current) async {
    if (!mounted || !_scrollController.hasClients) return;
    final generation = _warmGeneration;
    if (!_canWarm(generation)) {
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
    if (idx < 0) return;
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
    final step = _isCloudLibraryReader ? _cloudDirection : 1;
    for (var i = idx + step;
        i >= 0 && i < _entries.length && decoded < window;
        i += step) {
      final entry = _entries[i];
      if (!entry.isImage) continue;
      if (!_canWarm(generation)) return;
      final rawProvider = _createImageProviderFromKey(
        entry.imageKey!,
        context,
        entry.page,
        chapter: entry.chapter,
        preferRaw: true,
      );
      if (await _prepareRawPageTexture(
        entry,
        rawProvider,
        idleGeneration: generation,
      )) {
        decoded++;
        continue;
      }
      if (!_canWarm(generation)) return;
      final provider = await _precacheImageEntry(entry, context);
      decoded++;
      // Decoding is only half of what a cold page costs: the texture upload
      // happens on the frame the page is first *drawn*, 24~26 ms of raster work
      // on the tablet. Pay it here, while nothing is moving, instead of in the
      // middle of the next fling. See [ImageTextureWarmer].
      if (!_canWarm(generation)) return;
      if (provider == null) continue;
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
  /// Keep a short directional window while a cloud book is moving.
  /// [_precacheAheadIdle] fills the rest after the reader settles.
  void _cacheAround(_ContinuousReaderEntry current) {
    if (current.chapter == _lastCacheAroundChapter &&
        current.page == _lastCacheAroundPage) {
      return;
    }
    PerfProbe.mark('cacheAround');
    final cloud = _isCloudLibraryReader;
    if (cloud) {
      final previous = _lastCacheAroundChapter == current.chapter
          ? _lastCacheAroundPage
          : -1;
      if (previous > 0) _cloudDirection = current.page > previous ? 1 : -1;
    }
    final direction = cloud ? _cloudDirection : 1;
    _lastCacheAroundChapter = current.chapter;
    _lastCacheAroundPage = current.page;
    ImageLoadQueue.noteVisible(
      reader.book.chapters?.ids.elementAtOrNull(current.chapter - 1) ?? '0',
      current.page,
    );
    _preDownloadImageEntry(current, context, priority: ImageLoadQueue.page);
    final currentIndex = _indexOfEntry(current.chapter, current.page);
    if (currentIndex < 0) return;
    for (final step in [direction, -direction]) {
      for (var i = currentIndex + step; i >= 0 && i < _entries.length; i += step) {
        final entry = _entries[i];
        if (!entry.isImage) continue;
        final urgent = cloud ? step == direction : step < 0;
        final fresh = _continuousCachedImages.add(
          '${entry.chapter}:${entry.page}:${entry.imageKey}',
        );
        if (fresh || (cloud && urgent)) {
          _preDownloadImageEntry(
            entry,
            context,
            priority: urgent ? ImageLoadQueue.page : ImageLoadQueue.preload,
          );
        }
        break;
      }
    }
    final now = DateTime.now();
    final previous = _lastCacheAroundAt;
    _lastCacheAroundAt = now;
    _scheduleIdlePrecache(current);
    final fast = previous != null &&
        now.difference(previous) < const Duration(milliseconds: 400);
    if (fast && !cloud) return;
    // Keep network reads ahead even while flinging. Decode stays idle-only.
    var remaining = preCacheCount.clamp(2, fast ? 3 : 6);
    for (var i = currentIndex + direction;
        i >= 0 && i < _entries.length && remaining > 0;
        i += direction) {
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
            reader.book.chapters?.ids.elementAtOrNull(entry.chapter - 1) ??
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
            reader.book.chapters?.ids.elementAtOrNull(entry.chapter - 1) ??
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
            reader.book.chapters?.ids.elementAtOrNull(entry.chapter - 1) ??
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
    // Position resolution runs every frame. Avoid reopening the download
    // stream and resetting the idle timer throughout a slow drag.
    if (previousPage == current) return;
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
    final cloud = _isCloudLibraryReader;
    final fast = previousPage != null && (current - previousPage).abs() > 1;
    if (fast && !cloud) return;
    if (cloud && previousPage != null) {
      _cloudDirection = current > previousPage ? 1 : -1;
    }
    final limit = cloud ? preCacheCount.clamp(2, fast ? 3 : 6) : preCacheCount;
    for (int n = 1; n <= limit; n++) {
      final i = current + n * (cloud ? _cloudDirection : 1);
      if (i >= 1 && i <= reader.maxPage && (_cachedPages.add(i) || (cloud && n == 1))) {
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
      final chapters = reader.book.chapters!;
      final vertical = reader.mode == ReaderMode.continuousTopToBottom;
      final gestures = context.readerScaffold._gestureDetectorState;
      final comments = EmbeddedChapterCommentsPage(
        key: ValueKey('chapter-comments-${entry.chapter}'),
        comicId: reader.cid,
        epId: chapters.ids.elementAt(entry.chapter - 1),
        source: reader.type.comicSource!,
        comicTitle: reader.book.name,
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
    // At the end of a cloud title the join is the next real page. Its
    // fixed extent keeps the scroll position stable during a cold fetch.
    if (entry.chapter > 0 && !entry.hasNext && _isCloudLibraryReader) {
      return SizedBox.fromSize(
        key: _itemKeyFor(entry.chapter, 0),
        size: MediaQuery.sizeOf(context),
        child: FutureBuilder<_CloudOpening?>(
          future: reader._warmNextBook(),
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const Center(child: CircularProgressIndicator());
            }
            final opening = snapshot.data;
            if (opening != null) return opening.preview();
            if (reader._nextOpening != null) {
              return Center(child: Text('No next chapter'.tl));
            }
            return Center(child: TextButton(
              onPressed: () => setState(() => _scrollViewCache = null),
              child: Text('Tap to retry'.tl),
            ));
          },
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
        : reader.book.name;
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
          pairPage: entry.pairPage,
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
    final eid =
        reader.book.chapters?.ids.elementAtOrNull(entry.chapter - 1) ?? '0';
    final upscaler = AcnetUpscaler.instance;
    int stamp(String? key, int page) {
      if (key == null) return 0;
      final diskKey = reader.showsTranslation
          ? _createImageProviderFromKey(key, context, page, chapter: entry.chapter, preferRaw: true).enhancementKey
          : ImageDownloader.imageCacheKey(key, reader.type.comicSource?.key, reader.cid, eid);
      upscaler.rememberPageForKey(upscaler.cacheKeyOf(diskKey), page);
      return Object.hash(
        upscaler.upgradeStampFor(diskKey, page),
        upscaler.textureFor(diskKey)?.textureId,
      );
    }
    final first = stamp(entry.imageKey, entry.page);
    if (entry.pairImageKey == null) return first;
    return Object.hash(first, stamp(entry.pairImageKey, entry.pairPage));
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
        reader.showsTranslation ||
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
    if (reader.effectiveSetting('readerTallRawPageSingle') != false &&
        pixels <= BaseImageProvider.maxDecodePixels) {
      return null;
    }
    final eid =
        reader.book.chapters?.ids.elementAtOrNull(entry.chapter - 1) ?? '0';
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
          reader.book.chapters?.ids.elementAtOrNull(entry.chapter - 1) ?? '0';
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
          queueEnhancement: preferRaw && upscaler.isEnabled,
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
      final variant = upscaler.isEnabled ? upscaler.cacheKeyOf(diskKey) : '';
      final rawCacheKey =
          '${entry.chapter}:$page|${reader._contentRevision}|${_decodeWidthFor(context)}|'
          '$key|${_widePageSplit.name}|${placeholderRatio.toStringAsFixed(4)}|$variant';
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
                  key: ValueKey(variant),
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
      if (!upscaler.isEnabled || rawAndProvider.provider.awaitingTranslation) return raw;

      final enhancedKey = rawAndProvider.provider.enhancementKey;
      final sharpStamp = upscaler.upgradeStampFor(enhancedKey, page);
      PageTextureSlot? textureSlot;
      if (_kUsePageTextures && _axis == Axis.vertical &&
          _widePageSplit == WidePageSplit.off) {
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
      final bands = textureSlot == null && _widePageSplit == WidePageSplit.off
          ? (appdata.settings['readerAcnetBands'] == true && reader.mode == ReaderMode.continuousTopToBottom
              ? upscaler.enhancedBandsSync(enhancedKey) : null)
          : null;
      final ReaderSharpLayerKind? kind = textureSlot != null
          ? ReaderSharpLayerKind.texture
          : bands != null
          ? ReaderSharpLayerKind.bands
          : sharpStamp != 0
          ? ReaderSharpLayerKind.bitmap
          : null;
      // Even a page that has no enhanced copy yet keeps this shape. The raw
      // image therefore stays the same element when the enhanced copy lands,
      // instead of being torn down and resolved again (which is a blank frame
      // whenever the image cache no longer holds it).
      return ReaderPageLayers(
        page: page,
        base: raw,
        sharpKind: kind,
        // A texture or band layer paints its pixels the moment it is built;
        // only the bitmap variant has to tell us when its decode finished.
        initiallyReady: kind != null && kind != ReaderSharpLayerKind.bitmap,
        // Changes only when the enhanced copy itself changes. Re-using the
        // same value across rebuilds is what keeps the raw layer faded out.
        sharpIdentity: (variant, enhancedKey, textureSlot?.textureId ?? sharpStamp),
        // Only hold a replacement if the full raw scan is already visible.
        // A blank or preview must be allowed to become readable immediately.
        deferWhile: () {
          if (!_scrollController.hasClients) return null;
          final moving = _pageMotion(_scrollController.position);
          if (!moving.value) return null;
          // Only the base widget counts. The newly decoded bitmap has
          // the same page key and is registered in imageStates as well.
          if (raw is ComicImage) {
            for (final state in imageStates.whereType<_ComicImageState>()) {
              if (state.mounted && identical(state.widget, raw) &&
                  state._imageInfo != null && state._isOnScreen()) {
                return moving;
              }
            }
          } else {
            for (final state in rawImageStates.whereType<_RawPageImageState>()) {
              if (state.mounted && identical(state.widget, raw) &&
                  (state._texture != null || state._fallbackState?._imageInfo != null) &&
                  state._isOnScreen()) {
                return moving;
              }
            }
          }
          return null;
        },
        snapWhen: _snapLayerReveal,
        sharpBuilder: (onReady) {
          switch (kind) {
            case ReaderSharpLayerKind.texture:
              return PageTextureView(slot: textureSlot!);
            case ReaderSharpLayerKind.bands:
              return BandedPage(
                data: bands!,
                width: width,
                height: height,
                fit: BoxFit.contain,
              );
            case ReaderSharpLayerKind.bitmap:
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
    return _pageMotion(_scrollController.position).value;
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
      // Building the reverse sliver's placeholder is not a request to open
      // an earlier cloud volume. _maybeLoadAroundCurrent handles a real turn.
      if (seamlessChapterReading &&
          entry.hasNext &&
          entry.nextChapter != null &&
          entry.error == null &&
          !entry.isLoading &&
          (entry.chapter != 0 || !_isCloudLibraryReader)) {
        Future.microtask(() {
          if (mounted) _ensureContinuousChapterLoaded(entry.nextChapter!);
        });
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
    if (isCTRLPressed || disableScroll) {
      return const NeverScrollableScrollPhysics();
    }
    return _SnapStopScrollPhysics(
      parent: isZoomedIn
          ? const ClampingScrollPhysics()
          : const BouncingScrollPhysics(),
    );
  }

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
        scrollBehavior: readerScrollBehavior,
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
        '${reader._contentRevision}_${isCTRLPressed || disableScroll}_${MediaQuery.devicePixelRatioOf(context)}_'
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
        if ((photoViewController.scale ?? 1) == 1 || fingers != 1) {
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
        if (notification.depth == 0) {
          if (notification is ScrollStartNotification) {
            _warmGeneration++;
            reader._manualScroll = _autoScrollActivity == null;
          } else if (notification is ScrollEndNotification) {
            reader._manualScroll = false;
          }
        }
        // The controller already reports every offset change. Keep the
        // boundary signals which may have no corresponding pixel delta.
        if (notification is ScrollStartNotification ||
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
    // The tap guard lingers 300 ms after a fling, longer than the 250 ms
    // long press. A stationary hold has already stopped the scroll activity.
    if (!reader.effectiveSetting('enableLongPressToZoom') || fingers != 1) {
      return;
    }
    final initial = photoViewController.getInitialScale?.call();
    if (initial == null || photoViewController.animateScale == null) return;
    final target = initial * 1.75;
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
    if (!isLongPressing) return;
    isLongPressing = false;
    final target = photoViewController.getInitialScale?.call() ?? 1.0;
    photoViewController.animateScale?.call(target);
    onScaleUpdate(target);
  }

  @override
  void toPage(int page) {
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
    if(imageKey.startsWith(DownloadCbz.prefix)) return DownloadCbz.read(imageKey);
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
enum ReaderSharpLayerKind { texture, bands, bitmap }

double _listTouchSpeed() {
  final value = appdata.settings.getDeviceReaderSetting('readerTouchSpeed');
  return value is num && value.isFinite ? value.toDouble().clamp(.5, 3) : 1.5;
}

double _listWheelSpeed() {
  final value = appdata.settings.getDeviceReaderSetting('readerScrollSpeed');
  return value is num && value.isFinite ? value.toDouble().clamp(0.5, 3.0) : 1.0;
}

/// Vertical platform lists with their own controller (including dialogs).
/// ReaderScrollController owns both phases itself and bypasses this scaling.
class AppTouchPhysics extends ScrollPhysics {
  const AppTouchPhysics({super.parent});
  static final _speed = Expando<double>();

  @override
  AppTouchPhysics applyTo(ScrollPhysics? ancestor) =>
      AppTouchPhysics(parent: buildParent(ancestor));

  @override
  double? get dragStartDistanceMotionThreshold => App.isAndroid
      ? null : super.dragStartDistanceMotionThreshold;

  @override
  double applyPhysicsToUserOffset(ScrollMetrics position, double offset) =>
      super.applyPhysicsToUserOffset(position, offset * (_speed[position] ?? 1));

  @override
  Simulation? createBallisticSimulation(ScrollMetrics position, double velocity) {
    final speed = _speed[position];
    if (speed == null) return super.createBallisticSimulation(position, velocity);
    _speed[position] = null;
    final scaled = velocity * speed;
    if (position.outOfRange || scaled.abs() < toleranceFor(position).velocity) {
      return super.createBallisticSimulation(position, scaled);
    }
    return _ListGlide(position, scaled);
  }
}

/// Match the reader's decay and continuous low-speed stop on ordinary lists.
class _ListGlide extends Simulation {
  _ListGlide(ScrollMetrics position, this.velocity)
      : start = position.pixels,
        end = velocity > 0 ? position.maxScrollExtent : position.minScrollExtent {
    const threshold = _SnapStopScrollPhysics.snapStopVelocity * 2;
    final speed = velocity.abs();
    tailSpeed = math.min(speed, threshold);
    tailTime = math.log(speed / tailSpeed) / friction;
    final distance = math.max((tailSpeed - threshold / 2) / friction, tailSpeed * .04);
    duration = 2 * distance / tailSpeed;
    tailStart = start + velocity.sign * (speed - tailSpeed) / friction;
  }

  static const friction = _PixelSnappedScrollPosition._flingFriction;
  final double start, end, velocity;
  late final double tailTime, tailSpeed, tailStart, duration;

  @override
  double x(double time) {
    final target = _offset(time);
    return velocity > 0 ? math.min(target, end) : math.max(target, end);
  }

  double _offset(double time) {
    if (time < tailTime) return start + velocity * (1 - math.exp(-friction * time)) / friction;
    final t = math.min(duration, time - tailTime);
    return tailStart + velocity.sign * tailSpeed * t * (1 - .5 * t / duration);
  }

  @override
  double dx(double time) => time < tailTime
      ? velocity * math.exp(-friction * time)
      : velocity.sign * tailSpeed * (1 - (time - tailTime) / duration).clamp(0, 1);

  @override
  bool isDone(double time) =>
      time >= tailTime + duration || (_offset(time) - end) * velocity >= 0;
}

/// BouncingScrollPhysics adds another 3.5 logical pixels of dead travel
/// after Android has already recognized a drag, including every restart
/// after a pause. Keep the boundary spring and the existing fling curve.
class _AndroidDragPhysics extends ScrollPhysics {
  const _AndroidDragPhysics({required super.parent});

  @override
  _AndroidDragPhysics applyTo(ScrollPhysics? ancestor) =>
      _AndroidDragPhysics(parent: buildParent(ancestor));

  @override
  double? get dragStartDistanceMotionThreshold => null;
}

/// Creates positions that keep the strip aligned with the display while
/// adapting drag handling to the pointer type and the display refresh rate.
class ReaderScrollController extends ScrollController {
  ReaderScrollController({
    required this.devicePixelRatio,
    required this.refreshRate,
    this.touchSpeed,
    this.wheelSpeed,
    this.handlesWheel = false,
    this.brakeOnHold = false,
    required this.enabled,
    required this.redistribute,
  });

  final double Function() devicePixelRatio;
  final double Function() refreshRate;
  final double Function()? touchSpeed;
  final double Function()? wheelSpeed;
  final bool handlesWheel;
  final bool brakeOnHold;
  final bool Function() enabled;
  final bool Function() redistribute;

  /// Routes a mouse wheel or trackpad scroll delta through the high-refresh
  /// smoothing engine.
  void applyWheelScroll(double delta) {
    if (!hasClients) return;
    final pos = position;
    if (pos is _PixelSnappedScrollPosition) {
      pos.applyWheelDelta(delta);
    }
  }

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) {
    return _PixelSnappedScrollPosition(
      physics: App.isAndroid && physics.dragStartDistanceMotionThreshold != null
          ? _AndroidDragPhysics(parent: physics)
          : physics,
      context: context,
      initialPixels: initialScrollOffset,
      keepScrollOffset: keepScrollOffset,
      oldPosition: oldPosition,
      debugLabel: debugLabel,
      devicePixelRatio: devicePixelRatio,
      refreshRate: refreshRate,
      touchSpeed: touchSpeed,
      wheelSpeed: wheelSpeed,
      handlesWheel: handlesWheel,
      brakeOnHold: brakeOnHold,
      enabled: enabled,
      redistribute: redistribute,
    );
  }
}

// Flutter stops reporting scrolling as soon as another finger touches a
// coasting viewport. Keep page geometry and enhancement swaps stable until
// that touch either becomes a drag or ends.
ValueListenable<bool> _pageMotion(ScrollPosition position) =>
    position is _PixelSnappedScrollPosition
        ? position._pageMotionActive
        : position.isScrollingNotifier;

class _PixelSnappedScrollPosition extends ScrollPositionWithSingleContext {
  _PixelSnappedScrollPosition({
    required super.physics,
    required super.context,
    super.initialPixels,
    super.keepScrollOffset,
    super.oldPosition,
    super.debugLabel,
    required this._devicePixelRatio,
    required this._refreshRate,
    required this._touchSpeed,
    required this._wheelSpeed,
    required this.handlesWheel,
    required this.brakeOnHold,
    required this._enabled,
    required this._redistribute,
  }) {
    _pageMotionActive.value = _moving = activity is HoldScrollActivity ||
        (activity?.isScrolling ?? false);
  }

  final _pageMotionActive = ValueNotifier(false);

  final double Function() _devicePixelRatio;
  final double Function() _refreshRate;
  final double Function()? _touchSpeed;
  final double Function()? _wheelSpeed;
  final bool handlesWheel;
  final bool brakeOnHold;
  bool _brakeHeldTouch = false;

  // Scrollable resolves the signal after the reader Listener. When the host
  // handles the wheel directly (reader continuous mode), skip default handling
  // here; otherwise route wheel deltas into the unified physics engine.
  @override
  void pointerScroll(double delta) {
    if (handlesWheel) return;
    applyWheelDelta(delta);
  }

  void applyWheelDelta(double delta) {
    if (delta == 0 || !hasPixels) return;
    if (HardwareKeyboard.instance.isShiftPressed) return;
    final rawSpeed = _wheelSpeed?.call() ?? _listWheelSpeed();
    final mult = rawSpeed.isFinite ? rawSpeed.clamp(0.5, 3.0) : 1.0;
    final scaled = delta * mult;
    if ((pixels <= minScrollExtent && scaled < 0) ||
        (pixels >= maxScrollExtent && scaled > 0)) {
      _stopOwnFling();
      goIdle();
      return;
    }
    // Keep tiny high-precision touchpad movements 1:1 with zero latency.
    if (scaled.abs() < 8.0 && _flingTicker == null) {
      super.pointerScroll(scaled);
      return;
    }
    if (_flingTicker != null && _isWheelFling && _wheelRemaining * scaled > 0) {
      _wheelRemaining += scaled;
      return;
    }
    _cancelStep();
    _motion.reset();
    _startWheelScroll(scaled);
  }
  double _dragScale = 1;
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
    if (had && ReaderJitterProbe.flag('extent', fallback: false)) {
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

  // A cold chapter allocates compressed image buffers while the user is
  // flicking. Keep the VM latency hint scoped to one gesture, including its
  // coast. Never renew the deadline on each frame or during auto-scroll.
  PerformanceModeRequestHandle? _latencyRequest;
  Timer? _latencyLimit;

  void _beginInteraction() {
    if (_latencyRequest != null ||
        !ReaderJitterProbe.flag('gestureLatency', fallback: true)) {
      return;
    }
    const mode = ui.DartPerformanceMode.latency;
    _latencyRequest = SchedulerBinding.instance.requestPerformanceMode(mode);
    if (_latencyRequest == null) return;
    // This SDK's scheduler arbitrates requests and restores balanced mode
    // on last release. The initial request still needs dispatching to the VM.
    ui.PlatformDispatcher.instance.requestDartPerformanceMode(mode);
    _latencyLimit = Timer(const Duration(seconds: 3), _endInteraction);
  }

  void _endInteraction() {
    _latencyLimit?.cancel();
    _latencyLimit = null;
    _latencyRequest?.dispose();
    _latencyRequest = null;
  }

  @override
  void beginActivity(ScrollActivity? newActivity) {
    if (activity is DragScrollActivity && newActivity is! _OwnFlingScrollActivity) {
      _cancelStep();
      _motion.reset();
    }
    if (newActivity is! _OwnFlingScrollActivity) {
      _stopOwnFling();
    }
    if (newActivity == null) return;
    if (newActivity is DragScrollActivity) {
      _beginInteraction();
    } else if (newActivity is! _OwnFlingScrollActivity &&
        newActivity is! HoldScrollActivity) {
      _endInteraction();
    }
    _moving = newActivity is! IdleScrollActivity;
    super.beginActivity(newActivity);
    _pageMotionActive.value = _moving;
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
    // Round only appreciable steps. The incremental callers carry their
    // rounding remainder into the next frame.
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
    if (newPixels <= minScrollExtent || newPixels >= maxScrollExtent) {
      return super.setPixels(newPixels);
    }
    if (_flingTicker != null || activity is DragScrollActivity) {
      if (_isWheelFling) return super.setPixels(newPixels);
      // A steady 2.5 px drag otherwise alternates between 2 and 3 px,
      // then abruptly becomes smooth on release. Use the same gradual
      // alignment for both phases and keep the resting position on-grid.
      final amount = ((step - 4) / 5).clamp(0.0, 1.0);
      if (amount == 0) return super.setPixels(newPixels);
      final aligned = (newPixels * dpr).roundToDouble() / dpr;
      return super.setPixels(newPixels + (aligned - newPixels) * amount);
    }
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

  final _motion = ReaderDragMotion();
  int? _stepCallback;
  bool _disposed = false;
  double _hz = 60;
  static final _traceMotion = ReaderMotionTrace.instance.enabled;
  // Raw deltas and actual movement on drag frames only. Format after release.
  final _samples = ReaderJitterProbe.flag('dragtrace', fallback: false)
      ? <(int, double, double)>[]
      : null;
  double _received = 0;
  double _roundingError = 0;
  Duration? _lastStep;

  double takeReceived() {
    final value = _received;
    _received = 0;
    return value;
  }

  void _cancelStep() {
    final id = _stepCallback;
    if (id != null) SchedulerBinding.instance.cancelFrameCallbackWithId(id);
    _stepCallback = null;
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelStep();
    _stopOwnFling();
    _endInteraction();
    _pageMotionActive.dispose();
    super.dispose();
  }

  @override
  void applyUserOffset(double delta) {
    delta *= _dragScale;
    if (_traceMotion) _received += delta;
    if (!_redistribute() || outOfRange) {
      _cancelStep();
      _motion.reset();
      _roundingError = 0;
      super.applyUserOffset(delta);
      return;
    }
    // Never queue travel into a clamped edge. Otherwise the finger must
    // undo all of the overscroll before the list can move back.
    if ((pixels == minScrollExtent && delta > 0) ||
        (pixels == maxScrollExtent && delta < 0)) {
      _cancelStep();
      _motion.reset();
      _roundingError = 0;
      _lastStep = null;
      _recentSteps.clear();
      _recentDts.clear();
      super.applyUserOffset(delta);
      return;
    }
    _motion.add(delta);
    _pump();
  }

  void _pump() {
    _stepCallback ??= SchedulerBinding.instance.scheduleFrameCallback(_onStep);
  }

  // DragScrollActivity reports zero velocity even during a fast swipe.
  // Let Flutter's ScrollAwareImageProvider skip uncached tiles that scroll
  // past before the finger slows down. A held finger must resume loading.
  @override
  bool recommendDeferredLoading(BuildContext context) {
    if (_brakeHeldTouch &&
        activity is DragScrollActivity &&
        _motion.pending &&
        _lastAppliedStep != 0 &&
        physics.recommendDeferredLoading(_pictureVelocity(), this, context)) {
      return true;
    }
    return super.recommendDeferredLoading(context);
  }

  void _onStep(Duration stamp) {
    _stepCallback = null;
    if (_disposed || !hasPixels || activity is! DragScrollActivity) return;
    final last = _lastStep;
    _lastStep = stamp;
    final dt = last == null ? 1 / _hz : (stamp - last).inMicroseconds / 1e6;
    if (dt > 0.05) {
      _recentSteps.clear();
      _recentDts.clear();
    }
    _lastStepDt = dt > 0 && dt <= 0.05 ? dt : 1 / _hz;
    final input = _motion.input;
    // Velocity history expires after 50 ms, but the current pointer batch
    // still spans the real gap. Bound compensation for a suspended app.
    final frames = dt.clamp(0.0, 0.1) * _hz;
    final step = _brakeHeldTouch
        ? _motion.advanceHeld(_hz, elapsedFrames: frames)
        : _motion.advance(_hz, elapsedFrames: frames);
    final before = pixels;
    if (step != 0) {
      // Keep the subpixel remainder from rounding an incremental position.
      final requested = step + _roundingError;
      super.applyUserOffset(requested);
      _roundingError = atEdge || outOfRange ? 0 : requested - (before - pixels);
    }
    _lastAppliedStep = pixels - before;
    if (_brakeHeldTouch && input == 0 && !_motion.pending) {
      // A held stop ends this stroke, even without a new pointer down.
      _recentSteps.clear();
      _recentDts.clear();
      _lastStep = null;
      _roundingError = 0;
    } else {
      _recordStep(_lastAppliedStep, _lastStepDt);
    }
    final samples = _samples;
    if (samples != null && samples.length < 600) {
      samples.add(((dt * 1e6).round(), -input, _lastAppliedStep));
    }
    if (_motion.pending) _pump();
  }

  @override
  void goBallistic(double velocity) {
    if (activity is! DragScrollActivity) {
      super.goBallistic(velocity);
      return;
    }
    velocity *= _dragScale;
    _cancelStep();
    if (_brakeHeldTouch && velocity == 0 && _motion.brakingOnHold) {
      _motion.reset();
    }
    final samples = _samples;
    if (samples != null && samples.isNotEmpty) {
      final steps = samples.map((s) =>
          '${s.$1},${s.$2.toStringAsFixed(2)},${s.$3.toStringAsFixed(2)}');
      Log.info('ReaderDrag', 'steps ${steps.join(' ')}');
    }
    if (outOfRange || !_redistribute() || !_ownFling) {
      super.goBallistic(velocity);
      return;
    }
    final picture = _pictureVelocity();
    final speed = _matchFlingToPicture(velocity, picture);
    _startReleaseProbe(_motion.remaining, velocity, speed, picture);
    // Never apply a second drag step during DragEndDetails. The new activity
    // consumes any last input together with the remaining filtered travel.
    if (_motion.pending || speed.abs() >= 1) {
      _startOwnFling(speed);
    } else {
      super.goBallistic(0);
    }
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
  _OwnFlingScrollActivity? _flingActivity;
  double _flingSpeed = 0;
  int? _flingLastMicros;
  double _releaseLead = 0;
  double _flingNominalDt = 0.008;
  double _flingDebt = 0;
  double _tailDeceleration = 0;
  double _tailEnd = 0;
  double _flingPeriod = 0;
  bool _isWheelFling = false;
  double _wheelRemaining = 0;
  double _wheelObservedDt = 0;

  double _wheelOmega() {
    final observedHz = _wheelObservedDt > 0 ? 1.0 / _wheelObservedDt : _hz;
    final effectiveHz = observedHz.clamp(30.0, 240.0);
    if (effectiveHz <= 75.0) return 34.0;
    if (effectiveHz >= 120.0) return 26.0;
    return 34.0 - ((effectiveHz - 75.0) / 45.0) * 8.0;
  }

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
    if (_traceFling && hasPixels && _flingTicker != null) {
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
    _stopOwnFling();
    _brakeHeldTouch =
        brakeOnHold && App.isAndroid && details.kind == PointerDeviceKind.touch;
    final speed = details.kind == PointerDeviceKind.touch
        ? _touchSpeed?.call() ?? _listTouchSpeed()
        : 1.0;
    _dragScale = speed.isFinite ? speed.clamp(0.5, 3.0) : 1.0;
    _cancelStep();
    _motion.reset();
    final rate = _refreshRate();
    _hz = rate.isFinite && rate >= 30 ? rate : 60;
    _lastStep = null;
    _samples?.clear();
    _lastStepDt = 1 / _hz;
    _roundingError = 0;
    _recentSteps.clear();
    _recentDts.clear();
    return super.drag(details, dragCancelCallback);
  }

  void _startWheelScroll(double distance) {
    _stopOwnFling();
    if (!hasPixels) {
      goIdle();
      return;
    }
    final rate = _refreshRate();
    _hz = rate.isFinite && rate >= 30 ? rate : 60;
    _isWheelFling = true;
    _wheelRemaining = distance;
    _wheelObservedDt = 0;
    _flingNominalDt = 1 / _hz;
    _flingDebt = 0;
    _tailDeceleration = 0;
    _flingPeriod = _flingNominalDt;
    _roundingError = 0;
    _releaseLead = 0;
    _flingSpeed = 0;
    _flingLastMicros = null;
    _flingFrameCount = 0;
    final activity = _OwnFlingScrollActivity(this, ignorePointer: false);
    _flingActivity = activity;
    beginActivity(activity);
    _flingTicker = context.vsync.createTicker(_onOwnFlingTick)..start();
  }

  void _startOwnFling(double velocity) {
    _stopOwnFling();
    if (!hasPixels) {
      goIdle();
      return;
    }
    final rate = _refreshRate();
    _hz = rate.isFinite && rate >= 30 ? rate : 60;
    _isWheelFling = false;
    _wheelRemaining = 0;
    _wheelObservedDt = 0;
    _flingNominalDt = 1 / _hz;
    _flingDebt = 0;
    _tailDeceleration = 0;
    _flingPeriod = _flingNominalDt;
    // Convert the remaining drag distance into time at the release speed.
    // The last pointer batch can be a fraction of a frame. Treating it as
    // one whole frame used to brake the strip for 2-3 frames after lift-off.
    _releaseLead = 0;
    if (velocity.abs() >= _SnapStopScrollPhysics.snapStopVelocity &&
        _motion.remaining * velocity <= 0) {
      _releaseLead = -_motion.remaining / velocity;
      // At a lower presentation cadence a steady drag can cover more
      // distance per frame than velocity / refreshRate. Starting at the
      // nominal period would brake for one frame at lift. Seed the existing
      // period ramp from the smallest of three same-direction steps. This
      // changes only how fast we traverse the simulation, not its endpoint.
      if (_recentSteps.length == _recentWindow &&
          velocity.abs() > 2 * _SnapStopScrollPhysics.snapStopVelocity) {
        var period = 2 * _flingNominalDt;
        for (final step in _recentSteps) {
          period = math.min(period, step / velocity);
        }
        _flingPeriod = math.max(_flingNominalDt, period);
      }
      _motion.reset();
    }
    _flingSpeed = velocity;
    _flingLastMicros = null;
    _flingFrameCount = 0;
    final activity = _OwnFlingScrollActivity(this, ignorePointer: true);
    _flingActivity = activity;
    beginActivity(activity);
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
    if (_isWheelFling) {
      final nominal = _flingNominalDt.clamp(1 / 240, 1 / 50);
      final double dt;
      if (last == null) {
        dt = nominal;
      } else {
        final raw = (micros - last) / 1000000.0;
        dt = raw > 0 ? raw.clamp(0.002, 0.034) : nominal;
        _wheelObservedDt =
            _wheelObservedDt == 0 ? dt : _wheelObservedDt * 0.7 + dt * 0.3;
      }
      final omega = _wheelOmega();
      final x0 = -_wheelRemaining;
      final v0 = _flingSpeed;
      final e = math.exp(-omega * dt);
      final c2 = v0 + omega * x0;
      final x1 = (x0 + c2 * dt) * e;
      final v1 = (v0 - omega * c2 * dt) * e;
      var frameDelta = x1 - x0;
      _wheelRemaining = -x1;
      _flingSpeed = v1;

      final dpr = _devicePixelRatio();
      final settleEps = dpr.isFinite && dpr > 0 ? 0.5 / dpr : 0.25;
      final settled =
          _wheelRemaining.abs() <= settleEps && _flingSpeed.abs() < 20;
      if (settled) {
        frameDelta += _wheelRemaining;
        _wheelRemaining = 0;
        _flingSpeed = 0;
      }

      final before = pixels;
      final target = before + frameDelta;
      final bounded = target.clamp(minScrollExtent, maxScrollExtent);
      if (bounded != before) setPixels(bounded);
      _roundingError = 0;
      if (_traceFling) _recordOwnFlingFrame(pixels - before, dt, _flingSpeed);
      if (target != bounded || settled) {
        _stopOwnFling();
        goIdle();
      }
      return;
    }
    var dt = last == null ? _flingNominalDt : (micros - last) / 1000000.0;
    if (dt <= 0 || dt > 0.05) dt = _flingNominalDt;
    final rawDt = dt;
    // A single late tick must not double the visible step. Repay small
    // timing errors over subsequent ticks, ignoring time spent suspended.
    // A sustained cadence change (e.g. 144 -> 72 Hz) needs its own period.
    if (ReaderJitterProbe.flag('dtclamp', fallback: true)) {
      final nominal = _flingNominalDt;
      // A third late tick used to jump straight from 1.08x to 2x.
      // Follow sustained cadence changes without a discontinuous switch.
      final elapsed = dt + _flingDebt;
      final desired = (dt + _flingDebt * 0.025).clamp(
        nominal * 0.94, nominal * 2.5,
      );
      dt = desired.clamp(_flingPeriod * 0.95, _flingPeriod * 1.02);
      _flingPeriod = dt;
      _flingDebt = (elapsed - dt).clamp(-nominal, nominal);
    }
    final speed = _flingSpeed;
    final before = pixels;
    // Only pointer input is batched. The analytic fling already has a
    // continuous velocity. Integrate a partial tick across the hand-off.
    final drainDrag = _motion.pending;
    var step = drainDrag ? _motion.advance(_hz) : 0.0;
    if (!drainDrag && speed != 0) {
      final lead = math.min(dt, _releaseLead);
      _releaseLead -= lead;
      final elapsed = dt - lead;
      const cutoff = _SnapStopScrollPhysics.snapStopVelocity;
      if (speed.abs() > 2 * cutoff || elapsed <= 0) {
        final decay = math.exp(-_flingFriction * elapsed);
        step -= speed * (lead + (1 - decay) / _flingFriction);
        _flingSpeed = speed * decay;
      } else {
        // The previous exponential stopped dead at 60 logical px/s. At
        // twice that speed a constant deceleration matches the exponential's
        // derivative and remaining distance, yet reaches zero continuously.
        if (_tailDeceleration == 0) {
          final start = before - _roundingError + speed * lead;
          final remaining = math.max(
            (speed.abs() - cutoff) / _flingFriction,
            speed.abs() * 0.04,
          );
          final end = start + speed.sign * remaining;
          final ratio = _devicePixelRatio();
          _tailEnd = ratio.isFinite && ratio > 0
              ? (end * ratio).roundToDouble() / ratio
              : end;
          if ((_tailEnd - start) * speed <= 0) _tailEnd = end;
          _tailDeceleration = speed * speed / (2 * (_tailEnd - start));
        }
        final next = speed - _tailDeceleration * elapsed;
        if (speed * next <= 0) {
          step = before - _roundingError - _tailEnd;
          _flingSpeed = 0;
        } else {
          step -= speed * lead + (speed + next) * 0.5 * elapsed;
          _flingSpeed = next;
        }
      }
    }
    final target = before - (step + _roundingError);
    final bounded = target.clamp(minScrollExtent, maxScrollExtent);
    if (bounded != before) setPixels(bounded);
    _roundingError = pixels - bounded;
    if (_traceFling) _recordOwnFlingFrame(pixels - before, rawDt, speed);
    if (target != bounded || (_flingSpeed == 0 && !_motion.pending)) {
      _stopOwnFling();
      goIdle();
    }
  }

  static final _traceFling = ReaderJitterProbe.flag('relprobe', fallback: false);

  int _flingSummaryLogs = 0;

  void _stopOwnFling() {
    final ticker = _flingTicker;
    _flingTicker = null;
    _flingActivity = null;
    _flingSpeed = 0;
    _flingLastMicros = null;
    _isWheelFling = false;
    _wheelRemaining = 0;
    _wheelObservedDt = 0;
    _tailDeceleration = 0;
    if (ticker == null) return;
    _motion.reset();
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
      // An isolated late drag tick has already had its distance spread
      // across frames. Do not slow the release a second time.
      time += _recentDts[i].clamp(0.85 / _hz, 1.12 / _hz);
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
  /// start. Capping near the measured speed keeps the take-off continuous while still letting a
  /// real flick carry (the filter means the picture trails the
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
    final cap = picture.abs() * 1.07 + 12;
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
  _OwnFlingScrollActivity(super.delegate, {this.ignorePointer = true});

  final bool ignorePointer;

  @override
  bool get isScrolling => true;

  @override
  bool get shouldIgnorePointer => ignorePointer;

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
    if (d is _PixelSnappedScrollPosition && identical(d._flingActivity, this)) {
      d._stopOwnFling();
    }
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
/// after its own ready callback. Hold an on-screen replacement until idle.
class ReaderPageLayers extends StatefulWidget {
  const ReaderPageLayers({
    super.key,
    required this.page,
    required this.base,
    required this.sharpKind,
    required this.initiallyReady,
    required this.sharpIdentity,
    required this.sharpBuilder,
    this.snapWhen,
    this.deferWhile,
  });

  final int page;
  final Widget base;
  final ReaderSharpLayerKind? sharpKind;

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
  final ValueListenable<bool>? Function()? deferWhile;

  bool get hasSharp => sharpKind != null;

  @override
  State<ReaderPageLayers> createState() => _PageLayersState();
}

class _PageLayersState extends State<ReaderPageLayers> {
  bool _baseVisible = true;
  bool _instant = true;
  int _revealRequest = 0;
  ValueListenable<bool>? _waitingForIdle;
  void Function(List<FrameTiming>)? _revealCallback;

  @override
  void initState() {
    super.initState();
    if (widget.hasSharp && widget.initiallyReady) _revealAfterRaster();
  }

  @override
  void didUpdateWidget(covariant ReaderPageLayers oldWidget) {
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
    _waitingForIdle?.removeListener(_reveal);
    _waitingForIdle = null;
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
    final moving = widget.deferWhile?.call();
    if (moving != null && moving.value) {
      _waitingForIdle = moving;
      moving.addListener(_reveal);
      return;
    }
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
    // A bitmap can post its ready callback in the same frame that the
    // underlying slot is recycled. Only reveal the copy that scheduled it.
    final request = _revealRequest;
    final sharp = widget.hasSharp
        ? widget.sharpBuilder(() {
            if (request == _revealRequest) _onSharpReady();
          })
        : null;
    if (!_baseVisible && sharp != null && ReaderJitterProbe.flag('sharpTrace', fallback: false)) {
      final slot = sharp is PageTextureView ? sharp.slot : null;
      Log.info('ReaderSharp', 'shown page=${widget.page} kind=${widget.sharpKind?.name} '
          'texture=${slot?.width}x${slot?.height}');
    }
    // Gallery pages can be replaced by a fully decoded final bitmap.
    // In a continuous strip keep the raw element under the same parents
    // across arrivals and evictions. Reparenting it discards its texture,
    // image stream and any pending row-height correction.
    if (sharp == null && widget.deferWhile == null) {
      // `noclip=on` A/B: is the per-page ClipRect worth a layer?
      if (ReaderJitterProbe.flag('noclip', fallback: false)) return widget.base;
      return ClipRect(child: widget.base);
    }
    return ClipRect(
      child: Stack(
        alignment: Alignment.topCenter,
        children: [
          if (sharp != null) Positioned.fill(child: IgnorePointer(child: sharp)),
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
    required this.pairPage,
    required this.stampOf,
    required this.builder,
  });

  /// The page number this entry shows, used to tell its own landing apart
  /// from a landing somewhere else in the window.
  final int page;

  final int pairPage;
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
    final landed = AcnetUpscaler.instance.landedPage;
    if (landed != _page && landed != widget.pairPage) return;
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
    // SingleTickerProviderStateMixin resets muted when TickerMode changes.
    // Start only on actual motion so a disabled smoother schedules no frames.
    _ticker = createTicker(_onTick);
  }

  @override
  void dispose() {
    _ticker.dispose();
    _shift.dispose();
    super.dispose();
  }

  void _wake() {
    _idleFrames = 0;
    if (_ticker.isActive) return;
    _lastPixels = null;
    _lastStamp = Duration.zero;
    _velocity = 0;
    _ticker.start();
  }

  void _reset(double pixels) {
    _smooth = pixels;
    _velocity = 0;
    if (_shift.value != 0) _shift.value = 0;
  }

  void _onTick(Duration stamp) {
    if (!mounted) return;
    final controller = widget.controller;
    if (!controller.hasClients) {
      _ticker.stop();
      return;
    }
    final actual = controller.position.pixels;
    final previous = _lastPixels;
    final dt = _lastStamp == Duration.zero
        ? 0.0
        : (stamp - _lastStamp).inMicroseconds / 1000000.0;
    _lastStamp = stamp;
    _lastPixels = actual;
    if (previous == null || dt <= 0 || dt > 0.05) {
      _reset(actual);
      if (previous == actual && ++_idleFrames > 12) _ticker.stop();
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
        _ticker.stop();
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
