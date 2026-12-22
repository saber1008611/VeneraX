import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart'
    show BuildContext, GlobalKey, SingleChildRenderObjectWidget;
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/log.dart';

/// TEMPORARY probe: turns "the picture jitters" into numbers.
///
/// Two independent measurements:
///
///  1. **Per-frame geometry** (`sample`). For each page whose box is inside the
///     viewport it records the page's *row* rect, the rect of the thing painted
///     inside it (a `Texture`, a decoded bitmap or the low-res preview) and
///     which of those it is, then compares against the previous frame. A healthy
///     scroll produces no events at all.
///  2. **Content-kind transitions** (`noteKind`). Every page widget reports what
///     it is about to paint, on every build. A change (`prev->tex`, `load->tex`)
///     is logged together with whether that page was visible at the time —
///     which is the only thing that can make a page appear to "change" while
///     nothing moves.
///
/// The second one exists because the first one is blind to the exact moment the
/// user describes: a page that scrolls into the viewport has no previous-frame
/// sample, so `prev == null` and its first frame is skipped.
///
/// Delete this file together with its call sites once the cause is fixed.
class ReaderJitterProbe {
  ReaderJitterProbe._();

  static final ReaderJitterProbe instance = ReaderJitterProbe._();

  /// **Off unless `probe=on` is in `jitter_flags.txt`.**
  ///
  /// This probe walks every mounted page's render boxes and calls
  /// `getTransformTo` on each, once per frame. That is not free: the run the
  /// previous round asked the user to judge reported `uiStalls=[16,11,34,10,
  /// 10,13] ms` on a build where this was unconditional. A build whose stutter
  /// is partly produced by its own instrumentation cannot be used to decide
  /// whether the stutter is fixed, so measurement is now opt-in and the default
  /// build carries only the (branch-taken, skipped) call sites.
  static bool get enabled => _enabledFlag;
  static final bool _enabledFlag = flag('probe', fallback: false);

  /// A/B switches read from `App.dataPath/jitter_flags.txt` on first use, one
  /// `name=on|off` per line. Reading a file means one APK can be measured in
  /// several configurations, so the two runs differ only in the flag rather
  /// than in a rebuild.
  static final Set<String> _flags = _loadFlags();

  static bool flag(String name, {bool fallback = true}) {
    if (_flags.isEmpty) return fallback;
    final value = _flags.firstWhere(
      (line) => line.startsWith('$name='),
      orElse: () => '',
    );
    if (value.isEmpty) return fallback;
    return value.endsWith('=on');
  }

  /// The raw value of `name=<value>`, or null when the flag is absent.
  ///
  /// Used for numeric debug knobs (`autoscroll=15`), which [flag] cannot carry:
  /// it only answers yes/no. Same file, same one-read-per-process rule.
  static String? flagValue(String name) {
    for (final line in _flags) {
      if (line.startsWith('$name=')) return line.substring(name.length + 1);
    }
    return null;
  }

  static Set<String> _loadFlags() {
    // Look in every directory the app can reach. On Android `App.dataPath` is
    // the *internal* application-support directory, which `adb` cannot write to
    // without root, so the external files directory is checked first — that is
    // the one a `adb shell echo > ...` actually lands in.
    final candidates = <String>[
      if (App.externalStoragePath != null) App.externalStoragePath!,
      App.dataPath,
      App.cachePath,
    ];
    for (final dir in candidates) {
      try {
        final file = File('$dir/jitter_flags.txt');
        if (!file.existsSync()) continue;
        final lines = file
            .readAsLinesSync()
            .map((line) => line.trim())
            .where((line) => line.isNotEmpty && !line.startsWith('#'))
            .toSet();
        Log.info('ReaderJitter', 'flags=$dir => ${lines.join(",")}');
        return lines;
      } catch (_) {
        continue;
      }
    }
    Log.info('ReaderJitter', 'flags=none searched=${candidates.join(",")}');
    return <String>{};
  }

  /// Below this the difference is sampling noise, not something an eye reads as
  /// a jump.
  static const double _threshold = 0.25;

  /// Where the reader parks the boundary the pixel probe rasterises.
  static final GlobalKey boundaryKey = GlobalKey();

  // ----- Pixel-level measurement -----
  //
  // Everything above reads Dart-side geometry, and on this bug every one of
  // those numbers stayed at zero while the user still saw the picture jump.
  // That leaves exactly one place the jump can live: the pixels the raster
  // thread produces. This half of the probe rasterises the reader's own layer
  // each frame and cross-correlates a band against the previous frame, so the
  // movement is measured in physical pixels instead of inferred.

  /// Height of the sampled strip, in logical pixels.
  ///
  /// Full width (so a page seam — which spans the whole strip — is inside the
  /// sample) but only a few hundred rows tall, because rasterising the whole
  /// viewport at the device pixel ratio is ~21 MB per frame.
  static const double _stripHeight = 420;

  /// Height of the small window used when only the content check is on.
  static const double _contentWindowHeight = 220;

  /// Rows of the band used for the correlation.
  static const int _bandHeight = 240;

  /// How far the band may move between two frames to still be recognised as
  /// the same content. A fast drag is ~30 logical px/frame, ~70 physical.
  static const int _maxPixelShift = 140;

  Uint8List? _prevBand;
  int _pixelFrames = 0;
  int _pixelSkips = 0;
  int _pixelMismatch = 0;
  double _pixelWorst = 0;
  int _localEvents = 0;
  double _localWorst = 0;
  final List<int> _pixelDeltas = <int>[];

  /// Fractional-part statistics of the scroll offset in physical pixels.
  int _fracFrames = 0;
  int _fracNonZero = 0;
  double _fracWorst = 0;
  double _fracSum = 0;

  /// How many frames had |error| = 0,1,2,...,9+ physical pixels.
  final Map<int, int> _pixelHist = <int, int>{};

