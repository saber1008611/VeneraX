import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart'
    show BuildContext, SingleChildRenderObjectWidget;
import 'package:venera/foundation/reader_jitter_probe.dart';

/// TEMPORARY probe: attributes UI-isolate stalls to a call site.
///
/// The reader's frame probe showed frames starting 10-120 ms after their vsync
/// while the UI thread burned almost no CPU, which means the isolate was
/// *blocked* rather than computing. A blocked isolate cannot say what blocked
/// it, so the suspected operations record themselves here and the stall line
/// prints the last few checkpoints. Delete together with the frame probe once
/// the cause is fixed.
class PerfProbe {
  PerfProbe._();

  /// Only operations slower than this are worth reporting: 4 ms is already
  /// more than half of a 144 Hz frame budget.
  static const int thresholdUs = 4000;

  /// The probes are diagnostic-only. Even with output disabled, every [sync]
  /// used to allocate a `Stopwatch` and push a string into the ring — several
  /// allocations per frame — which feeds the very GC pauses being measured
  /// (`CollectOldGeneration` / `StartConcurrentMarking` inside `NotifyIdle`).
  /// With `probe=off` all entry points are now no-ops and allocate nothing.
  static final bool enabled = ReaderJitterProbe.flag('probe', fallback: false) ||
      ReaderJitterProbe.flag('phase', fallback: false);

  static final Map<String, int> _maxUs = {};
  static final Map<String, int> _counts = {};
  static final Map<String, int> _hits = {};

  /// Name of the [sync] span currently executing, or null outside one.
  ///
  /// A stall reported while this is non-null was caused by that span. It is
  /// usually null: a `Timer` callback cannot preempt synchronous code, so the
  /// watchdog only runs after the span has finished. That is why the ring
  /// below exists.
  static String? _span;

  /// The last few checkpoints crossed on this isolate, oldest first, as
  /// (name, clock µs).
  ///
  /// A single "last mark" was not enough. The reader crosses a post-frame
  /// checkpoint on *every* frame, so that one was always the newest entry and
  /// hid everything before it — the 4.38.2 log showed `mark=sampleJitter`
  /// with `since` equal to the stall duration on all three long freezes, which
  /// looked like an answer but was only the ring's head. Keeping several lets a
  /// stall say "these are the last five things this isolate did, and how long
  /// ago"; the blocking call sits at the end of that list.
  static final List<(String, int)> _recent = [];
  // Eight, not five: one frame now pushes `bF`, `cmBuild`, `entryBuild`,
  // `rawBuild` and `eF`, so a five-deep ring dropped the very mark that says
  // where the layout phase began.
  static const int _recentLimit = 10;

  static final Stopwatch _clock = Stopwatch()..start();

  /// Per-frame wall-clock marks, in [_clock] microseconds.
  ///
  /// `FrameTiming` reports how long the UI thread spent on a frame but not
  /// whether that number is real Dart work. Comparing a frame measured here
  /// against the engine's `buildDuration` for the same run settled it: the
  /// longest Dart frame was 12 ms where the engine reported 13 ms, so the time
  /// is genuinely spent on this isolate and not a scheduling artefact.
  ///
  /// Splitting it further into build / layout / paint was tried with a
  /// `RenderProxyBox` marking `performLayout`, and abandoned: its marks never
  /// survived to the post-frame callback, so every frame reported zeros. Do not
  /// re-add that shape without first proving the marks arrive.
  static int _frameStart = 0;

  /// Called at the end of every frame whose UI work exceeded the budget, with
  /// that frame's duration and the checkpoint trail *as it stood at the end of
  /// that frame*.
  ///
  /// The batch reporting this used to dump the ring instead, which is read when
  /// the engine hands over a batch of `FrameTiming`s - up to ninety frames
  /// later. So the trail described the two frames before the report, never the
  /// slow one, and every slow line printed the same `posSettle/sampleJitter`
  /// pair. Capturing here is the only place that sees the frame's own marks.
  static void Function(int uiUs, String trail)? onSlowFrame;

  static void beginFrame() {
    if (!enabled) return;
    _frameStart = _clock.elapsedMicroseconds;
    _push('bF');
  }

