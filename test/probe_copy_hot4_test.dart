import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/js_engine.dart';
import 'package:venera/network/app_dio.dart';
import 'package:venera/network/app_dio_io.dart' show nativeInitRhttp;
import 'package:venera/utils/translations.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('copy-hot4-');
    App.dataPath = tmp.path;
    App.cachePath = (await Directory('${tmp.path}/c').create()).path;
    await appdata.init();
    await AppTranslation.init();
    await nativeInitRhttp();
    await JsEngine().init();
  });
  tearDownAll(() {
    try { tmp.deleteSync(recursive: true); } catch (_) {}
  });

  const desktopUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
  final hotHeaders = <String, dynamic>{
    'Accept': 'application/json',
    'Accept-Language': 'en-US,en;q=0.9,zh-TW;q=0.8,zh;q=0.7',
    'Origin': 'https://m.relamanhua.org',
    'Version': '2025.11.21',
    'Region': '0',
    'Webp': '1',
    'platform': '1',
    'sec-fetch-dest': 'document',
    'sec-fetch-mode': 'navigate',
    'sec-fetch-site': 'same-origin',
    'User-Agent': desktopUa,
  };

  test('hot chapter images', () async {
    const hot = 'https://mapi.hotmangasd.com';
    const path = 'gone';
    const uuid = '110ca3ae-d72d-11f1-b739-fa163e02432f';
    final res = await AppDio().get<dynamic>('$hot/api/v3/comic/$path/chapter/$uuid',
        options: Options(
          headers: {...hotHeaders, 'cache-time': 'no'},
          responseType: ResponseType.plain,
          extra: const {'retryDisabled': true},
        ));
    final j = jsonDecode('${res.data}') as Map;
    final chapter = j['results']['chapter'] as Map;
    final contents = chapter['contents'] as List;
    final words = chapter['words'];
    // ignore: avoid_print
    print('words=$words');
    for (final e in contents.take(3)) {
      // ignore: avoid_print
      print('img ${(e as Map)['url']}');
    }
    final url = (contents.first as Map)['url'] as String;
    for (final u in [url, url.replaceAll(RegExp(r'([./])c\d+x\.[a-zA-Z]+$'), r'$1c1500x.webp')]) {
      final sw = Stopwatch()..start();
      try {
        final img = await AppDio().get<dynamic>(u,
            options: Options(
              headers: {
                'cache-time': 'no',
                'user-agent': desktopUa,
                'referer': 'https://m.relamanhua.org/',
              },
              responseType: ResponseType.bytes,
              extra: const {'retryDisabled': true},
            ));
        sw.stop();
        final bytes = (img.data as List).cast<int>();
        // ignore: avoid_print
        print('IMG ${img.statusCode} ${(bytes.length / 1024).toStringAsFixed(0)}KB '
            '${sw.elapsedMilliseconds}ms $u');
      } catch (e) {
        sw.stop();
        // ignore: avoid_print
        print('IMG FAIL ${sw.elapsedMilliseconds}ms ${'$e'.split('\n').first} $u');
      }
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