  /// Rasterises the reader boundary and measures how far the pixels moved.
  ///
  /// [scrollDelta] is the logical scroll movement of the same frame, so the
  /// comparison is "what the pixels did" against "what the scroll said".
  void samplePixels({
    required double scrollDelta,
    required double devicePixelRatio,
    required bool vertical,
  }) {
    if (!enabled) return;
    // Cheap half: is the picture being drawn on a fractional physical pixel?
    //
    // This matters because every geometry check above measures *positions*,
    // and a fractional offset keeps positions exactly right while making the
    // raster resample the content at a different phase every frame. At a page
    // seam — a hard high-contrast edge between two images — a phase change is
    // visible as the edge shimmering, and it is invisible to any probe that
    // compares rects.
    if (devicePixelRatio > 0) {
      final physical = _pixels * devicePixelRatio;
      final frac = physical - physical.roundToDouble();
      _fracFrames++;
      if (frac.abs() > 0.02) {
        _fracNonZero++;
        _fracWorst = math.max(_fracWorst, frac.abs());
        _fracSum += frac.abs();
      }
    }
    // Second half: did the picture *change* where it did not move?
    //
    // Every other measurement here is about position. This one asks whether the
    // pixels themselves differ once the scroll is compensated for, which is what
    // a seam looks like when two pages are drawn into the same output row at
    // slightly different offsets, or when one page's raster is a frame stale.
    // Without this, a "content changed in place" jitter is indistinguishable
    // from no jitter at all.
    if (!flag('pixel', fallback: false) && !flag('content', fallback: false)) {
      return;
    }
    final ctx = boundaryKey.currentContext;
    final boundary = ctx?.findRenderObject();
    if (boundary is! _ProbeRepaintBoundary || boundary.debugNeedsPaint) {
      _pixelSkips++;
      return;
    }
    // Rasterise at the device pixel ratio, so the strip contains the physical
    // pixels the screen actually receives. Measuring at 1.0 would hide the
    // physical-pixel snapping that is one of the suspects.
    final ratio = devicePixelRatio <= 0 ? 1.0 : devicePixelRatio;
    // Content-only mode samples a much smaller window.
    //
    // Reading a full-width strip back costs ~7 MB per capture, which is slow
    // enough that consecutive captures are many frames apart — and then the
    // alignment search has to cover hundreds of pixels, which it cannot. A
    // small window is cheap enough to sample nearly every frame, and the
    // content check only needs enough rows to recognise a translation.
    final contentOnly =
        !flag('pixel', fallback: false) && flag('content', fallback: false);
    final bounds = contentOnly
        ? Rect.fromLTWH(
            boundary.size.width * 0.25,
            (boundary.size.height - _contentWindowHeight) / 2,
            boundary.size.width * 0.5,
            _contentWindowHeight,
          )
        : Rect.fromLTWH(
            0,
            (boundary.size.height - _stripHeight) / 2,
            boundary.size.width,
            _stripHeight,
          );
    final ui.Image image;
    try {
      image = boundary.rasterize(bounds, ratio);
    } catch (_) {
      _pixelSkips++;
      return;
    }
    final bytes = image
        .toByteData(format: ui.ImageByteFormat.rawRgba)
        .then((data) => data?.buffer.asUint8List());
    final width = image.width;
    final height = image.height;
    unawaited(
      bytes.then((data) {
        image.dispose();
        if (data == null) return;
        if (flag('pixel', fallback: false)) {
          _measureBand(data, width, height, scrollDelta, devicePixelRatio);
        }
        if (flag('content', fallback: false)) {
          _measureContent(data, width, height, scrollDelta, devicePixelRatio);
        }
      }),
    );
  }

  // ----- Content-in-place measurement -----

  Uint8List? _prevContent;
  int _contentWidth = 0;
  int _contentHeight = 0;
  int _contentFrames = 0;
  int _contentChanged = 0;
  int _contentGaps = 0;
  double _contentWorst = 0;

  /// Scroll offset of the capture [_prevContent] came from.
  ///
  /// Compensating with a per-frame delta is wrong here: reading a 7 MB strip
  /// back takes longer than a 144 Hz frame, so consecutive *captures* are often
  /// two or three frames apart. Comparing those with one frame's movement
  /// produces a large residual on every frame, which looks exactly like a real
  /// finding and is not one. Compensating with the difference between the two
  /// captures' own scroll positions is exact however many frames were skipped.
  double? _prevContentPixels;
  final List<double> _contentScores = <double>[];

  /// Compares this frame's strip against the previous one *after* shifting it by
  /// the scroll's own movement.
  ///
  /// If the picture only moved, the residual is zero. Any residual means the
  /// pixels themselves differ at the same content position — a stale page, a
  /// re-bound layer, a seam drawn at a different sub-pixel offset. That is the
  /// one failure mode none of the position probes can see.
  void _measureContent(
    Uint8List rgba,
    int width,
    int height,
    double scrollDelta,
    double dpr,
  ) {
    if (width != _contentWidth || height != _contentHeight) {
      _prevContent = null;
      _contentWidth = width;
      _contentHeight = height;
    }
    final gray = Uint8List(width * height);
    for (var y = 0; y < height; y++) {
      final row = y * width;
      final src = row * 4;
      for (var x = 0; x < width; x++) {
        final i = src + x * 4;
        gray[row + x] =
            ((rgba[i] * 77 + rgba[i + 1] * 150 + rgba[i + 2] * 29) >> 8) & 0xff;
      }
    }
    final prev = _prevContent;
    final prevPixels = _prevContentPixels;
    _prevContent = gray;
    _prevContentPixels = _pixels;
    if (prev == null || prev.length != gray.length || prevPixels == null) {
      return;
    }
    _contentFrames++;

    // Find where this frame's content actually came from in the previous one.
    //
    // Rounding the scroll difference to an integer and comparing directly is
    // hopeless here: the scroll moves by a fractional number of physical pixels
    // every frame, and one pixel of misalignment on dense manga line work is a
    // residual of ~30 levels. Measuring the alignment by correlation instead
    // removes that artefact entirely — the residual then only contains what the
    // pixels genuinely did that a translation cannot explain.
    final measured = _bestShift(gray, prev, width, height, 0, height);
    if (measured == null) {
      _contentGaps++;
      return;
    }
    final expected = (_pixels - prevPixels) * dpr;
    // The alignment the picture actually took, minus the one the scroll asked
    // for. Sub-pixel, because both sides are continuous.
    final error = measured - expected;
    _contentScores.add(error.abs());
    if (_contentScores.length > 32) _contentScores.removeAt(0);
    _contentWorst = math.max(_contentWorst, error.abs());
    if (error.abs() > 0.75) {
      _contentChanged++;
      _event(
        'CONTENT',
        'measured=${measured.toStringAsFixed(2)} '
        'expected=${expected.toStringAsFixed(2)} '
        'err=${error.toStringAsFixed(2)} '
        'scroll=${_pixels.toStringAsFixed(1)}',
      );
    }
  }

  void _flushContent(String reason) {
    if (_contentFrames == 0) return;
    Log.info(
      'ReaderContent',
      'reason=$reason frames=$_contentFrames changed=$_contentChanged '
          'gaps=$_contentGaps worst=${_contentWorst.toStringAsFixed(2)} '
          'mean=${_p(_contentScores, 0.5)} '
          'p90=${_p(_contentScores, 0.9)}',
    );
    _contentFrames = 0;
    _contentChanged = 0;
    _contentGaps = 0;
    _contentWorst = 0;
    _contentScores.clear();
    _prevContent = null;
    _prevContentPixels = null;
  }

