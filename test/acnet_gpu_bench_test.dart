import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/image_enhance/acnet_core.dart';

/// Compares the CPU thread path with a GPU execution provider on the same
/// model and page size.
///
/// Windows (DirectML):
///   $env:PATH="G:\code\venera\_deps_plus\ort_dml;$env:PATH"
///   $env:ORT_GPU_TEST_LIBRARY="G:\code\venera\_deps_plus\ort_dml\onnxruntime.dll"
///   flutter test test\acnet_gpu_bench_test.dart
void main() {
  test('cpu vs gpu provider', () {
    final model = File(
      '${Directory.current.path}/assets/models/anime4k_acnet.onnx',
    );
    expect(model.existsSync(), isTrue);
    final gpuLibrary = Platform.environment['ORT_GPU_TEST_LIBRARY'];

    const w = 960;
    const h = 1425;
    final rnd = math.Random(11);
    final rgba = Uint8List(w * h * 4);
    for (var i = 0; i < w * h; i++) {
      final v = 30 + rnd.nextInt(200);
      final p = i * 4;
      rgba[p] = v;
      rgba[p + 1] = v;
      rgba[p + 2] = v;
      rgba[p + 3] = 255;
    }
    AcnetJob job({String? provider, String? library}) => AcnetJob(
      modelPath: model.path,
      rgba: rgba,
      width: w,
      height: h,
      executionProvider: provider,
      libraryPath: library,
    );

    void time(String label, AcnetJob j, {String? library}) {
      final core = AcnetCore(
        j.modelPath,
        executionProvider: j.executionProvider,
        libraryPath: library,
      );
      expect(core.upscale(j), isA<AcnetResult>()); // warm up + session open
      final sw = Stopwatch()..start();
      final result = core.upscale(j);
      sw.stop();
      expect(result, isA<AcnetResult>());
      // ignore: avoid_print
      print('$label: ${sw.elapsedMilliseconds} ms');
      core.close();
    }

    time('cpu (8 threads)', job());
    if (gpuLibrary != null) {
      time(
        'gpu (dml)',
        job(provider: 'dml', library: gpuLibrary),
        library: gpuLibrary,
      );
    } else {
      // ignore: avoid_print
      print('gpu: skipped (set ORT_GPU_TEST_LIBRARY to a DirectML ORT build)');
    }
  }, timeout: const Timeout(Duration(minutes: 15)),
      skip: Platform.environment['ORT_LIBRARY'] == null
          ? 'set ORT_LIBRARY to the onnxruntime library to run this test'
          : false);
}
