import 'dart:math' as math;

/// Values of the `autoPageTurningMode` reader setting.
const autoTurnModePage = 'page';
const autoTurnModeScroll = 'scroll';

/// `autoPageTurningInterval`, seconds per page.
const autoTurnIntervalMin = 1;
const autoTurnIntervalMax = 20;
const autoTurnIntervalDefault = 5;

/// `autoScrollSpeed`, a level where higher scrolls faster.
const autoScrollSpeedMin = 1;
const autoScrollSpeedMax = 30;
const autoScrollSpeedDefault = 15;

int autoTurnIntervalOf(Object? value) =>
    (value is num ? value.round() : autoTurnIntervalDefault).clamp(
      autoTurnIntervalMin,
      autoTurnIntervalMax,
    );

int autoScrollSpeedOf(Object? value) =>
    (value is num ? value.round() : autoScrollSpeedDefault).clamp(
      autoScrollSpeedMin,
      autoScrollSpeedMax,
    );

/// Whether auto turning scrolls the list instead of turning pages. Gallery
/// modes always turn pages: a pager has nothing to scroll between pages.
bool autoTurnScrolls(String readerModeKey, Object? turnMode) =>
    readerModeKey.startsWith('continuous') && turnMode == autoTurnModeScroll;

/// Scroll speed for [level], in image widths per second (image heights in
/// the horizontal modes). Tied to the image size rather than the screen, a
/// level reads at the same pace on a phone, a tablet and a narrow desktop
/// column. Steps are geometric, ~14% apart, from about a minute per phone
/// screen at the slowest to about a second at the fastest.
double autoScrollWidthsPerSecond(int level) {
  const slowest = 0.04, fastest = 2.0;
  final t =
      (level.clamp(autoScrollSpeedMin, autoScrollSpeedMax) -
          autoScrollSpeedMin) /
      (autoScrollSpeedMax - autoScrollSpeedMin);
  return slowest * math.pow(fastest / slowest, t);
}

/// Moves [distance] logical pixels plus the [carry] left from earlier frames.
///
/// The step is returned in whole device pixels once the scroll is fast enough
/// for that to be the right answer, and untouched when it is not. The two
/// halves of that sentence come from two different failures:
///
///  * **Flooring always** (an early build) freezes the picture for several
///    frames and then jumps a whole pixel, because below one device pixel per
///    frame the floor is exactly zero. Visible as stepping.
///  * **Never snapping** (every build since) leaves the destination at a
///    fractional device pixel, so the GPU bilinear-resamples the whole page
///    every frame with weights equal to the fractional part. At 25 / auto-scroll
///    the step is 13.02 physical px: the weights advance 0.02 per frame and
///    repeat every 50 frames, i.e. the picture pulses in sharpness at **2.9 Hz**
///    — the band the eye is most sensitive to. At 15 the step is 3.37 px, whose
///    phase advances 0.37 per frame (~53 Hz), well above that band, which is
///    why the slower speed never looked wrong.
///
/// So: above [minSnapPhysical] pixels the step is rounded to the grid (with
/// [carry] returning the remainder, so the average speed is exact and the
/// rounding only re-times the motion by a fraction of a frame — well above
/// flicker frequency). Below it the step is continuous, where a fractional
/// offset costs nothing: at that speed the phase advances more than half a
/// turn per frame and aliases out of sight, while snapping would turn a smooth
/// glide into a 0 / 1 px stutter.
(double step, double carry) autoScrollStep(
  double distance,
  double carry,
  double devicePixelRatio,
) {
  if (!distance.isFinite || distance <= 0) return (distance, 0.0);
  if (!devicePixelRatio.isFinite || devicePixelRatio <= 0) {
    return (distance, 0.0);
  }
  final total = distance + carry;
  final physical = total * devicePixelRatio;
  // Keep the previous rounding remainder when the speed crosses the
  // threshold. A negative carry must never reverse a very slow step.
  if (distance * devicePixelRatio < minSnapPhysical) {
    return total > 0 ? (total, 0.0) : (distance, carry);
  }
  final whole = physical.roundToDouble();
  if (whole <= 0) return (distance, 0.0);
  return (whole / devicePixelRatio, total - whole / devicePixelRatio);
}

/// Per-frame distance, in physical pixels, above which a scroll step is
/// snapped to the device pixel grid. See [autoScrollStep].
///
/// 1.5 leaves room for the frame time to wobble by ±10 % without flipping the
/// slow path on and off, and keeps two whole device pixels of motion per frame
/// clear of the boundary.
const double minSnapPhysical = 1.5;
