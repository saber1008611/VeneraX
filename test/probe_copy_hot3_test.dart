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
    tmp = await Directory.systemTemp.createTemp('copy-hot3-');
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

  Future<(int, String, List<int>?)> raw(String url, Map<String, dynamic> h) async {
    try {
      final res = await AppDio().get<dynamic>(url,
          options: Options(
            headers: {...h, 'cache-time': 'no'},
            responseType: ResponseType.plain,
            extra: const {'retryDisabled': true},
            connectTimeout: const Duration(seconds: 6),
            receiveTimeout: const Duration(seconds: 20),
          ));
      final body = '${res.data}'.trim();
      return (res.statusCode ?? 0, body.length > 150 ? body.substring(0, 150) : body, null);
    } catch (e) {
      return (-1, '${'$e'}'.split('\n').first, null);
    }
  }

  test('hot chapter url shape', () async {
    const hot = 'https://mapi.hotmangasd.com';
    const path = 'gone';
    const uuid = '110ca3ae-d72d-11f1-b739-fa163e02432f';
    for (final ep in [
      '/api/v3/comic/$path/chapter/$uuid',
      '/api/v3/comic/$path/chapter2/$uuid',
      '/api/v3/comic/$uuid',
      '/api/v3/comic/$path/chapter/$uuid/_update=true',
    ]) {
      final (st, short, _) = await raw('$hot$ep', hotHeaders);
      // ignore: avoid_print
      print('HOT $ep -> http=$st ${short.replaceAll('\n', ' ')}');
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
