import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/image_enhance/acnet_core.dart';

/// Where the seconds actually go in one super-resolution pass: decode, ONNX
/// inference (+ the Dart pixel work around it), and PNG encoding.
///
/// Run with ORT_LIBRARY set, like the other acnet tests.
void main() {
  test('pipeline breakdown', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final model = File(
      '${Directory.current.path}/assets/models/anime4k_acnet.onnx',
    );

    const w = 960;
    const h = 1425;
    final rnd = math.Random(3);
    final rgba = Uint8List(w * h * 4);
    for (var i = 0; i < w * h; i++) {
      final v = 40 + rnd.nextInt(200);
      final p = i * 4;
      rgba[p] = v;
      rgba[p + 1] = (v + 30).clamp(0, 255);
      rgba[p + 2] = (v + 60).clamp(0, 255);
      rgba[p + 3] = 255;
    }

    var sw = Stopwatch()..start();
    final png = encodePngRgba(rgba, w, h);
    sw.stop();
    // ignore: avoid_print
    print('encode ${w}x$h -> ${png.length ~/ 1024} KB: ${sw.elapsedMilliseconds} ms');

    final core = AcnetCore(model.path, intraOpThreads: 8);
    expect(core.upscale(AcnetJob(
      modelPath: model.path,
      rgba: rgba,
      width: w,
      height: h,
    )), isA<AcnetResult>()); // warm up session

    sw = Stopwatch()..start();
    final result = core.upscale(AcnetJob(
      modelPath: model.path,
      rgba: rgba,
      width: w,
      height: h,
    )) as AcnetResult;
    sw.stop();
    // ignore: avoid_print
    print('inference+pixels: ${sw.elapsedMilliseconds} ms');

    sw = Stopwatch()..start();
    final outPng = encodePngRgba(result.rgba, result.width, result.height);
    sw.stop();
    // ignore: avoid_print
    print('encode ${result.width}x${result.height} -> '
        '${outPng.length ~/ 1024} KB: ${sw.elapsedMilliseconds} ms');

    sw = Stopwatch()..start();
    final codec = await ui.instantiateImageCodec(png);
    final frame = await codec.getNextFrame();
    sw.stop();
    // ignore: avoid_print
    print('decode png (dart:ui): ${sw.elapsedMilliseconds} ms '
        '(${frame.image.width}x${frame.image.height})');
    frame.image.dispose();
    codec.dispose();
    core.close();
  }, timeout: const Timeout(Duration(minutes: 10)),
      skip: Platform.environment['ORT_LIBRARY'] == null
          ? 'set ORT_LIBRARY to the onnxruntime library to run this test'
          : false);
}
