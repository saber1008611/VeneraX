/// Distributes the displacement received between two display frames over a
/// short, finite window. The weights add to one, including at the start and
/// end of a gesture. No timer or inferred velocity creates extra drag travel.
class ReaderDragMotion {
  double _input = 0;
  double _next = 0;
  double _second = 0;
  double _third = 0;
  double _delayed = 0;

  double get input => _input;
  bool get hasInput => _input != 0;
  bool get pending =>
      hasInput || _next != 0 || _second != 0 || _third != 0 || _delayed != 0;
  double get remaining => _input + _next + _second + _third + _delayed;

  void add(double delta) {
    _input += delta;
  }

  /// At 120+ Hz the convolution of two- and three-frame moving averages
  /// removes both alternate-frame and every-third-frame batching. The delay
  /// is 1.5 frames (10.4 ms at 144 Hz). Shorter windows keep latency bounded
  /// on slower displays.
  double advance(double hz, {double elapsedFrames = 1}) {
    var input = _input;
    _input = 0;
    // After a missed display interval, the next batch contains several
    // frames of travel. Repay it gradually instead of accelerating just
    // after the stall. Ordinary batched input still uses the fixed weights.
    if (elapsedFrames > 1.5 && input * _next > 0 && input.abs() > 2 * _next.abs()) {
      final normal = input / elapsedFrames;
      _delayed += input - normal;
      input = normal;
    }
    if (_delayed != 0) {
      final limit = input * _delayed > 0 ? input.abs() * 0.25 : _delayed.abs();
      final part = _delayed.clamp(-limit, limit);
      input += part;
      _delayed -= part;
    }
    final step = _next;
    _next = _second;
    _second = _third;
    _third = 0;
    if (hz >= 110) {
      _next += input / 3;
      _second += input / 3;
      _third = input / 6;
      return step + input / 6;
    }
    if (hz >= 80) {
      _next += input / 2;
      _second += input / 4;
      return step + input / 4;
    }
    _next += input / 2;
    return step + input / 2;
  }

  void reset() {
    _input = _next = _second = _third = _delayed = 0;
  }
}
