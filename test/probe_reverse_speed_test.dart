import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/js_engine.dart';
import 'package:venera/network/app_dio.dart';
import 'package:venera/network/app_dio_io.dart' show nativeInitRhttp;
import 'package:venera/utils/image.dart' as vimg;
import 'package:venera/utils/translations.dart';

/// Probe: how expensive is 禁漫's per-page `modifyImage` (vertical block
/// reversal)? Times the real pipeline (decode -> isolate + QuickJS -> block
/// copy -> PNG encode) plus a pure-Dart alternative, so we know whether
/// "images load slowly" is network-bound or post-processing-bound.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('reverse-speed-');
    App.dataPath = tmp.path;
    App.cachePath = (await Directory('${tmp.path}/c').create()).path;
    await appdata.init();
    await AppTranslation.init();
    await nativeInitRhttp();
    await JsEngine().init();
  });

  tearDownAll(() async {
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('jm modifyImage cost', () async {
    const host = 'cdn-msp.jmapinodeudzn.net';
    const name = '00001';
    const epId = 1490702;
    final url = 'https://$host/media/photos/$epId/$name.webp';
    final res = await AppDio().get<dynamic>(
      url,
      options: Options(
        responseType: ResponseType.bytes,
        headers: const {
          'cache-time': 'no',
          'referer': 'https://localhost/',
          'user-agent':
              'Mozilla/5.0 (Linux; Android 10; K; wv) AppleWebKit/537.36 '
                  '(KHTML, like Gecko) Version/4.0 Chrome/130.0.0.0 '
                  'Mobile Safari/537.36',
        },
        extra: const {'retryDisabled': true},
      ),
    );
    final bytes = Uint8List.fromList((res.data as List).cast<int>());
    // ignore: avoid_print
    print('downloaded ${(bytes.length / 1024).toStringAsFixed(0)}KB');

    var sw = Stopwatch()..start();
    final image = await vimg.Image.decodeImage(bytes);
    sw.stop();
    final w = image.width, h = image.height;
    // ignore: avoid_print
    print('decode ${sw.elapsedMilliseconds}ms size=${w}x$h');

    sw = Stopwatch()..start();
    final png = image.encodePng();
    sw.stop();
    // ignore: avoid_print
    print('encodePng ${sw.elapsedMilliseconds}ms '
        '-> ${(png.length / 1024).toStringAsFixed(0)}KB');

    // Reproduce jm.onImageLoad: num from md5(epId + pictureName).
    final hex = crypto.md5
        .convert(utf8Encode('$epId$name'))
        .toString();
    final num = (hex.codeUnitAt(hex.length - 1) % 8) * 2 + 2;
    // ignore: avoid_print
    print('num=$num');

    String scriptFor(String n) => '''
      let modifyImage = (image) => {
          const num = $n
          let blockSize = Math.floor(image.height / num)
          let remainder = image.height % num
          let blocks = []
          for(let i = 0; i < num; i++) {
              let start = i * blockSize
              let end = start + blockSize + (i !== num - 1 ? 0 : remainder)
              blocks.push({start: start, end: end})
          }
          let res = Image.empty(image.width, image.height)
          let y = 0
          for(let i = blocks.length - 1; i >= 0; i--) {
              let block = blocks[i]
              let currentHeight = block.end - block.start
              res.fillImageRangeAt(0, y, image, 0, block.start, image.width, currentHeight)
              y += currentHeight
          }
          return res
      }
    ''';

    for (var i = 0; i < 2; i++) {
      sw = Stopwatch()..start();
      final out = await vimg.modifyImageWithScript(bytes, scriptFor('$num'));
      sw.stop();
      // ignore: avoid_print
      print('pipeline(modifyImage) #$i ${sw.elapsedMilliseconds}ms '
          '-> ${(out.length / 1024).toStringAsFixed(0)}KB');
    }

    sw = Stopwatch()..start();
    final baseline =
        await vimg.modifyImageWithScript(bytes, 'let modifyImage = (image) => image;');
    sw.stop();
    // ignore: avoid_print
    print('pipeline(noop script) ${sw.elapsedMilliseconds}ms '
        '-> ${(baseline.length / 1024).toStringAsFixed(0)}KB');

    // Pure-Dart alternative: decode with package:image, cut rows, re-encode.
    sw = Stopwatch()..start();
    final imgImage = img.decodeImage(bytes)!;
    sw.stop();
    // ignore: avoid_print
    print('pkg:image decode ${sw.elapsedMilliseconds}ms '
        'size=${imgImage.width}x${imgImage.height}');

    sw = Stopwatch()..start();
    final src = Uint32List.view(
      imgImage.getBytes(order: img.ChannelOrder.bgra).buffer,
    );
    final dst = Uint32List(w * h);
    final blockSize = h ~/ num;
    final remainder = h % num;
    final starts = <int>[];
    for (var i = 0; i < num; i++) {
      starts.add(i * blockSize);
    }
    var y = 0;
    for (var i = num - 1; i >= 0; i--) {
      final start = starts[i];
      final end = start + blockSize + (i != num - 1 ? 0 : remainder);
      final rows = end - start;
      dst.setRange(y * w, (y + rows) * w, src, start * w);
      y += rows;
    }
    final bytesOut = Uint8List.view(dst.buffer).asUnmodifiableView();
    final encoded = img.encodeJpg(
      img.Image.fromBytes(
        width: w,
        height: h,
        bytes: bytesOut.buffer,
        numChannels: 4,
        order: img.ChannelOrder.bgra,
      ),
      quality: 95,
    );
    sw.stop();
    // ignore: avoid_print
    print('dart reverse + jpeg95 ${sw.elapsedMilliseconds}ms '
        '-> ${(encoded.length / 1024).toStringAsFixed(0)}KB');

    sw = Stopwatch()..start();
    final encodedPng = img.encodePng(
      img.Image.fromBytes(
        width: w,
        height: h,
        bytes: bytesOut.buffer,
        numChannels: 4,
        order: img.ChannelOrder.bgra,
      ),
    );
    sw.stop();
    // ignore: avoid_print
    print('dart reverse + png ${sw.elapsedMilliseconds}ms '
        '-> ${(encodedPng.length / 1024).toStringAsFixed(0)}KB');
  }, timeout: const Timeout(Duration(minutes: 5)));
}

Uint8List utf8Encode(String s) => Uint8List.fromList(s.codeUnits);
