import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/image_translation/inpaint.dart';
import 'package:venera/foundation/image_translation/translation_types.dart';

void main() {
  test('thin strokes next to a frame on gradient screentone', () {
    const w = 360, h = 120;
    final image = RgbaImage(w, h, Uint8List(w * h * 4));
    void paint(int x, int y, int v) {
      final i = (y * w + x) * 4;
      image.pixels[i] = image.pixels[i + 1] = image.pixels[i + 2] = v;
      image.pixels[i + 3] = 255;
    }

    for (int y = 0; y < h; y++) {
      for (int x = 0; x < w; x++) {
        paint(x, y, 215 + x ~/ 12 - ((x + y) % 4 == 0 ? 12 : 0));
      }
      // Both straight and slanted lines continue beyond the detection box.
      paint(47, y, 15);
      paint(292 + y ~/ 4, y, 15);
    }
    final before = Uint8List.fromList(image.pixels);
    final glyphs = <int>{};
    for (int n = 0; n < 8; n++) {
      for (int x = 0; x < 20; x++) {
        for (int y = 0; y < 33; y++) {
          if (x < 3 || y < 3 || y >= 30 || x >= 17 || y == 16) {
            final px = 60 + n * 29 + x, py = 44 + y;
            paint(px, py, 18);
            glyphs.add(py * w + px);
          }
        }
      }
    }
    final source = Uint8List.fromList(image.pixels);
    final rect = IntRect(46, 37, 315, 83);
    final sw = Stopwatch()..start();
    for (var i = 0; i < 120; i++) {
      image.pixels.setAll(0, source);
      TextInpainter.erase(image, [rect]);
    }
    sw.stop();
    int missed = 0, changed = 0, damaged = 0;
    for (int i = 0; i < w * h; i++) {
      if (glyphs.contains(i)) {
        if (image.pixels[i * 4] < 160) missed++;
      } else if (before[i * 4] != image.pixels[i * 4]) {
        changed++;
        if (before[i * 4] == 15) damaged++;
      }
    }
    print(
      'artwork: changed=$changed line damage=$damaged missed=$missed/${glyphs.length} time=${sw.elapsedMicroseconds ~/ 120}us',
    );
    expect(damaged, 0);
    expect(missed, 0);
    expect(changed, lessThan(1600));
  });
}