  void _measureBand(
    Uint8List rgba,
    int width,
    int height,
    double scrollDelta,
    double dpr,
  ) {
    if (height <= _bandHeight * 2 || width <= 8) return;
    final band = Uint8List(width * height);
    for (var y = 0; y < height; y++) {
      final row = y * width;
      final src = row * 4;
      for (var x = 0; x < width; x++) {
        final i = src + x * 4;
        // Luma is enough for alignment and immune to a colour-only change.
        band[row + x] =
            ((rgba[i] * 77 + rgba[i + 1] * 150 + rgba[i + 2] * 29) >> 8) & 0xff;
      }
    }
    final prev = _prevBand;
    _prevBand = band;
    if (prev == null || prev.length != band.length) return;
    _pixelFrames++;

    // `bestShift` is how far the *previous* frame has to move down to line up
    // with this one: content scrolling up (positive scroll delta) gives a
    // positive shift. A correct frame has it equal to the scroll's own movement,
    // and their difference is what the picture did that the scroll offset did
    // not ask for.
    final expected = scrollDelta * dpr;
    final global = _bestShift(band, prev, width, height, 0, height);
    if (global == null) {
      _pixelMismatch++;
      return;
    }
    final globalErr = global - expected;
    final bucket = globalErr.abs().round().clamp(0, 9);
    _pixelHist[bucket] = (_pixelHist[bucket] ?? 0) + 1;
    _pixelWorst = math.max(_pixelWorst, globalErr.abs());
    if (globalErr.abs() >= 2) {
      _event(
        'PIXEL',
        'moved=${global.toStringAsFixed(2)} '
        'expected=${expected.toStringAsFixed(2)} '
        'err=${globalErr.toStringAsFixed(2)}',
      );
    }

    // Per-band check: split the strip into horizontal bands and measure each
    // one independently. This is the only way to see the user's "a section of
    // the picture jitters": a local band whose movement disagrees with the
    // whole is a seam, a partially-repainted row, or a page that is drawn at a
    // different offset from its neighbours.
    const bands = 8;
    final bandRows = height ~/ bands;
    if (bandRows >= _bandHeight ~/ 3) {
      for (var i = 0; i < bands; i++) {
        final top = i * bandRows;
        final local = _bestShift(band, prev, width, height, top, top + bandRows);
        if (local == null) continue;
        // A local band should move exactly as far as the whole picture did.
        final localErr = local - global;
        if (localErr.abs() >= 2) {
          _localEvents++;
          _localWorst = math.max(_localWorst, localErr.abs());
          _event(
            'LOCAL',
            'band=$i/$bands local=${local.toStringAsFixed(2)} '
            'global=${global.toStringAsFixed(2)} '
            'd=${localErr.toStringAsFixed(2)}',
          );
        }
      }
    }
    _pixelDeltas.add(global.round());
    if (_pixelDeltas.length > 8) _pixelDeltas.removeAt(0);
  }

  /// Best vertical alignment of `prev[from..to)` against `band`, or null when
  /// the band changed content instead of moving.
  ///
  /// Sub-pixel: the integer minimum is refined by fitting a parabola through it
  /// and its two neighbours. Without that, every result is quantised to a whole
  /// physical pixel, which is larger than the effect being looked for.
  double? _bestShift(
    Uint8List band,
    Uint8List prev,
    int width,
    int height,
    int from,
    int to,
  ) {
    final rows = to - from;
    var bestShift = 0;
    var bestScore = double.infinity;
    final scores = <int, double>{};
    for (var s = -_maxPixelShift; s <= _maxPixelShift; s++) {
      final aStart = math.max(from, from - s);
      final aEnd = math.min(to, to - s);
      if (aEnd - aStart < rows ~/ 2) continue;
      var total = 0;
      var count = 0;
      for (var y = aStart; y < aEnd; y += 2) {
        final a = y * width;
        final b = (y + s) * width;
        for (var x = 0; x < width; x += 8) {
          final d = band[a + x] - prev[b + x];
          total += d * d;
          count++;
        }
      }
      if (count == 0) continue;
      final score = total / count;
      scores[s] = score;
      if (score < bestScore) {
        bestScore = score;
        bestShift = s;
      }
    }
    // A band that changed content (a seam crossed it, a page rebound) does not
    // produce a low-error alignment; those samples say nothing about movement.
    if (bestScore > 900) return null;
    final left = scores[bestShift - 1];
    final right = scores[bestShift + 1];
    if (left == null || right == null) return bestShift.toDouble();
    final denom = left - 2 * bestScore + right;
    if (denom.abs() < 1e-9) return bestShift.toDouble();
    final offset = 0.5 * (left - right) / denom;
    return bestShift + offset.clamp(-0.5, 0.5);
  }

  void _flushPixels(String reason) {
    if (_pixelFrames == 0 && _pixelSkips == 0 && _fracFrames == 0) return;
    final hist = <int>[
      for (var i = 0; i <= 9; i++) _pixelHist[i] ?? 0,
    ];
    Log.info(
      'ReaderPixel',
      'reason=$reason frames=$_pixelFrames skips=$_pixelSkips '
          'mismatch=$_pixelMismatch worstErr=${_pixelWorst.toStringAsFixed(2)} '
          'local=$_localEvents(${_localWorst.toStringAsFixed(2)}) hist=${hist.join(",")} '
          'frac=$_fracNonZero/$_fracFrames '
          'fracWorst=${_fracWorst.toStringAsFixed(3)} '
          'fracMean=${(_fracFrames == 0 ? 0 : _fracSum / _fracFrames).toStringAsFixed(3)}',
    );
    _fracFrames = 0;
    _fracNonZero = 0;
    _fracWorst = 0;
    _fracSum = 0;
    _pixelFrames = 0;
    _pixelSkips = 0;
    _pixelMismatch = 0;
    _pixelWorst = 0;
    _localEvents = 0;
    _localWorst = 0;
    _pixelDeltas.clear();
    _pixelHist.clear();
    _prevBand = null;
  }

  /// Cap on per-event lines per scroll session; the summary always prints.
  static const int _maxEvents = 120;

  /// What each page last reported it was painting, written by the page widgets.
  final Map<String, String> _kinds = <String, String>{};

  /// Page names whose row currently intersects the viewport.
  final Set<String> _visible = <String>{};

  final Map<String, _Row> _prev = <String, _Row>{};

  double? _prevPixels;
  double _pixels = 0;

  /// Distance from the viewport's leading edge to the closest page boundary on
  /// the last sampled frame, and how many frames had a seam within 2 px of it.
  double _nearestSeam = double.infinity;
  int _seamAtEdge = 0;

  /// Per-frame scroll deltas, so the *offset itself* can be judged.
  ///
  /// This exists because the geometry check below is blind to it: it compares
  /// each row's movement against the scroll delta, so an offset that jumps
  /// backwards for one frame moves every row with it and the difference stays
  /// zero. If the picture jitters while every rect agrees with the offset, the
  /// offset is what jitters.
  final List<double> _deltas = <double>[];
  int _reversals = 0;
  int _outliers = 0;
  double _worstDelta = 0;
  int _signedDeviations = 0;
  double _worstSigned = 0;
  final List<double> _runDeltas = <double>[];

  int _frames = 0;
  int _events = 0;
  int _geom = 0;
  int _inRow = 0;
  int _size = 0;
  int _enter = 0;
  int _kindVisible = 0;
  int _kindHidden = 0;
  double _worstGeom = 0;
  double _worstInRow = 0;
  double _worstSize = 0;
  final Map<String, int> _perPage = <String, int>{};

  /// Page keys whose content changed since the last frame, with what changed.
  final Map<String, String> _pending = <String, String>{};

