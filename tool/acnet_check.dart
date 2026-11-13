// Standalone check for the ACNet super-resolution core.
//
// Runs the real model through the real tiling/colour code on a synthetic page,
// so model wiring (input/output names, dynamic shape, scale factor, value
// range) and the tile math can be verified without launching the app.
//
// Usage, from the package root, with onnxruntime.dll on PATH:
//   dart run tool/acnet_check.dart [model] [outDir]
//
// Writes `<outDir>/acnet_in.rgba`, `<outDir>/acnet_out.rgba` plus a small
// `acnet_out.txt` with the dimensions, so a PNG can be produced with any
// image library (see the python one-liner in the header of the txt file).

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:venera/foundation/image_enhance/acnet_core.dart';

void main(List<String> args) {
  final model = args.isNotEmpty
      ? args[0]
      : 'assets/models/anime4k_acnet.onnx';
  final outDir = args.length > 1 ? args[1] : Directory.systemTemp.path;
  if (!File(model).existsSync()) {
    stderr.writeln('model not found: $model');
    exitCode = 2;
    return;
  }

  // A page with fine lines, hard edges and a gradient: exactly what an
  // upscaler has to be judged on.
  final w = args.length > 2 ? int.parse(args[2]) : 200;
  final h = args.length > 3 ? int.parse(args[3]) : 300;
  final rgba = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final p = (y * w + x) * 4;
      final v = (x * 255 ~/ (w - 1));
      final ring = math.sqrt(
        math.pow(x - w / 2, 2) + math.pow(y - h / 2, 2),
      );
      final onRing = (ring - 60).abs() < 2.0;
      final stripes = ((x ~/ 6) + (y ~/ 6)) % 2 == 0;
      final edge = (x - 100).abs() < 2 || (y - 150).abs() < 2;
      int c;
      if (edge) {
        c = 0;
      } else if (onRing) {
        c = 255;
      } else if (stripes) {
        c = (v * 0.7 + 60).round();
      } else {
        c = (255 - v * 0.6).round();
      }
      rgba[p] = c;
      rgba[p + 1] = (c * 0.8).round();
      rgba[p + 2] = (255 - c);
      rgba[p + 3] = 255;
    }
  }

  File('$outDir/acnet_in.rgba').writeAsBytesSync(rgba);

  final sw = Stopwatch()..start();
  final outcome = acnetUpscaleRgba(
    AcnetJob(modelPath: model, rgba: rgba, width: w, height: h),
  );
  sw.stop();

  if (outcome is AcnetFailure) {
    stderr.writeln('FAILED: ${outcome.message}');
    exitCode = 1;
    return;
  }
  final result = outcome as AcnetResult;
  File('$outDir/acnet_out.rgba').writeAsBytesSync(result.rgba);
  File('$outDir/acnet_out.txt').writeAsStringSync(
    'in=${w}x$h\n'
    'out=${result.width}x${result.height}\n'
    'ms=${sw.elapsedMilliseconds}\n'
    'convert: python -c "from PIL import Image;import sys;'
    'w,h=map(int,sys.argv[2].split(\'x\'));'
    'Image.frombytes(\'RGBA\',(w,h),open(sys.argv[1],\'rb\').read()).save(sys.argv[3])" '
    'acnet_out.rgba ${result.width}x${result.height} acnet_out.png\n',
  );

  var min = 255;
  var max = 0;
  var sum = 0;
  for (var i = 0; i < result.rgba.length; i += 4) {
    final y = (0.299 * result.rgba[i] +
            0.587 * result.rgba[i + 1] +
            0.114 * result.rgba[i + 2])
        .round();
    if (y < min) min = y;
    if (y > max) max = y;
    sum += y;
  }
  final count = result.rgba.length ~/ 4;
  stdout.writeln('OK ${w}x$h -> ${result.width}x${result.height} '
      'in ${sw.elapsedMilliseconds} ms');
  stdout.writeln('luma min=$min max=$max mean=${(sum / count).toStringAsFixed(1)}');
  stdout.writeln('wrote $outDir/acnet_out.rgba');
}
