library;

import 'dart:async';
import 'package:venera/foundation/download_cbz.dart';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'dart:ui' show FramePhase;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:photo_view/photo_view.dart';
import 'package:photo_view/photo_view_gallery.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:venera/components/components.dart';
import 'package:venera/components/custom_slider.dart';
import 'package:venera/components/rich_comment_content.dart';
import 'package:venera/components/window_frame.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/app_page_route.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/adaptive_reading.dart';
import 'package:venera/foundation/auto_page_turning.dart';
import 'package:venera/foundation/cache_manager.dart';
import 'package:venera/foundation/chapter_duplicates.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/comic_state_repository.dart';
import 'package:venera/foundation/comic_type.dart';
import 'package:venera/foundation/consts.dart';
import 'package:venera/foundation/double_page_merge.dart';
import 'package:venera/foundation/eink_screen.dart';
import 'package:venera/foundation/favorites.dart';
import 'package:venera/foundation/gallery_layout.dart';
import 'package:venera/foundation/gallery_page_shifts.dart';
import 'package:venera/foundation/global_state.dart';
import 'package:venera/foundation/history.dart';
import 'package:venera/foundation/reading_widget.dart';
import 'package:venera/foundation/image_enhance/acnet_upscaler.dart';
import 'package:venera/foundation/image_header_size.dart';
import 'package:venera/pages/reader/banded_page.dart';
import 'package:venera/pages/reader/banded_raw_image.dart';
import 'package:venera/foundation/image_enhance_shader.dart';
import 'package:venera/foundation/image_warmup.dart';
import 'package:venera/foundation/reader_texture.dart';
import 'package:venera/foundation/reader_raw_texture.dart';
import 'package:venera/foundation/reader_page_preview.dart';
import 'package:venera/foundation/reader_tap_zones.dart';
import 'package:venera/foundation/image_provider/base_image_provider.dart';
import 'package:venera/foundation/image_provider/cached_image.dart';
import 'package:venera/foundation/image_provider/reader_image.dart';
import 'package:venera/foundation/image_translation/translation_config.dart';
import 'package:venera/foundation/image_translation/translation_models.dart';
import 'package:venera/foundation/image_translation/translation_service.dart';
import 'package:venera/foundation/image_translation/translation_types.dart';
import 'package:venera/foundation/local.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/foundation/perf_probe.dart';
import 'package:venera/foundation/reader_jitter_probe.dart';
import 'package:venera/foundation/read_later.dart';
import 'package:venera/foundation/reading_statistics.dart';
import 'package:venera/foundation/res.dart';
import 'package:venera/foundation/shortcuts.dart';
import 'package:venera/foundation/wide_page_split.dart';
import 'package:venera/features/webdav_library/webdav_library_source.dart';
import 'package:venera/network/download.dart';
import 'package:venera/network/image_load_queue.dart';
import 'package:venera/network/images.dart';
import 'package:venera/pages/comic_details_page/comic_page.dart';
import 'package:venera/pages/reader/auto_page_turning_button.dart';
import 'package:venera/pages/reader/auto_scroll_activity.dart';
import 'package:venera/pages/reader/continuous_page_turn_coordinator.dart';
import 'package:venera/pages/reader/reader_drag_motion.dart';
import 'package:venera/pages/reader/night_mode_button.dart';
import 'package:venera/pages/reader/shader_image.dart';
import 'package:venera/pages/settings/settings_page.dart';
import 'package:venera/utils/clipboard_image.dart';
import 'package:venera/utils/data_sync.dart';
import 'package:venera/utils/ext.dart';
import 'package:venera/utils/file_type.dart';
import 'package:venera/utils/io.dart';
import 'package:venera/utils/memory_info.dart';
import 'package:venera/utils/tags_translation.dart';
import 'package:venera/utils/translations.dart';
import 'package:venera/utils/volume.dart';
import 'package:window_manager/window_manager.dart';
import 'package:battery_plus/battery_plus.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';

part 'scaffold.dart';

part 'images.dart';

part 'gallery_mode.dart';

part 'continuous_mode.dart';

part 'gesture.dart';

part 'comic_image.dart';

part 'remote_size_prefetch.dart';

part 'raw_page_image.dart';

part 'loading.dart';
part 'cloud_continuation.dart';

part 'chapters.dart';

part 'chapter_comments.dart';

@visibleForTesting
SystemUiMode resolveReaderSystemUiMode(bool showSystemStatusBar) {
  return showSystemStatusBar ? SystemUiMode.edgeToEdge : SystemUiMode.immersive;
}

@visibleForTesting
Future<void> applyReaderSystemUiMode(bool showSystemStatusBar) {
  return SystemChrome.setEnabledSystemUIMode(
    resolveReaderSystemUiMode(showSystemStatusBar),
  );
}

/// Reader-only orientation lock, cycled by the bottom bar's toggle:
/// null (follow the device) -> portrait -> landscape -> null.
@visibleForTesting
bool? nextReadingOrientation(bool? current) => switch (current) {
  null => false,
  false => true,
  _ => null,
};

/// Preferred orientations for a reader orientation lock. The unlocked state
/// resolves to the empty list, not [DeviceOrientation.values]: the latter forces
/// all four orientations on, overriding both the device's own rotation lock and
/// the platform manifest (which excludes upside-down portrait on phones). The
/// empty list is what hands control back, so leaving the reader restores
/// whatever the rest of the app already had.
@visibleForTesting
List<DeviceOrientation> resolveReadingOrientations(bool? rotation) =>
    switch (rotation) {
      false => const [
        DeviceOrientation.portraitUp,
        DeviceOrientation.portraitDown,
      ],
      true => const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ],
      _ => const <DeviceOrientation>[],
    };

/// How the page content moves when a gallery turns [forward]; null outside
/// gallery modes.
@visibleForTesting
RippleSweep? galleryRippleSweep(ReaderMode mode, {required bool forward}) {
  final sweep = switch (mode) {
    ReaderMode.galleryLeftToRight => RippleSweep.leftward,
    ReaderMode.galleryRightToLeft => RippleSweep.rightward,
    ReaderMode.galleryTopToBottom => RippleSweep.upward,
    _ => null,
  };
  return forward ? sweep : sweep?.opposite;
}

extension _ReaderContext on BuildContext {
  _ReaderState get reader => findAncestorStateOfType<_ReaderState>()!;

  _ReaderScaffoldState get readerScaffold =>
      findAncestorStateOfType<_ReaderScaffoldState>()!;
}

class Reader extends StatefulWidget {
  const Reader({
    super.key,
    required this.type,
    required this.cid,
    required this.name,
    required this.chapters,
    required this.history,
    this.storedTranslations,
    this.initialPage,
    this.initialChapter,
    this.initialChapterGroup,
    required this.author,
    required this.tags,
  });

  final ComicType type;

  final String author;

  final List<String> tags;

  final String cid;

  final String name;

  final ComicChapters? chapters;

  /// Starts from 1, invalid values equal to 1
  final int? initialPage;

  /// Starts from 1, invalid values equal to 1
  final int? initialChapter;

  /// Starts from 1, invalid values equal to 1
  final int? initialChapterGroup;

  final History history;

  /// Chapter ids mapped to the exact saved language/engine prefix.
  /// Opening the translation library never authorizes new API requests.
  final Map<String,String>? storedTranslations;

  @override
  State<Reader> createState() => _ReaderState();
}

