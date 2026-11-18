import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/image_enhance/acnet_upscaler.dart';

/// End-to-end check of the reader's super-resolution path: asset extraction,
/// page decode, the isolate running the real model, PNG encode and caching.
///
/// Needs the ONNX Runtime library; run with
/// `ORT_LIBRARY=<path to onnxruntime.dll> flutter test test/acnet_upscaler_test.dart`.
void main() {
  // Needed for rootBundle (the model is read from the asset bundle).
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('acnet_test');
    App.dataPath = '${tempDir.path}/data';
    App.cachePath = '${tempDir.path}/cache';
    await appdata.init();
  });

  tearDown(() async {
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('AcnetPixels decodes the attached JPEG instead of raw RGBA', () async {
    const w = 8;
    const h = 6;
    final rgba = Uint8List(w * h * 4);
    for (var i = 0; i < rgba.length; i += 4) {
      rgba[i] = 40;
      rgba[i + 1] = 120;
      rgba[i + 2] = 200;
      rgba[i + 3] = 255;
    }
    final pixels = AcnetPixels(rgba, w, h);
    final jpeg = Uint8List.fromList(
      img.encodeJpg(
        img.Image.fromBytes(
          width: w,
          height: h,
          bytes: rgba.buffer,
          numChannels: 4,
        ),
        quality: 92,
      ),
    );
    pixels.attachEncoded(jpeg);
    expect(pixels.hasEncoded, isTrue);

    final image = await pixels.image();
    expect(image.width, w);
    expect(image.height, h);
    expect(pixels.hasImage, isTrue);
    pixels.disposeImage();
  });

  test('upscales a page to 2x and caches the result', () async {    const w = 120;
    const h = 180;
    final rgba = Uint8List(w * h * 4);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final p = (y * w + x) * 4;
        final c = (x ~/ 4 + y ~/ 4) % 2 == 0 ? 20 : 230;
        rgba[p] = c;
        rgba[p + 1] = c;
        rgba[p + 2] = c;
        rgba[p + 3] = 255;
      }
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
    final pageBytes = png!.buffer.asUint8List(
      png.offsetInBytes,
      png.lengthInBytes,
    );

    appdata.settings['enableReaderAcnetUpscale'] = false;
    expect(await AcnetUpscaler.instance.upscalePage(pageBytes, 'k1'), isNull);

    appdata.settings['enableReaderAcnetUpscale'] = true;
    final upscaled = await AcnetUpscaler.instance.upscalePage(pageBytes, 'k1');
    expect(upscaled, isNotNull, reason: 'upscaling returned no pixels');
    expect(upscaled!.width, w * 2);
    expect(upscaled.height, h * 2);
    expect(upscaled.rgba.length, w * 2 * h * 2 * 4);

    // The pixels stay in memory for the reader to draw directly (no PNG round
    // trip), and the page counts as done so it is never queued again.
    final inMemory = AcnetUpscaler.instance.peekPixels('k1');
    expect(inMemory, isNotNull);
    expect(AcnetUpscaler.instance.upgradeStamp('k1'), greaterThan(0));

    // A second request is a no-op: the page is already enhanced.
    expect(await AcnetUpscaler.instance.upscalePage(pageBytes, 'k1'), isNull);

    // Persisting to disk happens on its own isolate so it never delays drawing.
    for (var i = 0; i < 100; i++) {
      if (await AcnetUpscaler.instance.cacheSize() > 0) break;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(await AcnetUpscaler.instance.cacheSize(), greaterThan(0));

    await AcnetUpscaler.instance.clearCache();
    expect(await AcnetUpscaler.instance.cacheSize(), 0);
  }, timeout: const Timeout(Duration(minutes: 3)),
      skip: Platform.environment['ORT_LIBRARY'] == null
          ? 'set ORT_LIBRARY to the onnxruntime library to run this test'
          : false);
}