  /// Called from the page widgets' `build`. Cheap: one map lookup.
  ///
  /// Visibility is *not* decided here: a widget builds one frame before it is
  /// on screen, and a page in the cache extent builds long before that. The
  /// transition is parked in [_pending] and classified by the next [sample],
  /// which is the first moment the render boxes are real.
  void noteKind(String pageKey, String kind) {
    if (!enabled) return;
    final previous = _kinds[pageKey];
    if (previous == kind) return;
    _kinds[pageKey] = kind;
    if (previous == null) return;
    _pending[pageKey] = '$previous->$kind';
    _event(
      'KIND',
      '${_short(pageKey)} $previous->$kind '
      'scroll=${_pixels.toStringAsFixed(1)}',
    );
  }

  /// One frame's sample.
  ///
  /// [rows] yields `(name, imageKey, box)` for every laid-out entry; only those
  /// whose box intersects [viewport] are compared, so the numbers stay about
  /// what the user can actually see.
  void sample({
    required double pixels,
    required bool vertical,
    required bool reverse,
    required Rect viewport,
    required Iterable<(String, String?, RenderBox)> rows,
    double? viewScale,
    Offset? viewOffset,
  }) {
    if (!enabled) return;
    _frames++;
    _noteView(viewScale, viewOffset);
    final prevPixels = _prevPixels;
    _prevPixels = pixels;
    _pixels = pixels;
    final scrollDelta = prevPixels == null ? 0.0 : pixels - prevPixels;
    _noteDelta(scrollDelta);
    // A reversed horizontal strip counts its offset from the right edge, so the
    // same physical movement has the opposite sign there.
    final expected = vertical
        ? -scrollDelta
        : (reverse ? scrollDelta : -scrollDelta);

    final nowVisible = <String>{};
    // Image keys, not page names: `noteKind` records transitions by image key,
    // so classifying them against page names (`227:96`) never matched and every
    // rebind was counted as "hidden" — which is how a round of measurement
    // concluded the visible content kind never changed while the log was full
    // of `tex->prev` on pages that were on screen.
    final nowVisibleKeys = <String>{};
    _nearestSeam = double.infinity;
    for (final (name, imageKey, row) in rows) {
      if (!row.attached || !row.hasSize) continue;
      final Rect rowRect;
      try {
        rowRect = MatrixUtils.transformRect(
          row.getTransformTo(null),
          Offset.zero & row.size,
        );
      } catch (_) {
        continue;
      }
      final isVisible = rowRect.overlaps(viewport);
      if (!isVisible) continue;
      nowVisible.add(name);
      if (imageKey != null) nowVisibleKeys.add(imageKey);

      final kind = (imageKey == null ? null : _kinds[imageKey]) ?? '-';
      if (!_visible.contains(name)) {
        // First frame this page is inside the viewport: the moment the user
        // describes. Report what it enters with.
        _enter++;
        _event(
          'ENTER',
          '$name kind=$kind scroll=${pixels.toStringAsFixed(1)} '
          'row=${_fmt(rowRect)}',
        );
      }

      Rect? contentRect;
      final content = _findContent(row);
      if (content != null && content.hasSize) {
        try {
          contentRect = MatrixUtils.transformRect(
            content.getTransformTo(null),
            Offset.zero & content.size,
          );
        } catch (_) {
          contentRect = null;
        }
      }
      // How far the *nearest page seam* is from the viewport edge.
      //
      // This is the variable the user actually described: the picture only
      // reads as jittering while a boundary between two pages is inside the
      // viewport. Recording the distance turns "it happens when the seam enters"
      // into a number that can be correlated with every other metric.
      final seamDistance = vertical
          ? math.min(
              (rowRect.top - viewport.top).abs(),
              (rowRect.bottom - viewport.top).abs(),
            )
          : math.min(
              (rowRect.left - viewport.left).abs(),
              (rowRect.right - viewport.left).abs(),
            );
      if (seamDistance < _nearestSeam) _nearestSeam = seamDistance;
      if (seamDistance < 2) _seamAtEdge++;

      final prev = _prev[name];
      _prev[name] = _Row(rowRect, contentRect, kind);
      if (prev == null) continue;

      final scrollAxisMove = vertical
          ? rowRect.top - prev.row.top
          : rowRect.left - prev.row.left;
      final geom = scrollAxisMove - expected;
      if (geom.abs() > _threshold) {
        _geom++;
        _worstGeom = math.max(_worstGeom, geom.abs());
        _event(
          'GEOM',
          '$name key=${_short(imageKey)} d=${geom.toStringAsFixed(2)} '
          'row=${_fmt(rowRect)} scroll=${pixels.toStringAsFixed(1)} '
          'ds=${scrollDelta.toStringAsFixed(1)}',
        );
      }

      if (contentRect != null && prev.content != null) {
        final inRowDx = (contentRect.left - rowRect.left) -
            (prev.content!.left - prev.row.left);
        final inRowDy = (contentRect.top - rowRect.top) -
            (prev.content!.top - prev.row.top);
        final inRow = vertical ? inRowDy : inRowDx;
        if (inRow.abs() > _threshold) {
          _inRow++;
          _worstInRow = math.max(_worstInRow, inRow.abs());
          _event(
            'INROW',
            '$name key=${_short(imageKey)} kind=$kind '
            'd=${inRow.toStringAsFixed(2)} '
            'inRow=${(contentRect.top - rowRect.top).toStringAsFixed(2)} '
            'row=${_fmt(rowRect)} content=${_fmt(contentRect)}',
          );
        }
        final sizeDelta = vertical
            ? (contentRect.height - prev.content!.height)
            : (contentRect.width - prev.content!.width);
        if (sizeDelta.abs() > _threshold) {
          _size++;
          _worstSize = math.max(_worstSize, sizeDelta.abs());
          _event(
            'SIZE',
            '$name key=${_short(imageKey)} kind=$kind '
            'd=${sizeDelta.toStringAsFixed(2)} '
            'size=${contentRect.width.toStringAsFixed(1)}x'
                '${contentRect.height.toStringAsFixed(1)}',
          );
        }
      }
    }

    // Classify the content transitions that happened since the last frame.
    // A change to a page that is on screen this frame is the visible rebind;
    // everything else is the pool recycling pages the user cannot see.
    if (_pending.isNotEmpty) {
      for (final entry in _pending.entries) {
        final onScreen = nowVisibleKeys.contains(entry.key);
        if (onScreen) {
          _kindVisible++;
          _event(
            'REBIND',
            '${_short(entry.key)} ${entry.value} VISIBLE '
            'scroll=${pixels.toStringAsFixed(1)}',
          );
        } else {
          _kindHidden++;
        }
      }
      _pending.clear();
    }

    _visible
      ..clear()
      ..addAll(nowVisible);
    // A page that left the viewport must not be compared against its stale
    // sample when it comes back.
    _prev.removeWhere((name, _) => !nowVisible.contains(name));
  }

  double? _viewScale;
  Offset? _viewOffset;
  int _viewMoves = 0;
  double _worstViewMove = 0;