class _ReaderState extends State<Reader>
    with
        _ReaderLocation,
        _ReaderWindow,
        _VolumeListener,
        _ImagePerPageHandler,
        _AutoPageTurner,
        WidgetsBindingObserver,
        RouteAware {
  // Keep one route, window and reading session across cloud titles.
  Reader? _continuedBook;
  Reader get book => _continuedBook ?? widget;
  Future<_CloudOpening?>? _nextOpening;
  _CloudOpening? _openingCover;
  bool _switchingBook = false;

  @override
  bool toNextChapter() {
    if (visibleChapterFrom(chapter, 1) == null) return _advanceCloud();
    return super.toNextChapter();
  }

  @override
  bool toNextPage() => super.toNextPage() ||
      (page >= totalPages && _advanceCloud());

  dynamic effectiveSetting(String key) =>
      appdata.settings.getReaderSetting(cid, type.sourceKey, key);

  int get preloadCount {
    final value = effectiveSetting('preloadImageCount');
    return value is num && value.isFinite ? value.round().clamp(1, 16) : 4;
  }

  // Explicit settings and page-source changes invalidate memoized widgets.
  // Scroll notifications only update the scaffold.
  int _contentRevision = 0;

  @override
  void update() {
    setState(() => _contentRevision++);
  }

  /// The maximum page number for images only (excluding chapter comments page).
  /// This is used for display purposes and history recording.
  @override
  int get maxPage {
    if (images == null) return 1;
    return galleryLayout.screenCount;
  }

  /// Total pages including chapter comments page (used for internal page control).
  @override
  int get totalPages {
    var pages = maxPage;
    if (_shouldShowChapterCommentsAtEnd) pages++;
    return pages;
  }

  /// Whether the current page is the chapter comments page.
  @override
  bool get isOnChapterCommentsPage {
    return _shouldShowChapterCommentsAtEnd && page > maxPage;
  }

  bool get _shouldShowChapterCommentsAtEnd {
    if (mode != ReaderMode.galleryLeftToRight &&
        mode != ReaderMode.galleryRightToLeft) {
      return false;
    }
    return showChapterCommentsAtEnd;
  }

  bool get showChapterCommentsAtEnd {
    if (book.chapters == null) return false;
    var source = ComicSource.find(type.sourceKey);
    if (source?.chapterCommentsLoader == null) return false;
    return effectiveSetting('showChapterComments') == true &&
        (mode.isContinuous ||
            effectiveSetting('showChapterCommentsAtEnd') == true);
  }

  @override
  ComicType get type => book.type;

  @override
  String get cid => book.cid;

  @override
  String get eid => book.chapters?.ids.elementAtOrNull(chapter - 1) ?? '0';

  @override
  List<String>? images;

  @override
  late ReaderMode mode;

  AdaptiveReadingLayout? _adaptiveLayout;

  ReaderMode get _preferredMode {
    if (effectiveSetting('adaptiveReading') == true) {
      if (_adaptiveLayout == AdaptiveReadingLayout.strip) {
        return ReaderMode.continuousTopToBottom;
      }
      if (_adaptiveLayout == AdaptiveReadingLayout.paged) {
        return ReaderMode.fromKey(effectiveSetting('adaptivePagedMode'));
      }
    }
    return ReaderMode.fromKey(effectiveSetting('readerMode'));
  }

  void _refreshReadingMode() {
    final image =
        _openingImage ?? (images == null ? page : pageImageRange.$1 + 1);
    _openingImage = image;
    mode = _preferredMode;
    // Adaptive layout can change a scrolling strip into a paged gallery.
    // The previous scroll activity is disposed with the strip.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && autoPageTurning) _syncAutoTurn(restartCountdown: true);
    });
    _layout = null;
    initImagesPerPage(image);
    // Remount once, including seamless reading, at the same source image.
    chapterJumpNonce++;
    update();
  }

  @override
  bool get isPortrait {
    final size = MediaQuery.sizeOf(context);
    return size.height - WindowReaderViewport.inset(context) >= size.width;
  }

  History? history;

  @override
  bool isLoading = false;

  var focusNode = FocusNode();

  /// Lives here rather than in the gallery so the refresh interval keeps
  /// counting across chapters, which remount the gallery.
  final _einkRefresher = EinkRefresher();

  @override
  bool get _flashesNextTurn => _einkRefresher.flashesNextTurn;

  /// Last (chapter, page) a gallery came to rest on.
  (int, int)? _settledPosition;

  /// Counts a turn only when the resting position actually changed: a remount
  /// on the same page or a bounce back at a chapter edge is not a turn.
  void _onGallerySettled(int settledPage) {
    final position = (chapter, settledPage);
    final previous = _settledPosition;
    _settledPosition = position;
    if (previous != null && previous != position) {
      _einkRefresher.onPageSettled();
    }
  }

  final ReadingTimeTracker _readingTimeTracker = ReadingTimeTracker();
  Timer? _readingCheckpointTimer;
  @override
  PageRoute<dynamic>? _readingRoute;
  @override
  bool _readerRouteVisible = false;
  late int _enhancementSession;
  final _translationSession = ReaderTranslationSession();
  bool _appIsForeground = true;
  bool _readingStatisticsChanged = false;

  // TEMPORARY: frame timing probe. Logs one line per ~90 frames so the real
  // jank can be read from logs.txt instead of guessing from a manual
  // `dumpsys gfxinfo` snapshot that may not cover the reported session.
  final List<FrameTiming> _frameTimings = [];
  int _loggedJanky = 0;

  /// Frames whose UI-thread work alone exceeded most of a 144 Hz budget, and
  /// the worst one. Cumulative, so an A/B comparison is a single number
  /// instead of a distribution of window p90s.
  int _slowBuilds = 0;
  int _peakBuild = 0;
  FrameTiming? _lastFrameTiming;
  // TEMPORARY: a slow frame whose raster thread was idle at its vsync but whose
  // build did not start for tens of ms means the delay happened before build.
  // This watchdog says whether the Dart isolate itself was blocked at that
  // moment (GC or long native work) or was free (the engine simply had not
  // begun the frame yet). 4 ms ticks stay far below the 6.94 ms frame budget.
  final Stopwatch _uiWatch = Stopwatch()..start();
  Timer? _uiWatchTimer;
  int _uiWatchLastUs = 0;
  final List<int> _uiStalls = [];

  /// Resident set in MB, read only when a stall is reported. A heap event
  /// (long young-gen scavenge, a multi-MB page buffer landing) shows up as a
  /// step here; a blocked syscall leaves it flat.
  int get _rssMb {
    try {
      return ProcessInfo.currentRss ~/ (1024 * 1024);
    } catch (_) {
      return -1;
    }
  }

  /// Peak resident set since process start, in MB. A freeze whose peak sits far
  /// above the current value is the stop-the-world signature: the heap grew,
  /// the collector ran, and the RSS has since come back down.
  int get _peakRssMb {
    try {
      return ProcessInfo.maxRss ~/ (1024 * 1024);
    } catch (_) {
      return -1;
    }
  }

  void _startTimingProbe() {
    SchedulerBinding.instance.addTimingsCallback(_reportFrameTimings);
    _uiWatchLastUs = _uiWatch.elapsedMicroseconds;
    _uiWatchTimer = Timer.periodic(const Duration(milliseconds: 4), (_) {
      final now = _uiWatch.elapsedMicroseconds;
      final gap = now - _uiWatchLastUs;
      _uiWatchLastUs = now;
      if (gap > 10000) {
        _uiStalls.add((gap / 1000).round());
        // 10 ms is the counting threshold, but it is also the noise floor: a
        // 4 ms tick that lands either side of a 6.94 ms frame straddles ~11 ms
        // without anything being blocked. The 4.38.2 log was 96 stalls of
        // 11-16 ms, every one of them reporting the span that had just
        // finished (since=0), which is the signature of that straddle rather
        // than of a freeze. Only report well past it.
        if (gap > 20000) {
          // The frame log can only say "this frame started late"; it cannot
          // say what held the isolate. This line is the other half: `mark`
          // names the span that finished last and how long ago, so the
          // blocking call sits between that checkpoint and now. `rss`
          // separates a heap event from a blocked syscall, and `phase` tells a
          // frame that was scheduled but not run (isolate blocked) from a
          // window where nothing was scheduled at all (engine idle).
          final binding = WidgetsBinding.instance;
          final cache = PaintingBinding.instance.imageCache;
          Log.info(
            'ReaderStall',
            'ms=${(gap / 1000).round()} ${PerfProbe.nowDoing()} rss=$_rssMb '
                'peak=$_peakRssMb '
                'img=${cache.currentSizeBytes ~/ (1024 * 1024)}MB/'
                '${cache.currentSize} '
                'phase=${binding.schedulerPhase.name} '
                'scheduled=${binding.hasScheduledFrame} '
                'transient=${binding.transientCallbackCount}',
          );
        }
      }
    });
  }

  void _reportFrameTimings(List<FrameTiming> timings) {
    _frameTimings.addAll(timings);
    if (_frameTimings.length < 90) return;
    final total = <int>[];
    final build = <int>[];
    final raster = <int>[];
    final overhead = <int>[];
    final idle = <int>[];
    var janky = 0;
    var missed = 0;
    var lateRaster = 0;
    var lateUi = 0;
    for (var i = 0; i < _frameTimings.length; i++) {
      final t = _frameTimings[i];
      final prev = i == 0 ? _lastFrameTiming : _frameTimings[i - 1];
      final ms = t.totalSpan.inMicroseconds / 1000;
      int at(FramePhase p) => t.timestampInMicroseconds(p);
      final overheadMs =
          (at(FramePhase.buildStart) - at(FramePhase.vsyncStart)) / 1000;
      final idleMs =
          (at(FramePhase.rasterStart) - at(FramePhase.buildFinish)) / 1000;
      // Positive when the *previous* frame was still being rasterized at the
      // moment this frame's vsync arrived. If that lines up with the overhead,
      // the engine deferred our frame because the raster/present side was
      // behind; if it is negative the raster thread was idle and the delay
      // happened on the UI thread or in vsync delivery.
      final prevRasterMs = prev == null
          ? 0.0
          : (prev.timestampInMicroseconds(FramePhase.rasterFinish) -
                    at(FramePhase.vsyncStart)) /
                1000;
      final vsyncGapMs = prev == null
          ? 0.0
          : (at(FramePhase.vsyncStart) -
                    prev.timestampInMicroseconds(FramePhase.vsyncStart)) /
                1000;
      if (ms > 12) {
        // Split the frame into the four spans that add up to totalSpan, so a
        // slow frame says *where* the time went instead of only how much:
        // vsyncOverhead = vsync fired but our frame had not begun,
        // build = UI thread work, idle = UI finished but raster had not
        // started, raster = raster thread work.
        if (prevRasterMs > 0) {
          lateRaster++;
        } else {
          lateUi++;
        }
        Log.info(
          'ReaderFrames',
          'slow ${ms.round()}ms build=${(t.buildDuration.inMicroseconds / 1000).round()} '
              'raster=${(t.rasterDuration.inMicroseconds / 1000).round()} '
              'overhead=${overheadMs.round()} idle=${idleMs.round()} page=$page '
              'prevRaster=${prevRasterMs.round()} vsyncGap=${vsyncGapMs.round()} '
              'doing=${PerfProbe.nowDoing()} '
              '${PerfProbe.takeHits()} ${PerfProbe.take()}',
        );
      }
      total.add(ms.round());
      if (ms > 16) janky++;
      // Same criterion as the platform's "Janky frames (legacy)" counter: the
      // frame took longer than one refresh interval, so it missed its vsync.
      // 1000/144 = 6.94 ms on the tablet.
      if (ms > 1000 / 144) missed++;
      final buildMs = (t.buildDuration.inMicroseconds / 1000).round();
      // `build90` is a p90, so it reads 1 ms on every window and hides exactly
      // the frames worth studying: the page-entry ones are ~2% of frames, which
      // is the p99 tail. These two are cumulative for the whole session, so an
      // A/B run of a few hundred frames gives one comparable number each.
      if (buildMs >= 6) _slowBuilds++;
      if (buildMs > _peakBuild) _peakBuild = buildMs;
      build.add(buildMs);
      raster.add((t.rasterDuration.inMicroseconds / 1000).round());
      overhead.add(overheadMs.round());
      idle.add(idleMs.round());
    }
    total.sort();
    build.sort();
    raster.sort();
    overhead.sort();
    idle.sort();
    int p(List<int> v, double f) =>
        v[(v.length * f).clamp(0, v.length - 1).toInt()];
    _loggedJanky += janky;
    Log.info(
      'ReaderFrames',
      'frames=${total.length} janky=$janky missed=$missed '
          'totalJanky=$_loggedJanky '
          'p50=${p(total, 0.5)} p90=${p(total, 0.9)} p99=${p(total, 0.99)} '
          'build90=${p(build, 0.9)} raster90=${p(raster, 0.9)} '
          'buildN6=$_slowBuilds buildMax=$_peakBuild ${PerfProbe.takeUi()} '
          'overhead90=${p(overhead, 0.9)} idle90=${p(idle, 0.9)} '
          'lateRaster=$lateRaster lateUi=$lateUi '
          'uiStalls=${_uiStalls.length} '
          'uiStallMs=[${_uiStalls.take(12).join(",")}] '
          'perf=${PerfProbe.take()} '
          'paused=${AcnetUpscaler.busy}',
    );
    _uiStalls.clear();
    _lastFrameTiming = _frameTimings.last;
    _frameTimings.clear();
  }

  @override
  void initState() {
    DownloadCbz.readers[this]=()=>(cid,type);
    HistoryManager.readerActive = true;
    WidgetsBinding.instance.addObserver(this);
    // Phase timing for the frame log: a transient callback marks the frame's
    // start, a post-frame callback marks its end, and [_PhaseProbe] marks where
    // layout sits in between. `phase=on` keeps a frame requested at all times,
    // which is fine for a measurement run and wrong for normal use.
    if (ReaderJitterProbe.flag('phase', fallback: false)) {
      PerfProbe.onSlowFrame = (uiUs, trail) => Log.info(
        'ReaderSlowUi',
        'ui=${uiUs ~/ 1000} page=$page $trail',
      );

      void tick(Duration _) {
        if (!mounted) return;
        PerfProbe.beginFrame();
        WidgetsBinding.instance.addPostFrameCallback((_) => PerfProbe.frameEnded());
        SchedulerBinding.instance.scheduleFrameCallback(tick);
      }

      SchedulerBinding.instance.scheduleFrameCallback(tick);
    }
    // Queue priority is process-wide: a reader opened in gallery mode must not
    // inherit the chapter the previous continuous reader left behind, or every
    // gallery page whose chapter does not match would be demoted to preload.
    ImageLoadQueue.noteVisible(null, 0);
    // An enhanced page lands asynchronously; rebuilding swaps in the sharp
    // copy through the provider key (see ReaderImageProvider.enhanceStamp).
    AcnetUpscaler.instance.landingTick.addListener(_onPageEnhanced);
    _enhancementSession = AcnetUpscaler.instance.beginReaderSession();
    // Page-size memory is per reader session: a reused image key from an old
    // reader must not decide the new reader's grouping before it decodes.
    ComicImage.clear();
    ReaderPagePreviewCache.instance.clear();
    // 开章后先让 GPU 空一下（见 AcnetUpscaler.holdAfterOpen 的注释）。
    if (AcnetUpscaler.instance.isEnabled) {
      AcnetUpscaler.holdAfterOpen();
    }
    // The C2 pool has to exist before the first page lands, otherwise every
    // page upscaled while the pool is empty falls back to the bitmap path.
    // Creating it after the first frame keeps six EGL targets out of the frame
    // that lays the reader out, which is where the opening 1~2% came from.
    if (AcnetUpscaler.instance.isEnabled) {
      // Only the initial allocation: the native pool grows each slot to the
      // full 2x page when the first result is published. There is no display
      // width cap here.
      final view = WidgetsBinding.instance.platformDispatcher.views.first;
      final pageWidth = view.physicalSize.width.round();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            !AcnetUpscaler.instance.ownsSession(_enhancementSession)) {
          return;
        }
        unawaited(
          AcnetUpscaler.instance.preparePageTextures(
            pageWidth,
            (pageWidth * 1.58).round(),
          ),
        );
      });
    }
    // The 4 ms watchdog must not compete with input in normal reading.
    if (PerfProbe.enabled || ReaderJitterProbe.flag('timings', fallback: false)) {
      _startTimingProbe();
    }
    // The first native-GPU page costs a one-off device setup, so ask for it
    // while the chapter list is still arriving rather than letting it stall
    // whichever page happens to be on screen.
    Future.delayed(const Duration(milliseconds: 600), () {
      if (mounted) AcnetUpscaler.instance.warmup();
    });
    _appIsForeground =
        WidgetsBinding.instance.lifecycleState == null ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    page = book.initialPage ?? 1;
    if (page < 1) {
      page = 1;
    }
    chapter = book.initialChapter ?? 0;
    final group = book.initialChapterGroup;
    final chapters = book.chapters;
    if (chapter < 1) {
      chapter = chapterOrder.firstOrNull ?? 1;
    } else if (group != null && chapters != null && group > 1 && group <= chapters.groupCount) {
      for (int i = 0; i < group - 1; i++) {
        chapter += chapters.getGroupByIndex(i).length;
      }
    }
    // History may outlive a source's grouping or even its last few chapters.
    if (chapter > maxChapter) {
      chapter = chapterOrder.firstOrNull ?? 1;
      page = 1;
    }
    _openingImage = page;
    // mode = ReaderMode.fromKey(appdata.settings['readerMode']);
    mode = ReaderMode.fromKey(
      appdata.settings.getReaderSetting(cid, type.sourceKey, 'readerMode'),
    );
    history = book.history;
    _applyBookSettings();
    setImageCacheSize();
    ImageTranslationService.instance.addListener(_onPageTranslated);
    super.initState();
  }

  void _applyBookSettings() {
    final cid = this.cid;
    final type = this.type;
    final showSystemStatusBar =
        appdata.settings.getReaderSetting(
          cid,
          type.sourceKey,
          'showSystemStatusBar',
        ) ==
        true;
    applyReaderSystemUiMode(showSystemStatusBar);
    if (appdata.settings.getReaderSetting(
      cid,
      type.sourceKey,
      'enableTurnPageByVolumeKey',
    )) {
      handleVolumeEvent();
    }
    Future.delayed(const Duration(milliseconds: 200), () {
      LocalFavoritesManager().onRead(cid, type);
      // Opening the reader is the point the comic stops being "later" — history
      // tracks it from here on.
      if (appdata.settings['autoRemoveFromReadLater'] == true &&
          ReadLaterManager().isExist(cid, type)) {
        ReadLaterManager().remove(cid, type);
      }
    });
  }

  /// When on, the reader shows original (untranslated) images even though
  /// translation is enabled — a temporary, session-only toggle so the reader
  /// can check the source art without turning translation off in settings.
  bool showOriginalPages = false;
  bool useStoredTranslations = true;
  Map<String,String>? get libraryScopes => useStoredTranslations && cid == widget.cid
      ? widget.storedTranslations : null;
  bool get translationEnabled => libraryScopes != null ||
      ImageTranslationService.isEnabledForComic(cid, type.sourceKey);
  bool get showsTranslation => !showOriginalPages && translationEnabled;
  String translationPageKey(String chapterId,int index) {
    final stored=libraryScopes?[chapterId];
    return stored == null
        ? ImageTranslationService.cacheKeyFor(type.comicSource?.key,cid,chapterId,index)
        : '${stored}p$index@';
  }
  int translationRetry = 0;

  void toggleShowOriginalPages() {
    showOriginalPages = !showOriginalPages;
    // Each variant has its own provider identity. Keep the other frame warm.
    if (mounted) update();
  }

  /// A background page translation finished: rebuild so the affected page's
  /// provider identity changes and the translated image swaps in.
  void _onPageTranslated() {
    if (mounted) update();
  }

  bool _isInitialized = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route is PageRoute<dynamic> && route != _readingRoute) {
      if (_readingRoute != null) {
        App.rootRouteObserver.unsubscribe(this);
      }
      _readingRoute = route;
      App.rootRouteObserver.subscribe(this, route);
      _readerRouteVisible = route.isCurrent;
      _syncReadingTimer();
      _syncAutoTurn();
    }
    if (!_isInitialized) {
      initImagesPerPage(book.initialPage ?? 1);
      _isInitialized = true;
    } else {
      // For orientation changed
      _checkImagesPerPageChange();
    }
    initReaderWindow();
  }

  void setImageCacheSize() async {
    int maxImageCacheSize;
    var availableRAM = await MemoryInfo.getFreePhysicalMemorySize();
    if (availableRAM == null || !mounted) return;
    if (AcnetUpscaler.instance.isEnabled) {
      // Super resolution roughly triples the pixels of every page, and the
      // enhanced page is a different image (different cache key) than the raw
      // one. With the default budget the cache only holds ~20 enhanced pages,
      // so scrolling back over a few pages re-decodes and re-uploads 15 MB
      // bitmaps while the frame is being rasterized - that shows up as jank
      // exactly when scrolling. Give the cache room to keep a chapter's worth
      // of enhanced pages decoded.
      // Measured on the tablet: with a 500 MB budget the process held
      // 961 MB of graphics buffers, the GPU started thrashing and the reader
      // felt unresponsive even though the frame times looked fine. An enhanced
      // page is ~12 MB of texture, so ~12 pages is plenty for the visible
      // window; anything beyond that only adds memory pressure.
      // The previous clamp (96~192 MB) held only ~6 enhanced pages, so a reader
      // scrolling back and forth over a dozen pages re-decoded a 3.7 MP PNG and
      // re-uploaded its texture on every frame that brought a page back into the
      // window (measured: 71 decodes in 30 s of bouncing over pages that were
      // already enhanced on disk, and the jank was pinned to those frames).
      // Enhanced pages are ~9.7 MB each after the decode-width resize, so this
      // holds ~16 of them - more than the visible window ever needs.
      final budget = (availableRAM * 0.10).round();
      maxImageCacheSize = budget.clamp(160 << 20, 288 << 20);
    } else if (availableRAM < 1 << 30) {
      maxImageCacheSize = 100 << 20;
    } else if (availableRAM < 2 << 30) {
      maxImageCacheSize = 200 << 20;
    } else if (availableRAM < 4 << 30) {
      maxImageCacheSize = 300 << 20;
    } else {
      maxImageCacheSize = 500 << 20;
    }
    Log.info(
      "Reader",
      "Detect available RAM: $availableRAM, set image cache size to $maxImageCacheSize",
    );
    PaintingBinding.instance.imageCache.maximumSizeBytes = maxImageCacheSize;
  }

  @override
  void deactivate() {
    // An outstanding page can finish while the route is being removed.
    // Its MediaQuery is no longer available to rebuild the reader.
    AcnetUpscaler.instance.landingTick.removeListener(_onPageEnhanced);
    super.deactivate();
  }

  @override
  void activate() {
    super.activate();
    AcnetUpscaler.instance.landingTick.addListener(_onPageEnhanced);
  }

  void _onPageEnhanced() {
    if (!mounted) return;
    // Continuous mode rebuilds just the page whose enhanced copy arrived: every
    // entry listens to [AcnetUpscaler.landingTick] itself. Rebuilding the whole
    // reader here made each arrival pay a full reader rebuild plus sliver
    // layout, which is what the frame after an upscale was spending its budget
    // on (measured build p90 of 8~13 ms right after each "Upscaled" line).
    if (mode.isContinuous || images == null || !AcnetUpscaler.instance.isEnabled) return;
    final landed = AcnetUpscaler.instance.landedPage;
    final (start, end) = _layout?.imagesOf(page) ?? (page - 1, page);
    if (landed == 0 || (landed > start && landed <= end)) update();
  }

  @override
  void dispose() {
    AcnetUpscaler.instance.endReaderSession(_enhancementSession);
    DownloadCbz.readers.remove(this);
    HistoryManager.readerActive = false;
    ReadingWidgetService.instance.setReaderVisible(this, false);
    if (_uiWatchTimer != null) {
      SchedulerBinding.instance.removeTimingsCallback(_reportFrameTimings);
    }
    _pageNotifier.dispose();
    _uiWatchTimer?.cancel();
    _uiWatchTimer = null;
    AcnetUpscaler.instance.landingTick.removeListener(_onPageEnhanced);
    _stopReadingTimer();
    App.rootRouteObserver.unsubscribe(this);
    WidgetsBinding.instance.removeObserver(this);
    _flushHistory();
    _disposeAutoPageTurning();
    _einkRefresher.dispose();
    focusNode.dispose();
    ImageTranslationService.instance.removeListener(_onPageTranslated);
    _translationSession.close();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    stopVolumeEvent();
    Future.microtask(() {
      DataSync().onDataChanged();
    });
    PaintingBinding.instance.imageCache.maximumSizeBytes = 100 << 20;
    disposeReaderWindow();
    ReaderPagePreviewCache.instance.clear();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appIsForeground = state == AppLifecycleState.resumed;
    if (_appIsForeground) {
      _syncReadingTimer();
    } else {
      _flushHistory();
      _stopReadingTimer();
      _notifyReadingStatisticsChanged();
    }
    // Inactive is still on screen: an unfocused desktop window, or a phone
    // with the notification shade pulled down.
    _appVisible =
        state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    _syncAutoTurn();
  }

  @override
  void didPush() {
    _readerRouteVisible = true;
    _syncReadingTimer();
    _syncAutoTurn();
  }

  @override
  void didPopNext() {
    _readerRouteVisible = true;
    if (!AcnetUpscaler.instance.ownsSession(_enhancementSession)) {
      _enhancementSession = AcnetUpscaler.instance.beginReaderSession();
      update();
    }
    _syncReadingTimer();
    _syncAutoTurn();
  }

  @override
  void didPushNext() {
    _readerRouteVisible = false;
    ReadingWidgetService.instance.setReaderVisible(this, false);
    _stopReadingTimer();
    _syncAutoTurn();
  }

  @override
  void didPop() {
    _translationSession.close();
    AcnetUpscaler.instance.endReaderSession(_enhancementSession);
    _readerRouteVisible = false;
    ReadingWidgetService.instance.setReaderVisible(this, false);
    _stopReadingTimer();
    _syncAutoTurn();
  }

  void _syncReadingTimer() {
    ReadingWidgetService.instance.setReaderVisible(this, _readerRouteVisible);
    if (_readerRouteVisible && _appIsForeground) {
      if (_readingTimeTracker.isActive) return;
      _readingTimeTracker.start();
      _readingCheckpointTimer ??= Timer.periodic(
        const Duration(seconds: 30),
        (_) => _recordReadingSlice(_readingTimeTracker.checkpoint()),
      );
    } else {
      _stopReadingTimer();
    }
  }

  void _stopReadingTimer() {
    _readingCheckpointTimer?.cancel();
    _readingCheckpointTimer = null;
    _recordReadingSlice(_readingTimeTracker.stop());
  }

  void _recordReadingSlice(ReadingTimeSlice? slice) {
    if (slice == null || slice.duration <= Duration.zero) return;
    HistoryManager().recordReadingDuration(
      id: book.cid,
      type: book.type,
      title: book.name,
      subtitle: book.author,
      cover: book.history.cover,
      startedAt: slice.startedAt,
      duration: slice.duration,
    );
    _readingStatisticsChanged = true;
  }

  void _notifyReadingStatisticsChanged() {
    if (!_readingStatisticsChanged) return;
    _readingStatisticsChanged = false;
    Future.microtask(() => DataSync().onDataChanged());
  }

  @override
  Widget build(BuildContext context) {
    _checkImagesPerPageChange();
    final content = KeyboardListener(
      focusNode: focusNode,
      autofocus: true,
      onKeyEvent: onKeyEvent,
      child: Overlay(
        key: ValueKey(cid),
        initialEntries: [
          OverlayEntry(
            builder: (context) {
              return _ReaderScaffold(
                child: _ReaderGestureDetector(
                  child: _ReaderImages(
                    // Explicit chapter/mode changes remount once. Seamless
                    // scrolling and initial layout detection keep this key.
                    key: Key('reader_$chapterJumpNonce'),
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
    return WindowReaderViewport(child: content);
  }

  void onKeyEvent(KeyEvent event) {
    if (event is! KeyUpEvent) {
      final action = AppShortcuts.match(event, const {
        ShortcutScope.app,
        ShortcutScope.reader,
      });
      // App-scope actions run from the root handler; either way the key is
      // taken, so the built-in arrow keys never act on it as well.
      if (action != null) {
        if (action.scope == ShortcutScope.reader) {
          _runShortcut(action, event is KeyRepeatEvent);
        }
        return;
      }
    }
    _imageViewController?.handleKeyEvent(event);
  }

  _ReaderScaffoldState? _scaffoldState;

  DateTime _lastShortcutTurn = DateTime.fromMillisecondsSinceEpoch(0);

  void _runShortcut(ShortcutAction action, bool isRepeat) {
    final turnsPage =
        action == ShortcutAction.nextPage || action == ShortcutAction.prevPage;
    // Held keys turn pages at the arrow keys' pace; other actions fire once.
    if (isRepeat) {
      if (!turnsPage) return;
      final gap = enablePageAnimation(cid, type)
          ? const Duration(milliseconds: 200)
          : const Duration(milliseconds: 50);
      if (DateTime.now().difference(_lastShortcutTurn) < gap) return;
    }
    if (turnsPage) _lastShortcutTurn = DateTime.now();
    final scaffold = _scaffoldState;
    switch (action) {
      // Same as the volume keys: past the last page, on to the next chapter.
      // A held key stops at the chapter end instead of racing through them.
      case ShortcutAction.nextPage:
        isRepeat ? toNextPage() : onDown();
      case ShortcutAction.prevPage:
        isRepeat ? toPrevPage() : onUp();
      case ShortcutAction.nextChapter:
        toNextChapter();
      case ShortcutAction.prevChapter:
        toPrevChapter();
      case ShortcutAction.toggleReaderMenu:
        if (scaffold?.mounted == true) scaffold!.openOrClose();
      case ShortcutAction.toggleAutoPageTurning:
        if (scaffold?.mounted == true) scaffold!.toggleAutoPageTurning();
      case ShortcutAction.toggleNightMode:
        if (scaffold?.mounted == true) scaffold!.toggleNightMode();
      case ShortcutAction.collectImage:
        if (scaffold?.mounted == true) scaffold!.addImageFavorite();
      case ShortcutAction.toggleFullscreen:
      case ShortcutAction.toggleWindow:
        break;
    }
  }

  @override
  int get maxChapter => book.chapters?.length ?? 1;

  /// Keep the reading order stable while chapter images are loaded.
  @override
  late List<int> chapterOrder = _chapterSequence(book);

  List<int> _chapterSequence(Reader book) => book.chapters == null
      ? const [1]
      : ChapterOrderPrefs.orderedIndices(
          book.chapters!,
          book.cid,
          book.type.sourceKey,
        ).map((index) => index + 1).toList();

  /// 1-based chapters collapsed by this comic's "hide duplicate chapters"
  /// switch. Computed once: the switch lives on the details page, so it cannot
  /// change while the reader is open.
  late Set<int> _hiddenChapters = _computeHiddenChapters();

  Set<int> _computeHiddenChapters() {
    final chapters = book.chapters;
    if (chapters == null ||
        !ChapterDuplicatePrefs.isHidden(cid, type.sourceKey)) {
      return const {};
    }
    // duplicateTitleIndices() is flat and 0-based; chapter numbers are 1-based.
    return chapters.duplicateTitleIndices().map((i) => i + 1).toSet();
  }

  @override
  bool isChapterHidden(int c) => _hiddenChapters.contains(c);

  @override
  void onPageChanged() {
    updateHistory();
    // Any turn, manual or automatic, gives the new page a full interval.
    _restartAutoTurnCountdown();
  }

  /// Prevent multiple history updates in a short time.
  /// `HistoryManager().addHistoryAsync` is a high-cost operation because it creates a new isolate.
  Timer? _updateHistoryTimer;
  bool _manualScroll = false;

  void _flushHistory() {
    if (_updateHistoryTimer == null) return;
    _updateHistoryTimer!.cancel();
    _updateHistoryTimer = null;
    if (history != null) unawaited(HistoryManager().addHistoryAsync(history!));
  }

  void _saveWhenSettled() {
    // The history insert runs in an isolate, but its domain mirror and
    // listener notifications still execute synchronously on the UI isolate.
    if (_manualScroll && _readerRouteVisible && _appIsForeground) {
      _updateHistoryTimer = Timer(
        const Duration(milliseconds: 250),
        _saveWhenSettled,
      );
    } else {
      _flushHistory();
    }
  }

  void updateHistory() {
    if (history != null) {
      if (images != null && page >= maxPage - 2 && _canContinueCloud) {
        _warmNextBook();
      }
      // page >= maxPage handles both last image page and chapter comments page
      if (page >= maxPage) {
        /// Record the last image of chapter
        history!.page = images?.length ?? 1;
      } else {
        /// Record the first image of the page
        history!.page = galleryLayout.imagesOf(page).$1 + 1;
      }
      history!.maxPage = images?.length ?? 1;
      if (book.chapters?.isGrouped ?? false) {
        int g = 0;
        int c = chapter;
        while (c > book.chapters!.getGroupByIndex(g).length) {
          c -= book.chapters!.getGroupByIndex(g).length;
          g++;
        }
        history!.readEpisode.add('${g + 1}-$c');
        history!.ep = c;
        history!.group = g + 1;
      } else {
        history!.readEpisode.add(chapter.toString());
        history!.ep = chapter;
      }
      history!.time = DateTime.now();
      _updateHistoryTimer?.cancel();
      _updateHistoryTimer = Timer(const Duration(seconds: 1), _saveWhenSettled);
    }
  }

  /// 0-based group holding the 1-based flat chapter [c]; always 0 when the
  /// comic isn't grouped.
  @override
  int groupIndexOfChapter(int c) {
    final chapters = book.chapters;
    if (chapters == null || !chapters.isGrouped) return 0;
    var remaining = c;
    var g = 0;
    while (g < chapters.groups.length) {
      final size = chapters.getGroupByIndex(g).length;
      if (remaining <= size) break;
      remaining -= size;
      g++;
    }
    return g;
  }

  bool get isFirstChapterOfGroup {
    final previous = visibleChapterFrom(chapter, -1);
    return previous == null ||
        groupIndexOfChapter(previous) != groupIndexOfChapter(chapter);
  }

  bool get isLastChapterOfGroup {
    final next = visibleChapterFrom(chapter, 1);
    return next == null ||
        groupIndexOfChapter(next) != groupIndexOfChapter(chapter);
  }

  /// Get the size of the reader.
  /// The size is not always the same as the size of the screen.
  Size get size {
    var renderBox = context.findRenderObject() as RenderBox;
    return renderBox.size;
  }

  /// Reading area background color, independent of the app theme.
  /// `system` keeps following the theme surface color (default behavior).
  Color get readerBackgroundColor {
    var value = appdata.settings.getReaderSetting(
      cid,
      type.sourceKey,
      'readerBackgroundColor',
    );
    switch (value) {
      case 'white':
        return Colors.white;
      case 'gray':
        return const Color(0xFFBDBDBD);
      case 'black':
        return Colors.black;
      case 'sepia':
        return const Color(0xFFE8DCC0);
      case 'green':
        return const Color(0xFFC7E6C7);
      default:
        return context.colorScheme.surface;
    }
  }
}

abstract mixin class _ImagePerPageHandler {
  late int _lastImagesPerPage;

  late bool _lastOrientation;

  late bool _lastSplitWide;

  /// Track if we were on the chapter comments page before orientation change
  bool _wasOnCommentsPage = false;

  bool get isPortrait;

  int get page;

  set page(int value);

  ReaderMode get mode;

  String get cid;

  ComicType get type;

  /// Whether the current page is the chapter comments page
  bool get isOnChapterCommentsPage;

  /// Get the max page (excluding comments page)
  int get maxPage;

  /// Get images list for calculating maxPage
  List<String>? get images;

  void initImagesPerPage(int initialPage) {
    _lastImagesPerPage = imagesPerPage;
    _lastOrientation = isPortrait;
    _lastSplitWide = _splitsWide(_lastImagesPerPage);
    _wasOnCommentsPage = false;
    if (imagesPerPage != 1) {
      if (showSingleImageOnFirstPage()) {
        page = ((initialPage - 1) / imagesPerPage).ceil() + 1;
      } else {
        page = (initialPage / imagesPerPage).ceil();
      }
    }
  }

  bool showSingleImageOnFirstPage() => appdata.settings.getReaderSetting(
    cid,
    type.sourceKey,
    'showSingleImageOnFirstPage',
  );

  /// The number of images displayed on one screen
  int get imagesPerPage {
    if (mode.isContinuous) return 1;
    if (isPortrait) {
      return appdata.settings.getReaderSetting(
            cid,
            type.sourceKey,
            'readerScreenPicNumberForPortrait',
          ) ??
          1;
    } else {
      return appdata.settings.getReaderSetting(
            cid,
            type.sourceKey,
            'readerScreenPicNumberForLandscape',
          ) ??
          1;
    }
  }

  /// Landscape images of the current chapter seen so far (0-based). Only
  /// known once decoded, so the grouping is refined while reading.
  final _wideImages = <int>{};

  /// Decoded sizes of the current chapter's images seen so far (0-based).
  final _imageSizes = <int, Size>{};

  /// How the gallery cuts landscape images, from the comic's settings.
  WidePageSplit get galleryWidePageSplit => mode.isGallery
      ? WidePageSplit.fromSetting(
          appdata.settings.getReaderSetting(
            cid,
            type.sourceKey,
            'splitWidePages',
          ),
        )
      : WidePageSplit.off;

  /// Whether a gallery with [perScreen] images per screen cuts landscape
  /// images; it only does with one.
  bool _splitsWide(int perScreen) =>
      perScreen == 1 && galleryWidePageSplit != WidePageSplit.off;

  /// How two consecutive pages are merged into one column, from the comic's
  /// settings. It applies to every reader mode; off shows one page at a time.
  DoublePageMerge get doublePageMerge => DoublePageMerge.fromSetting(
    appdata.settings.getReaderSetting(cid, type.sourceKey, 'splitWidePages'),
  );

  /// The images one screen holds, two while a merge is on.
  int get _screenImages =>
      doublePageMerge.isOn ? 2 : math.max(1, imagesPerPage);

  /// Whether the grouping depends on which images are landscape.
  bool get _layoutUsesWideImages =>
      _screenImages > 1 || _splitsWide(_screenImages);

  GalleryLayout? _layout;

  List<String>? _layoutImages;

  /// Landscape images and sizes belong to one chapter's image list.
  void _syncLayoutChapter() {
    if (!identical(_layoutImages, images)) {
      _layoutImages = images;
      _wideImages.clear();
      _imageSizes.clear();
      _layout = null;
    }
  }

  /// How the current chapter's images are grouped into pages.
  GalleryLayout get galleryLayout => _layout = _layoutFor(_screenImages);

  /// The 0-based [start, end) images on the page being read; empty on the
  /// chapter comments page.
  (int, int) get pageImageRange => galleryLayout.imagesOf(page);

  /// The grouping in use if it is for [perScreen] and [splitWide], else a
  /// fresh one from the landscape images known so far, with no page held in
  /// place. [splitWide] defaults to the current setting.
  GalleryLayout _layoutFor(int perScreen, {bool? splitWide}) {
    _syncLayoutChapter();
    final singleFirst = showSingleImageOnFirstPage();
    final split = (splitWide ?? _splitsWide(perScreen)) && perScreen == 1;
    final cached = _layout;
    if (cached != null &&
        cached.imagesPerScreen == perScreen &&
        cached.singleFirst == singleFirst &&
        cached.splitWide == split) {
      return cached;
    }
    return GalleryLayout(
      imageCount: images?.length ?? 0,
      imagesPerScreen: perScreen,
      singleFirst: singleFirst,
      splitWide: split,
      wide: _wideImages,
      shifts: GalleryPageShifts.load(cid, type.sourceKey, eid),
    );
  }

  String get eid;

  /// Whether the pairing was moved to the page being read.
  bool get isPairingShifted => galleryLayout.isShiftedAt(page);

  bool get isLoading;

  /// Whether the pairing can be moved on, or moved back, at the page being
  /// read. Not while a chapter loads: the layout is still the previous one's.
  bool get canShiftPairing =>
      !isLoading && !isOnChapterCommentsPage && galleryLayout.canShiftAt(page);

  /// Moves the pairing on by one image at the page being read, or undoes the
  /// shift it starts at, and saves it for the chapter. Returns the page to
  /// show, or null when nothing changed.
  int? shiftGalleryPairing() {
    final result = galleryLayout.shiftedAt(page, _wideImages);
    if (result == null) return null;
    final (after, newPage) = result;
    _layout = after;
    GalleryPageShifts.save(cid, type.sourceKey, eid, after.shifts);
    return newPage;
  }

  /// The decoded size of image [index], once it has been seen.
  Size? imageSizeOf(int index) {
    _syncLayoutChapter();
    final decoded = _imageSizes[index];
    if (decoded != null) return decoded;
    final key = images?.elementAtOrNull(index);
    if (key == null) return null;
    // The preloader parsed the encoded header while the page was still being
    // downloaded. Use that size for layout instead of waiting for a full
    // decode; a later decode replaces it if the real dimensions differ.
    return ComicImage.knownPageSize(key);
  }

  /// Records the decoded [size] of image [index]. True if that shows a new
  /// landscape image the grouping depends on, i.e. the pages may need
  /// regrouping.
  bool noteImageSize(int index, Size size) {
    _syncLayoutChapter();
    if (index < 0 || index >= (images?.length ?? 0)) return false;
    _imageSizes[index] = size;
    if (size.width <= size.height || !_wideImages.add(index)) return false;
    return _layoutUsesWideImages;
  }

  /// Regroups pages with the landscape images found so far, keeping the page
  /// being read in place. Returns its page number afterwards, or null when
  /// the grouping did not change. [backward]: the reader turned back to the
  /// page, so if its image is now cut it opens on the later half.
  int? regroupGallery({bool backward = false}) {
    final before = galleryLayout;
    final after = before.regroupedAround(page, _wideImages);
    if (after.sameScreensAs(before)) return null;
    _layout = after;
    if (page > before.screenCount) return after.screenCount + 1;
    return after.screenMatching(before, page, backward: backward);
  }

  /// Regroups with the wide images known so far without moving the page being
  /// read. Returns true when the grouping changed and this page kept its
  /// number, so the caller can draw the final screens in the same build
  /// instead of showing a pending page until the next post-frame regroup.
  bool regroupGalleryInPlace({bool backward = false}) {
    final before = galleryLayout;
    final after = before.regroupedAround(page, _wideImages);
    if (after.sameScreensAs(before)) return false;
    if (after.screenMatching(before, page, backward: backward) != page) {
      return false;
    }
    _layout = after;
    return true;
  }

  /// Calculate maxPage with a specific imagesPerPage value
  int _calcMaxPage(int imagesPerPageValue, {bool? splitWide}) {
    if (images == null) return 1;
    return _layoutFor(imagesPerPageValue, splitWide: splitWide).screenCount;
  }

  /// Check if the number of images per page, or whether landscape images
  /// are cut, has changed
  void _checkImagesPerPageChange() {
    int currentImagesPerPage = imagesPerPage;
    bool currentOrientation = isPortrait;
    bool currentSplitWide = _splitsWide(currentImagesPerPage);

    if (_lastImagesPerPage != currentImagesPerPage ||
        _lastOrientation != currentOrientation ||
        _lastSplitWide != currentSplitWide) {
      // Calculate old maxPage using old imagesPerPage to correctly determine
      // if we were on the comments page before the orientation change
      int oldMaxPage = _calcMaxPage(
        _lastImagesPerPage,
        splitWide: _lastSplitWide,
      );
      _wasOnCommentsPage = page > oldMaxPage;

      _adjustPageForImagesPerPageChange(
        _lastImagesPerPage,
        currentImagesPerPage,
      );
      _lastImagesPerPage = currentImagesPerPage;
      _lastOrientation = currentOrientation;
      _lastSplitWide = currentSplitWide;
    }
  }

  /// Adjust the page number when the number of images per page changes
  void _adjustPageForImagesPerPageChange(
    int oldImagesPerPage,
    int newImagesPerPage,
  ) {
    int newPage;
    final imgs = images;
    if (imgs != null && imgs.isNotEmpty) {
      // The page that shows what the old page showed: the image it started
      // with, and the same half of it when that is cut in both.
      final before = _layoutFor(oldImagesPerPage, splitWide: _lastSplitWide);
      newPage = galleryLayout.screenMatching(
        before,
        page.clamp(1, before.screenCount),
      );
    } else {
      int previousImageIndex = 1;
      if (!showSingleImageOnFirstPage() || oldImagesPerPage == 1) {
        previousImageIndex = (page - 1) * oldImagesPerPage + 1;
      } else {
        if (page == 1) {
          previousImageIndex = 1;
        } else {
          previousImageIndex = (page - 2) * oldImagesPerPage + 2;
        }
      }
      if (newImagesPerPage != 1) {
        if (showSingleImageOnFirstPage()) {
          newPage = ((previousImageIndex - 1) / newImagesPerPage).ceil() + 1;
        } else {
          newPage = (previousImageIndex / newImagesPerPage).ceil();
        }
      } else {
        newPage = previousImageIndex;
      }
    }

    // Clamp to valid range (1 to maxPage)
    newPage = newPage.clamp(1, maxPage);

    // If we were on the comments page, stay on the comments page
    if (_wasOnCommentsPage) {
      page = maxPage + 1;
    } else {
      page = newPage;
    }
  }
}

abstract mixin class _VolumeListener {
  bool toNextPage();

  bool toPrevPage();

  bool toNextChapter();

  bool toPrevChapter({bool toLastPage = false});

  VolumeListener? volumeListener;

  void onDown() {
    if (!toNextPage()) {
      toNextChapter();
    }
  }

  void onUp() {
    if (!toPrevPage()) {
      toPrevChapter(toLastPage: true);
    }
  }

  void handleVolumeEvent() {
    if (!App.isAndroid && !App.isOhos) {
      return;
    }
    if (volumeListener != null) {
      volumeListener?.cancel();
    }
    volumeListener = VolumeListener(onDown: onDown, onUp: onUp)..listen();
  }

  void stopVolumeEvent() {
    if (volumeListener != null) {
      volumeListener?.cancel();
      volumeListener = null;
    }
  }
}

abstract mixin class _ReaderLocation {
  int? _pendingPage;

  /// Flag to indicate that the page should jump to the last page after images are loaded.
  bool _jumpToLastPageOnLoad = false;

  /// The 1-based image the reader opened at, until the chapter's images load
  /// and the page showing it can be worked out from the saved pairing.
  int? _openingImage;

  /// Whether the reader got to the page being read by turning back, page by
  /// page or into the previous chapter.
  bool _turnedBack = false;

  int get page => _pageNotifier.value;

  set page(int value) {
    _pageNotifier.value = value;
    onPageChanged();
  }

  int chapter = 1;

  /// Bumped on explicit chapter jumps so the seamless reader (constant key) is
  /// forced to remount when the target chapter isn't in its loaded window.
  int chapterJumpNonce = 0;

  int get maxPage;

  /// Total pages including chapter comments page (for internal page control).
  int get totalPages;

  int get maxChapter;

  /// Original 1-based chapter numbers in reading order.
  List<int> get chapterOrder;

  /// Whether chapter [c] (1-based) is collapsed by "hide duplicate chapters".
  /// Hidden chapters stay addressable — history may point at one — but no
  /// navigation ever lands on them on its own.
  bool isChapterHidden(int c);

  /// 0-based group holding the 1-based flat chapter [c].
  int groupIndexOfChapter(int c);

  bool get isLoading;

  String get cid;

  ComicType get type;

  void update();

  bool enablePageAnimation(String cid, ComicType type) {
    return appdata.settings.getReaderSetting(
      cid,
      type.sourceKey,
      'enablePageAnimation',
    );
  }

  _ImageViewController? _imageViewController;

  void onPageChanged();

  void setPage(int page) {
    // Prevent page change during animation
    if (_animationCount > 0 && _pendingPage != null && page != _pendingPage) {
      return;
    }
    _turnedBack = page < this.page;
    this.page = page;
  }

  /// The page number, for the widgets that display it and nothing else.
  ///
  /// Turning a page in continuous mode used to call `readerScaffold.update()`,
  /// a `setState` on the whole scaffold: the toolbar, the clock, the battery
  /// indicator, the progress slider and the page text were all rebuilt once per
  /// page, and the frame that did it measured 11 ms against a 6.9 ms budget —
  /// the "one small hitch per page" the reader reports. Skipping that rebuild
  /// entirely was measured at 18 % fewer over-budget build frames; a notifier
  /// keeps the number live for one `ValueListenableBuilder` instead.
  ///
  /// Chapter jumps and opening-image placement bypass setPage, so keep
  /// the position itself here instead of mirroring just scroll updates.
  final ValueNotifier<int> _pageNotifier = ValueNotifier<int>(1);


  bool _validatePage(int page) {
    return page >= 1 && page <= totalPages;
  }

  /// Returns true if the page is changed
  bool toNextPage() {
    // 连续模式自行在扁平 entry 序列里移动（可跨衔接页/跨章），不走按页码
    // 重建的老路径，避免翻页触发本章重载(bug#117-4)与卡在章尾(bug#117-5)。
    if (_imageViewController?.turnPage(true) == true) {
      return true;
    }
    return toPage(page + 1);
  }

  /// Returns true if the page is changed
  bool toPrevPage() {
    if (_imageViewController?.turnPage(false) == true) {
      return true;
    }
    return toPage(page - 1);
  }

  int _animationCount = 0;

  ReaderMode get mode;

  bool get mounted;

  /// Whether the next settled turn will be covered by an e-ink refresh.
  bool get _flashesNextTurn;

  /// Ripple turns are on and the panel supports them in this mode.
  bool get _rippleActive =>
      mode.isGallery &&
      appdata.settings['einkRipplePageTurn'] == true &&
      EinkPanel.rippleSupported;

  /// Sweep for a ripple turn to [page], or null for a plain turn: no real
  /// change of page, or a full refresh about to cover the turn anyway.
  RippleSweep? _rippleSweepTo(int page) {
    if (!_rippleActive || page == this.page || _flashesNextTurn) return null;
    return galleryRippleSweep(mode, forward: page > this.page);
  }

  bool _rippleTurnPending = false;

  /// Arms the ripple before anything repaints, then jumps: the panel animates
  /// the change itself, so the slide animation stays off.
  Future<void> _turnWithRipple(int page, RippleSweep sweep) async {
    _rippleTurnPending = true;
    final view = _imageViewController;
    try {
      await EinkPanel.queueRipple(sweep);
    } finally {
      _rippleTurnPending = false;
    }
    // The reader closed, or a remount replaced the gallery, while waiting.
    if (!mounted || view == null || !identical(view, _imageViewController)) {
      return;
    }
    _turnedBack = page < this.page;
    this.page = page;
    update();
    view.toPage(page);
  }

  bool toPage(int page) {
    if (_validatePage(page)) {
      if (page == this.page && page != 1 && page != totalPages) {
        return false;
      }
      // Dropped while a ripple turn waits for its command. Reporting it as
      // handled keeps callers from switching chapter instead.
      if (_rippleTurnPending) return true;
      final sweep = _rippleSweepTo(page);
      if (sweep != null) {
        unawaited(_turnWithRipple(page, sweep));
        return true;
      }
      // The ripple stands in for the slide, also on the turns it skips.
      final hasAnimation = enablePageAnimation(cid, type) && !_rippleActive;
      if (hasAnimation) {
        _pendingPage = page;
        _animationCount++;
        update();
        // The turn must always release the pointer guard, even when the
        // animation future never completes (a detached view, a cancelled
        // scroll activity). A stuck counter leaves the whole reader
        // unresponsive because AbsorbPointer keeps swallowing every touch.
        var settled = false;
        void settleTurn() {
          if (settled) return;
          settled = true;
          _animationCount--;
          if (_pendingPage == page) {
            _pendingPage = null;
          }
          update();
        }

        _imageViewController!
            .animateToPage(page)
            .then((_) => settleTurn(), onError: (_) => settleTurn());
        Future.delayed(const Duration(seconds: 2), () {
          if (!settled) {
            Log.warning(
              'Reader',
              'Turn animation never completed; releasing the pointer guard.',
            );
          }
          settleTurn();
        });
      } else {
        _turnedBack = page < this.page;
        this.page = page;
        update();
        _imageViewController!.toPage(page);
      }
      return true;
    }
    return false;
  }

  bool get isPageAnimating => _animationCount > 0;

  bool _validateChapter(int chapter) {
    return chapter >= 1 && chapter <= maxChapter;
  }

  /// The first chapter after [from] in [step] direction that isn't collapsed as
  /// a duplicate, or null when the run of hidden chapters reaches the end.
  /// Continuous mode uses this instead of `chapter ± 1` so its load window and
  /// separators skip hidden chapters too.
  int? visibleChapterFrom(int from, int step) => nextVisibleChapter(
    from: from,
    step: step,
    maxChapter: maxChapter,
    isHidden: isChapterHidden,
    groupOf: groupIndexOfChapter,
    order: chapterOrder,
  );

  int? _nextVisibleChapter(int step) => visibleChapterFrom(chapter, step);

  /// Returns true if the chapter is changed
  bool toNextChapter() {
    final target = _nextVisibleChapter(1);
    return target != null && toChapter(target);
  }

  /// Returns true if the chapter is changed
  /// If [toLastPage] is true, the page will be set to the last page of the previous chapter.
  bool toPrevChapter({bool toLastPage = false}) {
    final target = _nextVisibleChapter(-1);
    return target != null && toChapter(target, toLastPage: toLastPage);
  }

  bool toChapter(int c, {bool toLastPage = false}) {
    if (_validateChapter(c) && !isLoading) {
      _turnedBack = toLastPage;
      _openingImage = null;
      // Seamless mode scrolls to the chapter in place when it's loaded; if it
      // handles the jump we're done. Otherwise fall through to the remount path.
      if (_imageViewController?.jumpToChapter(c, toLastPage: toLastPage) ==
          true) {
        return true;
      }
      chapter = c;
      page = 1;
      _jumpToLastPageOnLoad = toLastPage;
      chapterJumpNonce++;
      update();
      return true;
    }
    return false;
  }
}

/// Auto turning: turns a page every interval, or in continuous modes set to
/// scroll, scrolls the list at a steady speed (driven by the view). Pauses
/// while the menu is open, the reader is covered or the app is hidden.
/// Also owns keeping the screen awake, for auto turning and for the
/// `readerKeepScreenOn` setting.
abstract mixin class _AutoPageTurner {
  String get cid;

  ComicType get type;

  ReaderMode get mode;

  bool get isLoading;

  List<String>? get images;

  bool get mounted;

  BuildContext get context;

  bool get _readerRouteVisible;

  PageRoute<dynamic>? get _readingRoute;

  _ImageViewController? get _imageViewController;

  bool toNextPage();

  bool toNextChapter();

  void update();

  /// The user's switch; stays on while paused.
  bool autoPageTurning = false;

  bool _readerMenuOpen = false;

  bool _appVisible = true;

  /// Set while the reader waits for a tap of its own, e.g. picking which
  /// image of a page to save.
  bool _autoTurnHeld = false;

  Timer? _autoTurnTimer;

  /// Readers currently wanting the screen on. Shared, as the platform flag
  /// is: a reader opened over another must not switch it off for both.
  static final _screenOnHolders = <Object>{};

  static const _screenChannel = MethodChannel("venera/method_channel");

  bool get _autoTurnActive =>
      autoPageTurning && !_readerMenuOpen && _readerRouteVisible && _appVisible;

  bool get _autoTurnScrolls => autoTurnScrolls(
    mode.key,
    appdata.settings.getReaderSetting(
      cid,
      type.sourceKey,
      'autoPageTurningMode',
    ),
  );

  /// Whether the continuous view should be scrolling right now.
  bool get autoScrollRunning => _autoTurnActive && _autoTurnScrolls;

  /// A popup over the reader (context menu, drawer, dialog). Those never
  /// reach the route observer, so turning is skipped while one is up rather
  /// than paused, and carries on once it closes.
  bool get _autoTurnInterrupted =>
      _autoTurnHeld || !(_readingRoute?.isCurrent ?? true);

  void toggleAutoPageTurning() {
    autoPageTurning = !autoPageTurning;
    _syncAutoTurn(restartCountdown: true);
  }

  void stopAutoPageTurning({String? message}) {
    if (!autoPageTurning) return;
    autoPageTurning = false;
    _syncAutoTurn();
    if (message != null && mounted) {
      context.showMessage(message: message);
    }
    update();
  }

  void _onMenuToggled(bool open) {
    _readerMenuOpen = open;
    // Closing the menu gives the page a fresh interval.
    _syncAutoTurn(restartCountdown: true);
  }

  /// Brings the countdown, the view's scrolling and the screen lock in line
  /// with the current state. Called on every change that can affect them.
  void _syncAutoTurn({bool restartCountdown = false}) {
    if (!_autoTurnActive || _autoTurnScrolls) {
      _autoTurnTimer?.cancel();
      _autoTurnTimer = null;
    } else if (_autoTurnTimer == null || restartCountdown) {
      _armAutoTurn();
    }
    _imageViewController?.syncAutoScroll();
    _syncScreenOn();
  }

  /// On while the reader is visible and auto turning, or always while
  /// reading when the user asked for it.
  void _syncScreenOn() {
    _keepScreenOn(
      _readerRouteVisible &&
          (autoPageTurning ||
              appdata.settings.getReaderSetting(
                    cid,
                    type.sourceKey,
                    'readerKeepScreenOn',
                  ) ==
                  true),
    );
  }

  void _armAutoTurn() {
    _autoTurnTimer?.cancel();
    final interval = autoTurnIntervalOf(
      appdata.settings.getReaderSetting(
        cid,
        type.sourceKey,
        'autoPageTurningInterval',
      ),
    );
    _autoTurnTimer = Timer(Duration(seconds: interval), _onAutoTurnTick);
  }

  void _restartAutoTurnCountdown() {
    if (_autoTurnTimer != null) _armAutoTurn();
  }

  void _onAutoTurnTick() {
    _autoTurnTimer = null;
    if (!mounted || !_autoTurnActive || _autoTurnScrolls) return;
    // A chapter still loading re-arms once its images arrive.
    if (isLoading) return;
    if (_autoTurnInterrupted) {
      _armAutoTurn();
      return;
    }
    if (images == null) {
      stopAutoPageTurning(message: "Auto page turning stopped".tl);
      return;
    }
    if (toNextPage() || toNextChapter()) {
      _armAutoTurn();
    } else {
      stopAutoPageTurning(
        message: "Reached the end. Auto page turning stopped".tl,
      );
    }
  }

  /// A chapter opened during auto turning starts its countdown only once
  /// its pages can actually be shown.
  void _onChapterImagesLoaded() => _syncAutoTurn(restartCountdown: true);

  void _onChapterLoadFailed() {
    stopAutoPageTurning(message: "Auto page turning stopped".tl);
  }

  void _disposeAutoPageTurning() {
    _autoTurnTimer?.cancel();
    _autoTurnTimer = null;
    _keepScreenOn(false);
  }

  void _keepScreenOn(bool on) {
    if (!App.isMobile) return;
    final wasOn = _screenOnHolders.isNotEmpty;
    if (on) {
      _screenOnHolders.add(this);
    } else {
      _screenOnHolders.remove(this);
    }
    final isOn = _screenOnHolders.isNotEmpty;
    if (wasOn == isOn) return;
    // The two native handlers read their argument differently.
    _screenChannel
        .invokeMethod('setScreenOn', App.isAndroid ? {'set': isOn} : isOn)
        .catchError((e) {
          Log.error("Reader", "Failed to keep the screen on: $e");
        });
  }
}

mixin class _ReaderWindow {
  late WindowFrameController windowFrame;

  bool _isInit = false;

  bool _windowDisposed = false;

  /// Whether the window was already fullscreen when reading began; null until
  /// known. Leaving the reader restores that state, so fullscreen entered
  /// while reading (auto or by shortcut) ends with it, and one the user set
  /// beforehand stays.
  bool? _fullscreenBeforeReading;

  void initReaderWindow() {
    if (!App.isDesktop || _isInit) return;
    windowFrame = WindowFrame.of(App.rootContext);
    windowFrame.addCloseListener(onWindowClose);
    _isInit = true;
    _initFullscreen();
  }

  Future<void> _initFullscreen() async {
    final wasFullscreen = await windowManager.isFullScreen();
    if (_windowDisposed) return;
    _fullscreenBeforeReading = wasFullscreen;
    if (!wasFullscreen && appdata.settings['autoFullscreenOnRead'] == true) {
      WindowFullscreen.set(true);
    }
  }

  void fullscreen() => WindowFullscreen.toggle();

  bool onWindowClose() {
    if (Navigator.of(App.rootContext).canPop()) {
      Navigator.of(App.rootContext).pop();
      return false;
    } else {
      return true;
    }
  }

  void disposeReaderWindow() {
    if (!_isInit) return;
    _windowDisposed = true;
    windowFrame.removeCloseListener(onWindowClose);
    if (_fullscreenBeforeReading == false) {
      WindowFullscreen.set(false);
    }
  }
}

enum ReaderMode {
  galleryLeftToRight('galleryLeftToRight'),
  galleryRightToLeft('galleryRightToLeft'),
  galleryTopToBottom('galleryTopToBottom'),
  continuousTopToBottom('continuousTopToBottom'),
  continuousLeftToRight('continuousLeftToRight'),
  continuousRightToLeft('continuousRightToLeft');

  final String key;

  bool get isGallery => key.startsWith('gallery');

  bool get isContinuous => key.startsWith('continuous');

  const ReaderMode(this.key);

  static ReaderMode fromKey(String key) {
    for (var mode in values) {
      if (mode.key == key) {
        return mode;
      }
    }
    return galleryLeftToRight;
  }
}

abstract interface class _ImageViewController {
  void toPage(int page);

  Future<void> animateToPage(int page);

  /// Continuous mode: turn one page by moving to the adjacent image entry,
  /// crossing chapter join pages and (in seamless mode) chapter boundaries
  /// without rebuilding. The single-chapter page-number model can't reach a
  /// seamless join page or the next chapter's first page (issue #117), and
  /// rebuilding on chapter change reloads the whole chapter (the loading
  /// flash). Returns true if handled; false lets the caller fall back to the
  /// page-number model (gallery, and non-seamless continuous at a boundary).
  bool turnPage(bool forward);

  /// Explicit chapter jump (bottom-bar buttons / drawer). Seamless continuous
  /// mode has a constant key and never remounts, so it scrolls to the target
  /// itself here. Returns false to let keyed modes fall back to the remount path.
  bool jumpToChapter(int chapter, {bool toLastPage = false});

  /// Starts or stops scrolling to match [_AutoPageTurner.autoScrollRunning].
  void syncAutoScroll();

  void handleDoubleTap(Offset location);

  void handleLongPressDown(Offset location);

  void handleLongPressUp(Offset location);

  void handleKeyEvent(KeyEvent event);

  /// Returns true if the event is handled.
  bool handleOnTap(Offset location);

  /// Whether the current page's image is zoomed in (scale above the fit
  /// scale). While zoomed, a single-finger drag pans the image, so the
  /// swipe-to-favorite gesture (#143) and the iOS back swipe (#310) must
  /// stand down to avoid false triggers.
  bool get isImageZoomed;

  Future<Uint8List?> getImageByOffset(Offset offset);

  String? getImageKeyByOffset(Offset offset);
}