  static void frameEnded() {
    if (!enabled || _frameStart == 0) return;
    final ui = _clock.elapsedMicroseconds - _frameStart;
    _frameStart = 0;
    _uiFrames++;
    if (ui > _uiMaxUs) _uiMaxUs = ui;
    if (ui >= 6000) {
      _uiOver++;
      _push('eF');
      onSlowFrame?.call(ui, nowDoing());
    }
  }

  static int _uiMaxUs = 0;
  static int _uiOver = 0;
  static int _uiFrames = 0;

  /// Drains the frame statistics: the longest Dart-side frame, how many frames
  /// exceeded 6 ms of a 6.9 ms budget, and how many frames were seen at all
  /// (which on its own proves the sampling hook is running).
  static String takeUi() {
    if (!enabled || _uiFrames == 0) return 'ui=none';
    final out = 'uiMax=${_uiMaxUs ~/ 1000} over6=$_uiOver frames=$_uiFrames';
    _uiMaxUs = 0;
    _uiOver = 0;
    _uiFrames = 0;
    return out;
  }

  static void mark(String name) {
    if (enabled) _push(name);
  }

  static void _push(String name) {
    _recent.add((name, _clock.elapsedMicroseconds));
    if (_recent.length > _recentLimit) _recent.removeAt(0);
  }

  /// Open span plus the recent checkpoints, each with its age in ms.
  static String nowDoing() {
    if (!enabled) return '-';
    final now = _clock.elapsedMicroseconds;
    final tail = _recent.isEmpty
        ? '-'
        : _recent.map((e) => '${e.$1}(${(now - e.$2) ~/ 1000})').join(',');
    return 'span=${_span ?? '-'} recent=$tail';
  }

  /// Counts an occurrence under [name] without timing it, for "how many of
  /// these happened in this frame" questions (widget builds per frame).
  static void hit(String name) {
    if (enabled) _hits[name] = (_hits[name] ?? 0) + 1;
  }

  /// Drains the plain counters as `name=N` pairs.
  static String takeHits() {
    if (!enabled || _hits.isEmpty) return '';
    final parts = _hits.keys.toList()..sort();
    final out = [for (final name in parts) '$name=${_hits[name]}'].join(',');
    _hits.clear();
    return out;
  }

  /// Runs [body] synchronously and records how long it took under [name].
  static T sync<T>(String name, T Function() body) {
    if (!enabled) return body();
    final outer = _span;
    _span = name;
    final watch = Stopwatch()..start();
    try {
      return body();
    } finally {
      watch.stop();
      _span = outer;
      record(name, watch.elapsedMicroseconds);
      // Recorded unconditionally, not just above [thresholdUs]: the point is
      // to know which spans ran, not only which were slow.
      if (outer == null) {
        _push('$name!${watch.elapsedMicroseconds ~/ 1000}ms');
      }
    }
  }

  static void record(String name, int us) {
    if (!enabled || us < thresholdUs) return;
    _counts[name] = (_counts[name] ?? 0) + 1;
    if (us > (_maxUs[name] ?? 0)) _maxUs[name] = us;
  }

  /// Drains the collected samples as `name:maxMs/count` pairs.
  static String take() {
    if (!enabled || _maxUs.isEmpty) return '';
    final parts = _maxUs.keys.toList()..sort();
    final out = [
      for (final name in parts)
        '$name:${(_maxUs[name]! / 1000).round()}/${_counts[name]}',
    ].join(',');
    _maxUs.clear();
    _counts.clear();
    return out;
  }
}

/// Marks the layout phase of the frame for [PerfProbe.onSlowFrame].
///
/// The earlier attempt at this died because its marks were read when the
/// engine delivered a batch of ninety `FrameTiming`s, not at the end of the
/// frame that produced them. Wrapping the viewport here and reading the ring in
/// [PerfProbe.frameEnded] keeps the marks attached to their own frame.
class PerfLayoutProbe extends SingleChildRenderObjectWidget {
  const PerfLayoutProbe({required super.child, super.key});

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderPerfLayoutProbe();

  @override
  void updateRenderObject(
    BuildContext context,
    covariant RenderObject renderObject,
  ) {}
}

class _RenderPerfLayoutProbe extends RenderProxyBox {
  @override
  void performLayout() {
    PerfProbe.mark('layIn');
    super.performLayout();
    PerfProbe.mark('layOut');
  }
}