  /// Watches PhotoView's own transform.
  ///
  /// At 100% zoom this should be exactly `scale = 1` and `position = 0` for the
  /// whole session. Any frame where either differs is the whole picture being
  /// moved by something other than the scroll view — which is precisely the
  /// jitter a per-page geometry check cannot see.
  void _noteView(double? scale, Offset? offset) {
    if (scale == null || offset == null) return;
    final prevScale = _viewScale;
    final prevOffset = _viewOffset;
    _viewScale = scale;
    _viewOffset = offset;
    if (prevScale == null || prevOffset == null) return;
    final dScale = (scale - prevScale).abs();
    final dOffset = (offset - prevOffset).distance;
    final move = math.max(dScale * 1000, dOffset);
    if (move <= 0.05) return;
    _viewMoves++;
    _worstViewMove = math.max(_worstViewMove, move);
    _event(
      'VIEW',
      'dScale=${dScale.toStringAsFixed(5)} '
      'dOffset=${dOffset.toStringAsFixed(3)} '
      'scale=${scale.toStringAsFixed(4)} '
      'pos=${offset.dx.toStringAsFixed(2)},${offset.dy.toStringAsFixed(2)} '
      'scroll=${_pixels.toStringAsFixed(1)}',
    );
  }

  /// Records one frame's scroll delta and flags the two shapes that read as a
  /// jitter to the eye even when every rect agrees with the offset.
  ///
  ///  * a **reversal** — the content moved backwards for a frame during a
  ///    forward drag. This is the classic "pulled back and snapped forward".
  ///  * an **outlier** — a frame that moved far more or far less than its
  ///    neighbours. A slow drag of a few px per frame followed by a 60 px jump
  ///    is a visible lurch.
  ///
  /// Both are reported with the raw numbers so the magnitude is known, not
  /// guessed.
  // ----- Per-frame timing -----

  /// Frame interval and scroll delta of each sampled frame.
  ///
  /// Screen recording cannot answer the question this bug asks: `screenrecord`
  /// emits frames at whatever interval it manages (measured on this tablet:
  /// 9.2–17.1 ms), so a perfectly even scroll still shows a wildly uneven
  /// *pixel displacement per recorded frame*. The only clean measurement is
  /// the one taken inside the app, where both the frame timestamp and the
  /// scroll offset are known exactly.
  final List<double> _frameDt = <double>[];
  final List<double> _frameDelta = <double>[];
  int _frameTraceLines = 0;

  void noteFrame(double dtMs, double delta, double pixels) {
    if (!enabled) return;
    _frameDt.add(dtMs);
    _frameDelta.add(delta.abs());
    // Raw trace, capped: a 4-second drag is ~600 frames, and every log line
    // costs a synchronous write.
    if (flag('frames', fallback: false) && _frameTraceLines < 400) {
      _frameTraceLines++;
      Log.info(
        'ReaderFrame',
        'dt=${dtMs.toStringAsFixed(2)} '
            'd=${delta.toStringAsFixed(2)} '
            'p=${pixels.toStringAsFixed(2)}',
      );
    }
  }

  void _flushFrames(String reason) {
    if (_frameDt.isEmpty) return;
    final dt = List<double>.of(_frameDt)..sort();
    final de = List<double>.of(_frameDelta)..sort();
    double p(List<double> v, double f) =>
        v[((v.length - 1) * f).round().clamp(0, v.length - 1)];
    var moving = 0;
    var zeroWhileMoving = 0;
    for (var i = 0; i < _frameDelta.length; i++) {
      if (_frameDelta[i] > 0.01) moving++;
      if (_frameDelta[i] < 0.01 && _frameDt[i] < 30) zeroWhileMoving++;
    }
    // Coefficient of variation of the per-frame *speed*. A scroll that is
    // uniform in time has a small one even when the frame rate wobbles; a
    // scroll that advances in steps has a large one.
    final speeds = <double>[];
    for (var i = 0; i < _frameDelta.length; i++) {
      if (_frameDt[i] > 0.5 && _frameDelta[i] > 0.05) {
        speeds.add(_frameDelta[i] / _frameDt[i] * 1000);
      }
    }
    var speedCv = 0.0;
    if (speeds.isNotEmpty) {
      final mean = speeds.reduce((a, b) => a + b) / speeds.length;
      if (mean > 0) {
        var v = 0.0;
        for (final s in speeds) {
          v += (s - mean) * (s - mean);
        }
        speedCv = math.sqrt(v / speeds.length) / mean;
      }
    }
    Log.info(
      'ReaderFrame',
      'reason=$reason frames=${_frameDt.length} moving=$moving '
          'zeroStay=$zeroWhileMoving '
          'dtP50=${p(dt, 0.5).toStringAsFixed(2)} '
          'dtP90=${p(dt, 0.9).toStringAsFixed(2)} '
          'dtMax=${p(dt, 1).toStringAsFixed(2)} '
          'dP50=${p(de, 0.5).toStringAsFixed(2)} '
          'dP90=${p(de, 0.9).toStringAsFixed(2)} '
          'dMax=${p(de, 1).toStringAsFixed(2)} '
          'speedCV=${speedCv.toStringAsFixed(3)}',
    );
    _frameDt.clear();
    _frameDelta.clear();
  }

  // ----- Content-dimension changes -----

  /// How often the scrollable's own content size changed, and by how much.
  ///
  /// The symptom is tied to a page entering or leaving the viewport — and that
  /// is exactly when a sliver's scroll extent can change: a child is built with
  /// an estimated height, then re-laid out at its real one, and every page
  /// below it moves. `ScrollPosition.applyContentDimensions` is where that
  /// becomes a pixel correction, so it is where the jump has to be counted. A
  /// non-zero delta here during a scroll *is* the reflow, whichever widget
  /// caused it.
  int _extentChanges = 0;
  double _worstExtentChange = 0;
  int _extentTraceLines = 0;

  void noteExtent({
    required double dMin,
    required double dMax,
    required double pixelsBefore,
    required double pixelsAfter,
    required String tag,
  }) {
    // Independent of [enabled]: this is the one probe cheap enough to leave on
    // in a production build (it only fires when the content extent actually
    // changes, not per frame), and it answers the question the per-frame
    // geometry probes cannot: whether a page entering the viewport resized the
    // sliver, which makes Flutter correct the scroll offset and shifts
    // everything on screen.
    if (!ReaderJitterProbe.flag('extent', fallback: true)) return;
    _extentChanges++;
    final worst = math.max(dMin.abs(), dMax.abs());
    if (worst > _worstExtentChange) _worstExtentChange = worst;
    if (_extentTraceLines < 300) {
      _extentTraceLines++;
      Log.info(
        'ReaderExtent',
        'tag=$tag dMin=${dMin.toStringAsFixed(2)} '
            'dMax=${dMax.toStringAsFixed(2)} '
            'pix ${pixelsBefore.toStringAsFixed(1)}'
            '->${pixelsAfter.toStringAsFixed(1)}',
      );
    }
  }

