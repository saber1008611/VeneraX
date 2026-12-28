/// Distributes the displacement received between two display frames over a
/// short, finite window. The weights add to one, including at the start and
/// end of a gesture. No timer or inferred velocity creates extra drag travel.
class ReaderDragMotion {
  double _input = 0;
  double _next = 0;
  double _second = 0;
  double _third = 0;
  double _delayed = 0;
  double _normalBatch = 0;
  double _previousStep = 0;
  double _residual = 0;
  int _steadyTicks = 0;

  double get input => _input;
  bool get hasInput => _input != 0;
  bool get pending =>
      hasInput ||
      _next != 0 ||
      _second != 0 ||
      _third != 0 ||
      _delayed != 0 ||
      _residual != 0;
  double get remaining =>
      _input + _next + _second + _third + _delayed + _residual;

  void add(double delta) {
    _input += delta;
  }

  int _inputFrames = 0;
  int _emptyFrames = 0;
  int _spacedBatches = 0;
  int _sinceDoubleGap = 0;
  bool _lateBatch = false;

  // A single missed sample while mounting a new row is not a new touch
  // frequency. Require repeated gaps to switch a dense stream to 48/72 Hz.
  // At drag start allow a small, regularly batched sample to establish pace.
  int get _gapAllowance {
    if (_lateBatch || _delayed != 0) return 0;
    if (_inputFrames < 2) return _spacedBatches == 1 ? 2 : 0;
    if (_spacedBatches < 2) return 0;
    return _sinceDoubleGap < 5 ? 2 : 1;
  }

  // An up event during this grace period can end the drag before the
  // third tick. A stationary release must not flush the frozen distance.
  bool get brakingOnHold => !hasInput && _emptyFrames > _gapAllowance;

  /// Only used for Android lists while the finger is still down. Keep the
  /// reader kernel on input ticks and on confirmed periodic sample gaps.
  double advanceHeld(double hz, {double elapsedFrames = 1}) {
    if (hasInput) {
      if (_emptyFrames > 0 && (remaining - _input) * _input < 0) {
        // A reversal confirms the stop even if the next batch arrived early.
        final delta = _input;
        reset();
        add(delta);
      }
      if (_inputFrames == 0) {
        _spacedBatches = _input.abs() <= 18 ? 1 : 0;
      } else if (_emptyFrames == 0) {
        _spacedBatches = 0;
      } else if (_spacedBatches < 2) {
        _spacedBatches++;
      }
      _sinceDoubleGap = _emptyFrames >= 2 ? 0 : _sinceDoubleGap + 1;
      _lateBatch = elapsedFrames > 1.5;
      _emptyFrames = 0;
      _inputFrames++;
    } else {
      // Count real callbacks. A single slow frame isn't three independent
      // samples, and no stalled frame should pay back old distance on hold.
      _emptyFrames++;
      if (elapsedFrames > 1.5) _lateBatch = true;
      if (brakingOnHold && remaining.abs() > 0.5) {
        if (!_lateBatch && _delayed == 0 && hz >= 110 && _emptyFrames == 1) {
          final bridge = (_next * 0.75).clamp(-2.5, 2.5);
          _next -= bridge;
          return bridge;
        }
        if (_emptyFrames >= 3) reset();
        return 0;
      }
    }
    final step = advance(hz, elapsedFrames: elapsedFrames);
    if (!pending) reset();
    return step;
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
    if (elapsedFrames > 1.5 && input * _next > 0) {
      // A late batch can be just under two normal steps. A hard cutoff
      // makes almost identical batches produce very different movement.
      // Keep a regular-sized sample intact if only the ticker was late.
      final magnitude = input.abs();
      final normal = (magnitude / elapsedFrames).clamp(
        _next.abs().clamp(0.0, magnitude),
        magnitude,
      );
      // A sustained lower refresh rate must not build up seconds of lag.
      // Allow extra room only on the tick that spans a long interruption.
      // Otherwise a backlog from earlier ticks forces the entire new batch
      // through at once, even when its measured duration is known.
      final capacity = 4 + (elapsedFrames - 2).clamp(0.0, 10.0);
      final room = (normal * capacity - _delayed.abs()).clamp(0.0, magnitude);
      final defer = input.sign * (magnitude - normal).clamp(0.0, room);
      if (defer != 0) {
        _normalBatch = normal;
        _delayed += defer;
        input -= defer;
      }
    }
    if (_delayed != 0) {
      // An empty event batch is common on high-refresh displays. Feed
      // at most one normal step into that gap, never the whole backlog.
      double limit;
      if (input == 0) {
        limit = _normalBatch;
      } else if (input * _delayed > 0) {
        // Ease back from an exceptional backlog. Large input batches
        // already cover that distance and need no extra acceleration.
        final extra = (_delayed.abs() - 4 * _normalBatch).clamp(
          0.0,
          10 * _normalBatch,
        );
        final headroom = (2 * _normalBatch - input.abs()).clamp(
          0.0,
          _normalBatch,
        );
        limit = input.abs() * 0.09 + (extra * 0.08).clamp(0.0, headroom);
      } else {
        // On reversal the new input cancels part of the backlog.
        limit = input.abs() + _normalBatch;
      }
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
      return _steadyStep(step + input / 6, input);
    }
    // A refresh-rate change must also drain the previous filter.
    final unfiltered = step + _residual;
    _residual = _previousStep = 0;
    _steadyTicks = 0;
    if (hz >= 80) {
      _next += input / 2;
      _second += input / 4;
      return unfiltered + input / 4;
    }
    _next += input / 2;
    return unfiltered + input / 2;
  }

  // Even with regular display timestamps the input stream occasionally
  // alternates between a short batch and a catch-up batch. Smooth only
  // after the four-tick startup ramp. A sharp drop at the end of the
  // initial touch slop or a deliberate brake should not start smoothing.
  // Keep the difference in the pending distance for lift and reversal.
  double _steadyStep(double step, double input) {
    final previous = _previousStep;
    final carry = _residual;
    _residual = 0;
    if (step * previous <= 0 || step * input < 0) _steadyTicks = 0;
    if (_steadyTicks >= 4 &&
        step * _next > 0 &&
        (carry != 0 || step.abs() > previous.abs() * 0.6) &&
        step.abs() > 1 &&
        previous.abs() > 1) {
      // At most 0.45 of a step, and never borrow more than is already
      // queued for the next frame. No extra drain frame after a stop.
      final limit = (previous.abs() * 0.45).clamp(0.0, _next.abs());
      _residual = (carry * 0.84 + (step - previous) * 0.65).clamp(
        -limit,
        limit,
      );
    }
    if (step != 0 && _steadyTicks < 4) _steadyTicks++;
    return _previousStep = step + (carry - _residual);
  }

  void reset() {
    _inputFrames = _emptyFrames = _sinceDoubleGap = 0;
    _spacedBatches = 0;
    _lateBatch = false;
    _previousStep = _residual = 0;
    _steadyTicks = 0;
    _input = _next = _second = _third = _delayed = _normalBatch = 0;
  }
}
