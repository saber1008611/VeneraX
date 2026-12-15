import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/image_enhance/acnet_core.dart';
import 'package:venera/foundation/image_enhance/acnet_ncnn.dart';

/// Compare the supported ORT CPU backend with the Android ncnn Vulkan path.
void main() {
  test(
    'ACNet 2x output on the CPU and available Vulkan backend',
    () {
      final model = File(
        '${Directory.current.path}/assets/models/anime4k_acnet.onnx',
      );
      expect(model.existsSync(), isTrue);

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
      final job = AcnetJob(
        modelPath: model.path,
        rgba: rgba,
        width: w,
        height: h,
      );

      const threads = 8;
      {
        final core = AcnetCore(job.modelPath, intraOpThreads: threads);
        try {
          expect(core.upscale(job), isA<AcnetResult>());
          final sw = Stopwatch()..start();
          final result = core.upscale(job);
          sw.stop();
          expect(result, isA<AcnetResult>());
          expect((result as AcnetResult).width, w * 2);
          expect(result.height, h * 2);
          // ignore: avoid_print
          print('CPU $threads threads: ${sw.elapsedMilliseconds} ms');
        } finally {
          core.close();
        }
      }
      final gpu = AcnetNcnn.instance;
      if (gpu == null) {
        // ignore: avoid_print
        print('ncnn Vulkan unavailable on this platform');
        return;
      }
      expect(
        gpu.ensureLoaded(
          paramPath: 'assets/models/anime4k_acnet.param',
          binPath: 'assets/models/anime4k_acnet.bin',
        ),
        isTrue,
      );
      gpu.upscale(rgba, w, h);
      final sw = Stopwatch()..start();
      final result = gpu.upscale(rgba, w, h);
      sw.stop();
      expect((result.width, result.height), (w * 2, h * 2));
      // ignore: avoid_print
      print(
        'ncnn (fused: ${gpu.usesGpuPipeline}): ${sw.elapsedMilliseconds} ms',
      );
    },
    timeout: const Timeout(Duration(minutes: 15)),
    skip: Platform.environment['ORT_LIBRARY'] == null
        ? 'set ORT_LIBRARY to the onnxruntime library to run this test'
        : false,
  );
}
