import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rhttp/rhttp.dart' as rhttp;

const _targets = <String>[
  'https://www.zerobyw33.com/pc/pc/?page=1&order=views&dir=desc',
  'https://www.zerobyw33.com/pc/pc/',
  'https://www.cdntwice.org/categories/filter?o=mv&c=single&page=1',
  'https://api.github.com/repos/Kyosee/VeneraX/releases/latest',
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('rhttp default settings against the failing urls', () async {
    await rhttp.Rhttp.init();
    for (final url in _targets) {
      final sw = Stopwatch()..start();
      try {
        final res = await rhttp.Rhttp.request(
          method: rhttp.HttpMethod.get,
          url: url,
          headers: rhttp.HttpHeaders.rawMap({
            'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)',
            'Referer': 'https://www.zerobyw33.com/',
          }),
          expectBody: rhttp.HttpExpectBody.bytes,
        );
        final bytes = (res as rhttp.HttpBytesResponse).body;
        print('OK   ${res.statusCode} ${bytes.length}B ${sw.elapsedMilliseconds}ms ver=${res.version} $url');
      } catch (e) {
        print('FAIL ${sw.elapsedMilliseconds}ms $url\n     $e');
      }
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
