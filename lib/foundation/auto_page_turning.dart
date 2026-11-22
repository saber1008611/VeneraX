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
/// The step is returned unrounded. It used to be floored to whole device
/// pixels to stop a slow scroll from resampling the page onto a new sub-pixel
/// offset every frame. That traded a real defect for a worse one: below one
/// device pixel per frame the floor produces a step of exactly zero, so the
/// picture stays frozen for several frames and then jumps a whole pixel. On a
/// slow auto-scroll that is visible as the content moving in steps, on both a
/// 144 Hz tablet and a 120 Hz phone.
///
/// The sub-pixel offset is exactly what the compositor is for: Flutter hands
/// the layer a fractional translation and the GPU samples at that offset, so
/// the page slides continuously instead of snapping. `carry` is kept in the
/// signature because callers still thread it through, but it is no longer
/// consumed.
(double step, double carry) autoScrollStep(
  double distance,
  double carry,
  double devicePixelRatio,
) {
  return (distance, 0.0);
}