  void _noteDelta(double delta) {
    if (delta == 0 && _frames <= 2) return;
    final direction = delta.sign;
    // Only judge frames while the strip is actually moving. A finger lift and
    // the start of a fling both produce a legitimately large change of speed.
    if (_deltas.length >= 3 && direction != 0) {
      final recent = _deltas.sublist(_deltas.length - 3);
      final base = recent.reduce((a, b) => a + b) / recent.length;
      // Backwards against a clearly forward (or backward) run.
      if (base.abs() > 0.5 && direction != base.sign && delta.abs() > 1.0) {
        _reversals++;
        _event(
          'REVERSE',
          'delta=${delta.toStringAsFixed(2)} '
          'recent=${recent.map((d) => d.toStringAsFixed(1)).join("/")} '
          'scroll=${_pixels.toStringAsFixed(1)}',
        );
      }
      // Absolute deviation, not a ratio.
      //
      // The ratio test above (2.5x) is nearly useless for this bug: a slow drag
      // moves ~5 logical px per frame, so a 3 px lurch inside it is only 0.6x
      // and passes. What the eye registers is a frame that moves a *visibly
      // different distance* from its neighbours, and 2 logical px (~4.6 physical
      // at dpr 2.325) is already a clear step. Compare against the deviation in
      // absolute terms and also track how uneven the whole run is, because a
      // steady 5,5,5,8,5 is exactly the reported "it steps" and a steady
      // 5,5,5,5,5 is not.
      final deviation = (delta.abs() - base.abs()).abs();
      if (base.abs() > 0.5 && deviation >= 2.0) {
        _outliers++;
        _worstDelta = math.max(_worstDelta, deviation);
        _event(
          'DELTA',
          'd=${delta.toStringAsFixed(2)} base=${base.toStringAsFixed(2)} '
          'dev=${deviation.toStringAsFixed(2)} '
          'scroll=${_pixels.toStringAsFixed(1)}',
        );
      }
      // Signed deviation: the frame moved in the right direction but too far or
      // not far enough. This is the shape that reads as a hitch.
      final signed = delta - base;
      if (base.abs() > 0.5 && signed.abs() >= 2.0) {
        _signedDeviations++;
        _worstSigned = math.max(_worstSigned, signed.abs());
      }
      _runDeltas.add(delta.abs());
    }
    _deltas.add(delta);
    if (_deltas.length > 8) _deltas.removeAt(0);
  }

  static String _p(List<double> values, double fraction) {
    if (values.isEmpty) return '0.0';
    final sorted = List<double>.of(values)..sort();
    final i = (sorted.length * fraction).clamp(0, sorted.length - 1).toInt();
    return sorted[i].toStringAsFixed(1);
  }

  /// Logs and clears the session totals. Called when the scroll comes to rest.
  void flush(String reason) {
    if (!enabled) return;
    if (_frames == 0 && _events == 0) return;
    Log.info(
      'ReaderJitter',
      'reason=$reason frames=$_frames events=$_events '
          'enter=$_enter geom=$_geom(${_worstGeom.toStringAsFixed(2)}) '
          'inRow=$_inRow(${_worstInRow.toStringAsFixed(2)}) '
          'size=$_size(${_worstSize.toStringAsFixed(2)}) '
          'kindVisible=$_kindVisible kindHidden=$_kindHidden '
          'reverse=$_reversals deltaOutliers=$_outliers'
          '(${_worstDelta.toStringAsFixed(1)}) '
          'signed=$_signedDeviations(${_worstSigned.toStringAsFixed(1)}) '
          'extentChanges=$_extentChanges'
          '(${_worstExtentChange.toStringAsFixed(1)}) '
          'runP50=${_p(_runDeltas, 0.5)} runP90=${_p(_runDeltas, 0.9)} '
          'runMax=${_p(_runDeltas, 1.0)} seamEdge=$_seamAtEdge '
          'viewMoves=$_viewMoves(${_worstViewMove.toStringAsFixed(2)}) '
          'pages=${_perPage.entries.map((e) => '${e.key}:${e.value}').join(',')}',
    );
    _deltas.clear();
    _reversals = 0;
    _outliers = 0;
    _worstDelta = 0;
    _signedDeviations = 0;
    _worstSigned = 0;
    _runDeltas.clear();
    _nearestSeam = double.infinity;
    _seamAtEdge = 0;
    _flushContent(reason);
    _viewMoves = 0;
    _worstViewMove = 0;
    _flushPixels(reason);
    _flushFrames(reason);
    _frames = 0;
    _events = 0;
    _extentChanges = 0;
    _worstExtentChange = 0;
    _geom = 0;
    _inRow = 0;
    _size = 0;
    _enter = 0;
    _kindVisible = 0;
    _kindHidden = 0;
    _worstGeom = 0;
    _worstInRow = 0;
    _worstSize = 0;
    _perPage.clear();
  }

  void _event(String type, String detail) {
    _events++;
    final name = detail.split(' ').first;
    _perPage[name] = (_perPage[name] ?? 0) + 1;
    if (_events > _maxEvents) return;
    Log.info('ReaderJitter', '$type $detail');
  }

  static RenderBox? _findContent(RenderObject node) {
    if (node is TextureBox) return node;
    if (node is RenderImage) return node;
    RenderBox? found;
    node.visitChildren((child) {
      if (found != null) return;
      found = _findContent(child);
    });
    return found;
  }

  static String _fmt(Rect r) =>
      '${r.left.toStringAsFixed(1)},${r.top.toStringAsFixed(1)} '
      '${r.width.toStringAsFixed(1)}x${r.height.toStringAsFixed(1)}';

  static String _short(String? key) {
    if (key == null) return '-';
    if (key.length <= 28) return key;
    return '...${key.substring(key.length - 24)}';
  }
}

class _Row {
  const _Row(this.row, this.content, this.kind);

  final Rect row;
  final Rect? content;
  final String kind;
}

/// A repaint boundary that can rasterise an arbitrary sub-rect of itself.
///
/// [RenderRepaintBoundary.toImageSync] only ever captures the whole box, and at
/// the device pixel ratio a full viewport is ~21 MB per frame. [layer] is
/// `@protected`, so the only way to reach [OffsetLayer.toImageSync] with custom
/// bounds is from inside a subclass — which is all this is.
class _ProbeRepaintBoundary extends RenderRepaintBoundary {
  ui.Image rasterize(Rect bounds, double pixelRatio) {
    final offsetLayer = layer! as OffsetLayer;
    return offsetLayer.toImageSync(bounds, pixelRatio: pixelRatio);
  }
}

/// The widget half of [_ProbeRepaintBoundary].
class ProbeRepaintBoundary extends SingleChildRenderObjectWidget {
  const ProbeRepaintBoundary({super.key, super.child});

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _ProbeRepaintBoundary();
}

/// Per-frame motion trace: the scroll offset itself, one sample per frame.
///
/// The probe above answers "is the picture in the right place". It cannot
/// answer "did it get there smoothly", because it samples *results*: a picture
/// that is always correctly placed but arrives as 0 / 3x / 0 / 3x throws no
/// geometry event at all, and that is exactly what a burst of batched pointer
/// samples looks like. So this trace samples the other sequence — the one the
/// eye integrates.
///
/// Cheap enough to leave on in a release build: one subtraction and two array
/// writes per frame, plus a handful of log lines when a drag ends. It walks no
/// render objects, so unlike [ReaderJitterProbe] it does not perturb the frames
/// it measures. `motion=off` in `jitter_flags.txt` disables it.
class ReaderMotionTrace {
  ReaderMotionTrace._();

  static final ReaderMotionTrace instance = ReaderMotionTrace._();

  static const int _capacity = 4000;

