import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/image_provider/reader_image.dart';
import 'package:venera/foundation/reader_page_preview.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('tablet previews retain detail and evict by pixel count', () async {
    final dir = await Directory.systemTemp.createTemp('reader-preview');
    final cache = ReaderPagePreviewCache.instance;
    addTearDown(() async {
      cache.clear();
      await dir.delete(recursive: true);
    });

    Future<ReaderImageProvider> page(int id, int width, int height) async {
      final recorder = ui.PictureRecorder();
      ui.Canvas(
        recorder,
      ).drawColor(const ui.Color(0xff123456), ui.BlendMode.src);
      final picture = recorder.endRecording();
      final image = await picture.toImage(width, height);
      picture.dispose();
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      final file = File('${dir.path}/$id.png');
      await file.writeAsBytes(data!.buffer.asUint8List());
      return ReaderImageProvider('file://${file.path}', null, 'test', '1', id);
    }

    final first = await page(1, 1840, 2944);
    final second = await page(2, 1840, 2944);
    for (final provider in [first, second]) {
      final preview = await cache.load(provider, targetWidth: 1840);
      expect(preview?.width, 1840);
      preview!.dispose();
    }
    expect(cache.lookup(first.key), isNull);
    expect(cache.lookup(second.key), isNotNull);
    final small = await page(3, 640, 960);
    final preview = await cache.load(small, targetWidth: 1840);
    expect(preview?.width, 640);
    preview!.dispose();
  });
}
