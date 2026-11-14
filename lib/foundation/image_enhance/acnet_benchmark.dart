/// How fast this device runs the ACNet model, measured instead of guessed.
///
/// The tier decides how far ahead the reader prepares work: a device that
/// finishes a page in half a second can have the next four pages ready before
/// they are reached, while a device that needs three seconds for the same page
/// should not queue anything beyond the page on screen.
///
/// Thresholds are milliseconds of wall time per output megapixel, measured on
/// this code base:
///
/// * Dimensity 9400 (ncnn/Vulkan) - about 175 ms/MP.
/// * Snapdragon 870 tablet      - about 250 ms/MP.
/// * ONNX Runtime on CPU        - about 530 ms/MP.
///
/// The numbers come from `AcnetUpscaler.benchmarkDevice`, which times one
/// synthetic page right after the model is loaded, so a device that is only
/// fast at decoding is not mistaken for one that is fast at inferring.
enum AcnetTier {
  unknown,
  slow,
  mid,
  fast;

  /// Parses a stored tier name, falling back to [unknown] for anything that is
  /// not a tier (an empty setting, an older value, a corrupted file).
  static AcnetTier parse(Object? raw) {
    if (raw is! String) return AcnetTier.unknown;
    for (final tier in AcnetTier.values) {
      if (tier.name == raw) return tier;
    }
    return AcnetTier.unknown;
  }

  /// Pages after the current one that jump the queue, as a priority boost.
  ///
  /// `mid` gives one page, which is what every device used before tiers
  /// existed; `slow` keeps only the page on screen so the worker is never busy
  /// with something the user cannot see.
  int get boostWindow => switch (this) {
        AcnetTier.fast => 4,
        AcnetTier.mid => 1,
        _ => 0,
      };

  /// Pages the reader may decode while the view is idle.
  ///
  /// The number is deliberately smaller than [boostWindow]: decoding a page
  /// uploads a full-size texture, so pages two and three are worth preparing
  /// only when the device can do it in one frame budget. Widening this to six
  /// once measured *worse* (4.26% vs 2.83% of frames over budget).
  int get idleWindow => switch (this) {
        AcnetTier.fast => 3,
        AcnetTier.mid => 2,
        _ => 0,
      };
}

/// Outcome of [AcnetUpscaler.benchmarkDevice].
class AcnetBenchmarkResult {
  const AcnetBenchmarkResult({
    required this.tier,
    required this.inferenceMs,
    required this.msPerMegapixel,
    required this.width,
    required this.height,
  });

  final AcnetTier tier;

  /// Wall time of the timed pass, in milliseconds.
  final int inferenceMs;

  /// [inferenceMs] normalised by the output size, so thresholds do not depend
  /// on which test image was used.
  final double msPerMegapixel;

  final int width;
  final int height;
}
