/// TEMPORARY probe: attributes UI-isolate stalls to a call site.
///
/// The reader's frame probe showed frames starting 10-43 ms after their vsync
/// while the UI thread burned ~0 CPU, which means the isolate was *blocked*
/// rather than computing. A blocked isolate cannot say what blocked it, so the
/// suspected synchronous operations report their own duration here and the
/// frame log prints the worst offender of every batch. Delete together with
/// the frame probe once the cause is fixed.
class PerfProbe {
  PerfProbe._();

  /// Only operations slower than this are worth reporting: 4 ms is already
  /// more than half of a 144 Hz frame budget.
  static const int thresholdUs = 4000;

  static final Map<String, int> _maxUs = {};
  static final Map<String, int> _counts = {};
  static final Map<String, int> _hits = {};

  /// Counts an occurrence under [name] without timing it, for "how many of
  /// these happened in this frame" questions (widget builds per frame).
  static void hit(String name) => _hits[name] = (_hits[name] ?? 0) + 1;

  /// Drains the plain counters as `name=N` pairs.
  static String takeHits() {
    if (_hits.isEmpty) return '';
    final parts = _hits.keys.toList()..sort();
    final out = [for (final name in parts) '$name=${_hits[name]}'].join(',');
    _hits.clear();
    return out;
  }

  /// Runs [body] synchronously and records how long it took under [name].
  static T sync<T>(String name, T Function() body) {
    final watch = Stopwatch()..start();
    try {
      return body();
    } finally {
      watch.stop();
      record(name, watch.elapsedMicroseconds);
    }
  }

  static void record(String name, int us) {
    if (us < thresholdUs) return;
    _counts[name] = (_counts[name] ?? 0) + 1;
    if (us > (_maxUs[name] ?? 0)) _maxUs[name] = us;
  }

  /// Drains the collected samples as `name:maxMs/count` pairs.
  static String take() {
    if (_maxUs.isEmpty) return '';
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
