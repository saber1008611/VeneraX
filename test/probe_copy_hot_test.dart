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

/// Probe: do the "hot manga" (熱辣漫畫) domains answer detail/chapter requests
/// that the copy-manga domains currently reject with HTTP 210?
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('copy-hot-');
    App.dataPath = tmp.path;
    App.cachePath = (await Directory('${tmp.path}/c').create()).path;
    await appdata.init();
    await AppTranslation.init();
    await nativeInitRhttp();
    await JsEngine().init();
  });

  tearDownAll(() {
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  const desktopUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
  const mobileUa =
      'Mozilla/5.0 (Linux; Android 14; TB371FC) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36';

  final copyHeaders = <String, dynamic>{
    'Accept': 'application/json',
    'Accept-Language': 'en-US,en;q=0.9,zh-TW;q=0.8,zh;q=0.7',
    'Origin': 'https://2025copy.com',
    'Version': '2026.08.21',
    'Region': '0',
    'Webp': '0',
    'platform': '1',
    'sec-fetch-dest': 'document',
    'sec-fetch-mode': 'navigate',
    'sec-fetch-site': 'same-origin',
    'User-Agent': desktopUa,
  };

  final hotHeaders = <String, dynamic>{
    ...copyHeaders,
    'Origin': 'https://m.relamanhua.org',
    'Version': '2025.11.21',
    'Webp': '1',
  };

  Future<(int, int, String)> probe(
      String url, Map<String, dynamic> h) async {
    try {
      final res = await AppDio().get<dynamic>(
        url,
        options: Options(
          headers: {...h, 'cache-time': 'no'},
          responseType: ResponseType.plain,
          extra: const {'retryDisabled': true},
          connectTimeout: const Duration(seconds: 6),
          receiveTimeout: const Duration(seconds: 20),
        ),
      );
      final body = '${res.data}'.trim();
      return (res.statusCode ?? 0, _code(body),
          body.length > 120 ? body.substring(0, 120) : body);
    } catch (e) {
      return (-1, -1, '${'$e'}'.split('\n').first);
    }
  }

  test('hot manga domains vs copy 210', () async {
    const paths = ['gone', 'jinnianzhishua', 'feiliyaluojiejingjiwangguandeuyan'];

    // control: copy domain still 210?
    for (final p in paths.take(1)) {
      final (st, code, short) =
          await probe('https://api.mangacopy.com/api/v3/comic2/$p', copyHeaders);
      // ignore: avoid_print
      print('COPY api.mangacopy.com/$p -> http=$st code=$code ${short.replaceAll('\n', ' ')}');
    }

    // hot domains with hot headers
    const hotDomains = [
      'mapi.hotmangasd.com',
      'api.manga2025.com',
      'mapi.hotmangasf.com',
      'mapi.hotmangasg.com',
      'mapi.fgjfghkk.club',
    ];
    for (final p in paths) {
      for (final d in hotDomains) {
        final (st, code, short) =
            await probe('https://$d/api/v3/comic2/$p', hotHeaders);
        // ignore: avoid_print
        print('HOT $d/$p -> http=$st code=$code ${short.replaceAll('\n', ' ')}');
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }

    // same copy domain, different UA (mobile) — does UA matter for 210?
    final mobileCopy = {...copyHeaders, 'User-Agent': mobileUa};
    final (st2, code2, short2) = await probe(
        'https://api.mangacopy.com/api/v3/comic2/gone', mobileCopy);
    // ignore: avoid_print
    print('COPY mobile-UA /gone -> http=$st2 code=$code2 ${short2.replaceAll('\n', ' ')}');
  }, timeout: const Timeout(Duration(minutes: 10)));
}

int _code(String body) {
  try {
    final j = jsonDecode(body);
    if (j is Map) return int.tryParse('${j['code']}') ?? -2;
    return -3;
  } catch (_) {
    return -4;
  }
}
