import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter/widgets.dart';
import 'package:venera/foundation/log.dart';

/// Pays a page's GPU upload while the reader is standing still.
///
/// Flutter's [ImageCache] only holds decoded [ui.Image]s. The texture behind an
/// image is created and filled the first time the image is *drawn*, so every
/// cold page costs a one-off upload on the frame it scrolls into view. Measured
/// on the tablet that frame is 24~26 ms of raster work — four 144 Hz frames —
/// and it is the whole difference between a warm chapter (0.6~1.5% dropped
/// frames) and a cold one (5~11%).
///
/// Nothing in the image pipeline can move that cost: precaching only decodes
/// (Mangayomi's `prefetchPagesInOrder` therefore still pays it), and neither
/// Impeller issue #147520 nor #52150 exposes an upload API. The one lever is
/// *when* it happens, so this draws the page into a 1x1 offscreen surface while
/// the reader is idle. Impeller uploads the whole texture the first time it is
/// sampled, so a single pixel is enough to settle the bill in a gap between
/// flings instead of mid-scroll.
class ImageTextureWarmer {
  ImageTextureWarmer._();

  static bool _running = false;

  /// Whether a warm-up is in flight.
  static bool get isRunning => _running;

  /// Draws [provider]'s image once offscreen and returns how many milliseconds
  /// the upload took, or null when the image could not be resolved.
  ///
  /// The provider must already be in the [ImageCache] (i.e. precached), or this
  /// turns into a second load of the same page.
  static Future<int?> warm(ImageProvider provider) async {
    if (_running) return null;
    _running = true;
    final watch = Stopwatch()..start();
    ImageStream? stream;
    ImageStreamListener? listener;
    try {
      final completer = Completer<ui.Image?>();
      stream = provider.resolve(ImageConfiguration.empty);
      listener = ImageStreamListener(
        (info, synchronousCall) {
          if (!completer.isCompleted) completer.complete(info.image);
        },
        onError: (error, stackTrace) {
          if (!completer.isCompleted) completer.complete(null);
        },
      );
      stream.addListener(listener);
      final image = await completer.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => null,
      );
      if (image == null) return null;
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      // The filter quality must match what the reader actually paints with
      // (`continuous_mode.dart` passes [FilterQuality.low] to [ComicImage]).
      // Warming with a different one settles a different cost: measured on the
      // tablet, medium (mipmapped) took 28~36 ms for an enhanced page while
      // none took 1 ms, and neither made the following frames cheaper, which is
      // how this was ruled out as the cause of the 24 ms first-draw spike.
      canvas.drawImageRect(
        image,
        Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
        const Rect.fromLTWH(0, 0, 1, 1),
        Paint()..filterQuality = FilterQuality.low,
      );
      final picture = recorder.endRecording();
      final surface = await picture.toImage(1, 1);
      surface.dispose();
      picture.dispose();
      watch.stop();
      return watch.elapsedMilliseconds;
    } catch (e, s) {
      Log.error('ImageWarmup', e, s);
      return null;
    } finally {
      if (stream != null && listener != null) {
        stream.removeListener(listener);
      }
      _running = false;
    }
  }
}
