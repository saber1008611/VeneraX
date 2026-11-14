import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/image_enhance/acnet_core.dart';

/// Measures ACNet inference with different ONNX Runtime thread counts so the
/// default can be picked from data instead of guesswork.
///
/// Run with:
///   $env:ORT_LIBRARY="<...>/onnxruntime.dll"
///   flutter test test\acnet_thread_bench_test.dart
void main() {
  test('thread count benchmark', () {
    final model = File(
      '${Directory.current.path}/assets/models/anime4k_acnet.onnx',
    );
    expect(model.existsSync(), isTrue);

    const w = 960;
    const h = 1425;
    final rnd = math.Random(7);
    final rgba = Uint8List(w * h * 4);
    for (var i = 0; i < w * h; i++) {
      final v = 60 + rnd.nextInt(150);
      final p = i * 4;
      rgba[p] = v;
      rgba[p + 1] = v;
      rgba[p + 2] = v;
      rgba[p + 3] = 255;
    }
    final job = AcnetJob(
      modelPath: model.path,
      rgba: rgba,
      width: w,
      height: h,
    );

    for (final threads in [1, 4, 8, 16]) {
      final core = AcnetCore(job.modelPath, intraOpThreads: threads);
      // Warm up (opens the session and runs the 64px probe).
      expect(core.upscale(job), isA<AcnetResult>());
      final sw = Stopwatch()..start();
      final result = core.upscale(job);
      sw.stop();
      expect(result, isA<AcnetResult>());
      // ignore: avoid_print
      print('threads=$threads  ${sw.elapsedMilliseconds} ms');
      core.close();
    }
  }, timeout: const Timeout(Duration(minutes: 10)),
      skip: Platform.environment['ORT_LIBRARY'] == null
          ? 'set ORT_LIBRARY to the onnxruntime library to run this test'
          : false);
}
