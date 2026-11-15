import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/js_engine.dart';
import 'package:venera/network/app_dio.dart';
import 'package:venera/network/app_dio_io.dart' show nativeInitRhttp;
import 'package:venera/utils/translations.dart';

/// Probe: time the same 禁漫 page image from every known image host through the
/// app's own HTTP stack (AppDio / rhttp, HTTP/3 fallback included), so the
/// ranking reflects what the app will actually experience, not curl.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('host-rank-');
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

  test('rank jm image hosts in-app', () async {
    const hosts = <String>[
      'cdn-msp.jmapinodeudzn.net',
      'cdn-msp.jmapiproxy1.cc',
      'cdn-msp2.jmapiproxy3.cc',
      'cdn-msp3.jmdanjonproxy.vip',
      'cdn-msp.jmdanjonproxy.xyz',
      'tencent.jmdanjonproxy.xyz',
      'cdn-msp12.jmdanjonproxy.xyz',
    ];
    const headers = <String, dynamic>{
      'cache-time': 'no',
      'referer': 'https://localhost/',
      'user-agent':
          'Mozilla/5.0 (Linux; Android 10; K; wv) AppleWebKit/537.36 '
              '(KHTML, like Gecko) Version/4.0 Chrome/130.0.0.0 '
              'Mobile Safari/537.36',
    };
    for (var round = 0; round < 2; round++) {
      for (final host in hosts) {
        final url = 'https://$host/media/photos/1490702/00001.webp';
        final sw = Stopwatch()..start();
        try {
          final res = await AppDio().get<dynamic>(
            url,
            options: Options(
              responseType: ResponseType.bytes,
              headers: headers,
              extra: const {'retryDisabled': true},
            ),
          );
          sw.stop();
          final bytes = Uint8List.fromList((res.data as List).cast<int>());
          final kb = bytes.length / 1024;
          final secs = sw.elapsedMilliseconds / 1000;
          // ignore: avoid_print
          print('R$round $host -> ${res.statusCode} '
              '${kb.toStringAsFixed(0)}KB ${secs.toStringAsFixed(2)}s '
              '${(kb / secs).toStringAsFixed(0)}KB/s');
        } catch (e) {
          sw.stop();
          // ignore: avoid_print
          print('R$round $host -> ERR ${sw.elapsedMilliseconds}ms '
              '${'$e'.split('\n').first}');
        }
      }
    }
  }, timeout: const Timeout(Duration(minutes: 10)));
}
