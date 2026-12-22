import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/image_enhance/acnet_core.dart';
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

  test('source size follows the selected output budget, not a 1600 px cap', () {
    expect(acnetInputSize(1200, 1885, 16000000), (1200, 1885));
    expect(acnetInputSize(2000, 2000, 16000000), (2000, 2000));
    final limited = acnetInputSize(1200, 1885, 8000000)!;
    expect(limited.$1 * limited.$2 * 4, lessThanOrEqualTo(8000000));
    expect(acnetInputSize(4119, 3072, 8000000), isNull);
    expect(acnetInputSize(800, 15000, 16000000), isNull);
  });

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

  test(
    'priming an existing cache publishes a sharp stamp per quality',
    () async {
      final upscaler = AcnetUpscaler.instance;
      appdata.settings['enableReaderAcnetUpscale'] = true;
      appdata.settings['readerAcnetQuality'] = 'balanced';
      const page = 'existing-page';
      final balanced = upscaler.cacheKeyOf(page);
      final file = File('${App.cachePath}/acnet_upscale/$balanced.png');
      await file.parent.create(recursive: true);
      await file.writeAsBytes(img.encodePng(img.Image(width: 20, height: 32)));
      upscaler.setCurrentChapter('test-cache');
      upscaler.setCurrentPage(1);
      upscaler.rememberPageForKey(balanced, 1);
      await upscaler.prime(page);
      expect(upscaler.upgradeStampFor(page, 1), greaterThan(0));
      expect(upscaler.landedPage, 1);
      appdata.settings['readerAcnetQuality'] = 'sharp';
      expect(upscaler.cacheKeyOf(page), isNot(balanced));
      expect(await upscaler.ensureStamp(page), 0);
      appdata.settings['readerAcnetQuality'] = 'balanced';
      await upscaler.clearCache();
      expect(await upscaler.ensureStamp(page), 0);
      expect(upscaler.stateOf(page), AcnetUpscaleState.idle);
      appdata.settings['readerAcnetQuality'] = 'sharp';
    },
  );

  test('back drops queued pages and stale callbacks cannot restart them', () async {
    final upscaler = AcnetUpscaler.instance;
    appdata.settings['enableReaderAcnetUpscale'] = true;
    void submit(int session, int page) => upscaler.enqueue(
      session: session,
      page: page,
      bytes: Uint8List.fromList([1, 2, 3]),
      chapterEid: '0',
      cacheKey: 'cancel-page-$page',
    );

    final first = upscaler.beginReaderSession();
    upscaler.setCurrentChapter('0');
    AcnetUpscaler.busy = true;
    submit(first, 1);
    submit(first, 2);
    expect(upscaler.queuedCount, 2);
    upscaler.endReaderSession(first);
    expect(upscaler.queuedCount, 0);
    expect(AcnetUpscaler.busy, isFalse);
    submit(first, 3);
    expect(upscaler.queuedCount, 0);

    final second = upscaler.beginReaderSession();
    upscaler.setCurrentChapter('0');
    AcnetUpscaler.busy = true;
    submit(first, 3);
    submit(second, 1);
    upscaler.endReaderSession(first);
    expect(upscaler.queuedCount, 1);
    expect(upscaler.sessionBatch, 1);
    expect(AcnetUpscaler.busy, isTrue);
    upscaler.endReaderSession(second);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(upscaler.activePage, -1);
    expect(upscaler.queuedCount, 0);
    expect(upscaler.stateOf('cancel-page-1'), AcnetUpscaleState.idle);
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

  test(
    'upscales a page to 2x and caches the result',
    () async {
      const w = 1200;
      const h = 1885;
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
      final upscaled = await AcnetUpscaler.instance.upscalePage(
        pageBytes,
        'k1',
      );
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
    },
    timeout: const Timeout(Duration(minutes: 3)),
    skip: Platform.environment['ORT_LIBRARY'] == null
        ? 'set ORT_LIBRARY to the onnxruntime library to run this test'
        : false,
  );
}