  final Float64List _dt = Float64List(_capacity);
  final Float64List _d = Float64List(_capacity);

  /// Wall-clock time of each sample, so a frame reported here can be lined up
  /// with the `ReaderKind` lines a page writes when its texture lands. That
  /// comparison is the whole point of this trace: a burst that coincides with
  /// a page swapping preview for texture is a *content* jump, one that does
  /// not is a *timing* jump, and the fix is completely different.
  final Float64List _t = Float64List(_capacity);

  /// Drag delta the scroll position was *handed* on this frame, before any
  /// smoothing. Compared against `d`, it splits a still frame in two:
  /// `r > 0, d == 0` is our own redistribution holding the motion back, while
  /// `r == 0, d == 0` means Android delivered no pointer sample at all.
  final Float64List _r = Float64List(_capacity);

  /// Screen-space Y of one page's top edge, per frame.
  ///
  /// [pixels] and [_d] measure the *scroll offset*. A page that is partly
  /// scrolled off the top has to move by exactly `-d` on screen; if it does
  /// not, the layout moved the content while the offset stood still, and that
  /// is the only way the picture can jump with a clean position curve. The
  /// difference is what [_yk] guards: it holds the page's identity, because a
  /// change of anchor is not a jump.
  final Float64List _y = Float64List(_capacity);
  final List<String> _yk = List<String>.filled(_capacity, '');
  int _n = 0;
  Duration? _stamp;
  double? _pixels;

  /// Device pixel ratio of the frame being sampled.
  ///
  /// Only the phase report below uses it, and it is set by the caller rather
  /// than read from a context because [onFrame] runs in a bare frame callback.
  double devicePixelRatio = 1.0;

  // ----- Per-page residual -----
  //
  // [_y]/[_yk] compare one page against itself and give up when the anchor
  // changes, which is exactly the frame a new page arrives. This tracks every
  // laid-out page instead: each one's screen `y` minus the motion the scroll
  // offset accounts for must be zero, on every frame, whatever else is
  // happening. Non-zero means the layout moved content that the offset did not,
  // and that is the only way a page can visibly shift as it enters.
  Map<String, double> _prevPages = const {};
  int _pageJumpCount = 0;
  int _pageJumpSamples = 0;
  double _pageJumpMax = 0;
  String _pageJumpKey = '';
  double _pageJumpAt = 0;
  double _pageJumpDelta = 0;

  /// Consecutive frames with no movement, used to decide a burst is over.
  int _still = 0;

  /// Off unless asked for.
  ///
  /// This used to default to on, which meant a reader with `probe=off` still
  /// walked every laid-out page's `RenderBox` and built a `Map` on *every
  /// frame* — tens of `localToGlobal` calls and an allocation per frame, inside
  /// a 6.9 ms budget, on the thread that is supposed to be idle by the time the
  /// frame is rasterised. Any measurement taken with it running was measuring
  /// itself.
  bool get _enabled => ReaderJitterProbe.flag('motion', fallback: false);

  bool get enabled => _enabled;

  void reset() {
    _n = 0;
    _stamp = null;
    _pixels = null;
    _still = 0;
    _prevPages = const {};
  }

  /// Feed one frame. Call from a persistent frame callback, after layout.
  ///
  /// [anchorY] is the screen-space top edge of the page crossing the viewport's
  /// leading edge, and [anchorKey] its identity; [double.nan]/empty when no
  /// page is straddling it. See [_y].
  void onFrame(
    Duration stamp,
    double pixels, {
    double received = double.nan,
    double anchorY = double.nan,
    String anchorKey = '',
    Map<String, double> pages = const {},
  }) {
    if (!_enabled) return;
    final lastStamp = _stamp;
    final lastPixels = _pixels;
    _stamp = stamp;
    _pixels = pixels;
    if (lastStamp == null || lastPixels == null) {
      _prevPages = pages;
      return;
    }
    final dt = (stamp - lastStamp).inMicroseconds / 1000000.0;
    if (dt <= 0) {
      _prevPages = pages;
      return;
    }
    if (dt > 0.05) {
      // The chain was idle — no frames were produced at all — or the app was
      // backgrounded. That gap is not a sample, and reading it as one frame of
      // very slow movement would corrupt every average. Report the burst that
      // ended before it and start over from here, with the stamp already
      // advanced so the first real frame of the next drag is measured.
      // The page comparison is skipped for the same reason: a layout that had
      // 200 ms to settle is not a jump.
      _report();
      _n = 0;
      _still = 0;
      _prevPages = pages;
      return;
    }
    // Per-page residual, before the record is kept: a page that arrives on
    // screen has to move by exactly `-delta`, and every page already on screen
    // with it. A page missing from the previous frame is skipped, not treated
    // as zero — it has no position to compare against yet.
    if (pages.isNotEmpty && _prevPages.isNotEmpty) {
      final delta = pixels - lastPixels;
      for (final entry in pages.entries) {
        final previous = _prevPages[entry.key];
        if (previous == null) continue;
        _pageJumpSamples++;
        final residual = (entry.value - previous) + delta;
        if (residual.abs() < 0.5) continue;
        _pageJumpCount++;
        if (residual.abs() > _pageJumpMax) {
          _pageJumpMax = residual.abs();
          _pageJumpKey = entry.key;
          _pageJumpAt = DateTime.now().millisecondsSinceEpoch.toDouble();
          _pageJumpDelta = residual;
        }
      }
    }
    _prevPages = pages;
    if (_n < _capacity) {
      _dt[_n] = dt;
      _d[_n] = pixels - lastPixels;
      _r[_n] = received;
      _t[_n] = DateTime.now().millisecondsSinceEpoch.toDouble();
      _y[_n] = anchorY;
      _yk[_n] = anchorKey;
      _n++;
    }
    // Steady auto-scroll never goes still, so the "still" trigger below would
    // never fire and nothing would ever be reported. Dump a window every ~4 s
    // instead; the numbers are per-window averages, so they stay comparable.
    if (_n >= 600) {
      _report();
      _still = 0;
      return;
    }
    if ((pixels - lastPixels).abs() < 0.01) {
      // ~0.14 s of stillness at 144 Hz while frames are still being produced:
      // the gesture is over, so this drag's numbers are complete.
      if (++_still >= 20) {
        _report();
        reset();
      }
    } else {
      _still = 0;
    }
  }

  double _meanDt(int n) {
    var s = 0.0;
    for (var i = 0; i < n; i++) {
      s += _dt[i];
    }
    return s / n;
  }

