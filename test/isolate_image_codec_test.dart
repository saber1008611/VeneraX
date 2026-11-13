import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

/// Checks whether the image codec and PNG encoder are usable from a spawned
/// isolate. If they are, super-resolution can encode off the UI thread.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('encode png inside a background isolate', () async {
    final result = await Isolate.run(() async {
      const w = 64;
      const h = 48;
      final rgba = Uint8List(w * h * 4);
      for (var i = 0; i < rgba.length; i += 4) {
        rgba[i] = 200;
        rgba[i + 1] = 40;
        rgba[i + 2] = 90;
        rgba[i + 3] = 255;
      }
      final completer = Completer<ui.Image>();
      ui.decodeImageFromPixels(
        rgba,
        w,
        h,
        ui.PixelFormat.rgba8888,
        completer.complete,
      );
      final image = await completer.future;
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      if (png == null) return 'null';
      final bytes = png.buffer.asUint8List();
      // Decode it back to prove the bytes are a real PNG.
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      final size = '${frame.image.width}x${frame.image.height}';
      frame.image.dispose();
      codec.dispose();
      return 'png=${bytes.length} decoded=$size';
    });
    // ignore: avoid_print
    print(result);
    expect(result, isNot('null'));
  });
}