  void _report() {
    final n = _n;
    _n = 0;
    // Reported independently of the frame window: a jump is the one measurement
    // that must survive a window too short to average.
    final jumps = _pageJumpCount;
    final samples = _pageJumpSamples;
    final pageMax = _pageJumpMax;
    final pageKey = _pageJumpKey;
    final pageAt = _pageJumpAt;
    final pageDelta = _pageJumpDelta;
    _pageJumpCount = 0;
    _pageJumpSamples = 0;
    _pageJumpMax = 0;
    _pageJumpKey = '';
    _pageJumpAt = 0;
    _pageJumpDelta = 0;
    if (samples > 0) {
      Log.info(
        'ReaderMotion',
        'pagejump frames=$jumps/$samples max=${pageMax.toStringAsFixed(1)}px '
            'worst=${pageDelta.toStringAsFixed(1)}px at=${pageAt.toInt()} '
            'page=$pageKey',
      );
    }
    if (n < 8) return;
    var absSum = 0.0;
    var maxDt = 0.0;
    for (var i = 0; i < n; i++) {
      absSum += _d[i].abs();
      if (_dt[i] > maxDt) maxDt = _dt[i];
    }
    final meanAbs = absSum / n;
    // A reader sitting still, or a single stray pixel: nothing to judge.
    if (meanAbs < 0.05) return;

    var still = 0;
    var bursts = 0;
    var longGaps = 0;
    for (var i = 0; i < n; i++) {
      if (_d[i].abs() < 0.05) still++;
      if (_d[i].abs() > meanAbs * 2.5) bursts++;
      if (_dt[i] > 0.012) longGaps++;
    }

    // Velocity per frame, and the break in it from the frame before.
    final v = Float64List(n);
    final dv = Float64List(n);
    var prev = 0.0;
    for (var i = 0; i < n; i++) {
      v[i] = _d[i] / _dt[i];
      dv[i] = v[i] - prev;
      prev = v[i];
    }

    Log.info(
      'ReaderMotion',
      'frames=$n meanAbsD=${meanAbs.toStringAsFixed(2)} '
          'dtAvg=${(_meanDt(n) * 1000).toStringAsFixed(2)}ms '
          'dtMax=${(maxDt * 1000).toStringAsFixed(1)}ms '
          'still=$still longGaps=$longGaps bursts=$bursts',
    );

    // Layout jumps: the anchor page failed to follow the offset. `jump` is the
    // residual after subtracting the motion the offset accounts for, so a
    // clean frame reads 0 no matter how fast the scroll is.
    var jumpFrames = 0;
    var anchored = 0;
    var maxJump = 0.0;
    var jumpSum = 0.0;
    var maxD = 0.0;
    final jumpAt = <int>[];
    for (var i = 1; i < n; i++) {
      if (_d[i].abs() > maxD) maxD = _d[i].abs();
      if (_y[i].isNaN || _y[i - 1].isNaN) continue;
      if (_yk[i].isEmpty || _yk[i] != _yk[i - 1]) continue;
      anchored++;
      final jump = (_y[i] - _y[i - 1]) + _d[i];
      if (jump.abs() < 0.5) continue;
      jumpFrames++;
      jumpSum += jump.abs();
      if (jump.abs() > maxJump) maxJump = jump.abs();
      jumpAt.add(i);
    }
    // Always reported, even at zero jumps: `anchored/n` is what says whether
    // the anchor existed at all, and a run of 0/n would otherwise look like a
    // clean bill of health instead of a broken measurement.
    Log.info(
      'ReaderMotion',
      'anchor frames=$anchored/$n jumps=$jumpFrames '
          'maxJump=${maxJump.toStringAsFixed(1)}px '
          'avgJump=${jumpFrames == 0 ? '0' : (jumpSum / jumpFrames).toStringAsFixed(1)}px '
          'maxD=${maxD.toStringAsFixed(1)}px',
    );

    // Sub-pixel sampling phase.
    //
    // This is the one quantity that predicts the artefact the geometry probes
    // kept missing. The page is a texture drawn at a fractional destination;
    // the GPU bilinear-resamples it, and the interpolation weights *are* the
    // fractional part of the destination. If the per-frame phase step is tiny,
    // the weights sweep slowly and the whole picture pulses in sharpness at
    // `step * fps` — at 13.02 physical px per frame and 144 Hz that is 2.9 Hz,
    // squarely in the eye's most sensitive band. A step near 0.5 aliases to
    // Nyquist and is invisible; a step of 0 means the offset is on the grid
    // and nothing is resampled at all.
    //
    // `frac` is folded to the nearest edge (0.98 reads as 0.02) because the
    // phase moved the same distance either way, and `frac == 0` is the healthy
    // reading.
    final dpr = devicePixelRatio;
    if (dpr.isFinite && dpr > 0) {
      var fracSum = 0.0;
      var fracN = 0;
      for (var i = 0; i < n; i++) {
        if (_d[i].abs() < 0.05) continue;
        final step = (_d[i] * dpr).abs();
        var frac = step - step.floorToDouble();
        if (frac > 0.5) frac = 1 - frac;
        fracSum += frac;
        fracN++;
      }
      if (fracN > 0) {
        final meanFrac = fracSum / fracN;
        final fps = 1 / _meanDt(n);
        // Phase repeats every 1/meanFrac frames; its frequency is the inverse.
        final cycleHz = meanFrac * fps;
        Log.info(
          'ReaderMotion',
          'phase step=${meanFrac.toStringAsFixed(4)} '
              'cycleHz=${cycleHz.toStringAsFixed(2)} '
              'dpr=${dpr.toStringAsFixed(3)} '
              '${cycleHz == 0 || cycleHz >= 12 ? 'ok' : 'LOWFREQ'}',
        );
      }
    }
    if (jumpAt.isNotEmpty) {
      jumpAt.sort((a, b) {
        final ja = ((_y[a] - _y[a - 1]) + _d[a]).abs();
        final jb = ((_y[b] - _y[b - 1]) + _d[b]).abs();
        return jb.compareTo(ja);
      });
      for (final i in jumpAt.take(4)) {
        final jump = (_y[i] - _y[i - 1]) + _d[i];
        final seq = StringBuffer();
        for (var k = i - 2; k <= i + 2; k++) {
          seq.write(
            '[d=${_d[k].toStringAsFixed(1)}'
            ' y=${_y[k].isNaN ? '-' : _y[k].toStringAsFixed(1)}]',
          );
        }
        Log.info(
          'ReaderMotion',
          'jumpat i=$i t=${_t[i].toInt()} jump=${jump.toStringAsFixed(1)}px '
              'page=${_yk[i]} $seq',
        );
      }
    }

    // The four worst velocity breaks, each with the two frames either side, so
    // a burst is visible as a shape rather than a single number.
    final worst = <int>[];
    for (var i = 2; i < n - 2; i++) {
      if (worst.length < 4) {
        worst.add(i);
        worst.sort((a, b) => dv[b].abs().compareTo(dv[a].abs()));
      } else if (dv[i].abs() > dv[worst.last].abs()) {
        worst[worst.length - 1] = i;
        worst.sort((a, b) => dv[b].abs().compareTo(dv[a].abs()));
      }
    }
    for (final i in worst) {
      final seq = StringBuffer();
      for (var k = i - 2; k <= i + 2; k++) {
        seq.write(
          '[dt=${(_dt[k] * 1000).toStringAsFixed(1)}'
          ' d=${_d[k].toStringAsFixed(1)}'
          '${_r[k].isNaN ? '' : ' r=${_r[k].toStringAsFixed(1)}'}]',
        );
      }
      Log.info(
        'ReaderMotion',
        'break i=$i t=${_t[i].toInt()} dv=${dv[i].toStringAsFixed(0)}px/s $seq',
      );
    }
  }
}
