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

/// Probe: is the 210 block per-comic, or per-endpoint / IP-wide?
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('copy-scope-');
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

  final webHeaders = <String, dynamic>{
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

  Future<(int, int, String)> probe(String url) async {
    try {
      final res = await AppDio().get<dynamic>(
        url,
        options: Options(
          headers: {...webHeaders, 'cache-time': 'no'},
          responseType: ResponseType.plain,
          extra: const {'retryDisabled': true},
          connectTimeout: const Duration(seconds: 6),
          receiveTimeout: const Duration(seconds: 20),
        ),
      );
      final body = '${res.data}'.trim();
      return (res.statusCode ?? 0, _code(body),
          body.length > 130 ? body.substring(0, 130) : body);
    } catch (e) {
      return (-1, -1, '${'$e'}'.split('\n').first);
    }
  }

  test('scope of 210', () async {
    const api = 'https://api.mangacopy.com';

    // 0) untouched endpoints: do they still answer normally?
    for (final ep in [
      '/api/v3/comics?limit=3&offset=0&ordering=-datetime_updated',
      '/api/v3/update/newest?limit=3&offset=0',
      '/api/v3/ranks?type=1&limit=3&offset=0',
      '/api/v3/search/comic?limit=3&offset=0&q=a',
    ]) {
      final (st, code, short) = await probe('$api$ep');
      // ignore: avoid_print
      print('EP $ep -> http=$st code=$code ${short.replaceAll('\n', ' ')}');
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }

    // 1) pull 5 real path_words out of the list endpoint
    final paths = <String>[];
    try {
      final res = await AppDio().get<dynamic>(
        '$api/api/v3/comics?limit=5&offset=0&ordering=-datetime_updated',
        options: Options(
          headers: {...webHeaders, 'cache-time': 'no'},
          responseType: ResponseType.plain,
          extra: const {'retryDisabled': true},
        ),
      );
      final j = jsonDecode('${res.data}') as Map;
      for (final e in ((j['results'] as Map)['list'] as List)) {
        paths.add('${(e as Map)['path_word']}');
      }
    } catch (e) {
      // ignore: avoid_print
      print('list parse failed: $e');
    }
    // ignore: avoid_print
    print('paths=$paths');

    // 2) detail for each of them + a bogus one
    for (final p in [...paths, 'thiscomicdoesnotexist12345']) {
      final (st, code, short) = await probe('$api/api/v3/comic2/$p');
      // ignore: avoid_print
      print('DETAIL $p -> http=$st code=$code ${short.replaceAll('\n', ' ')}');
      await Future<void>.delayed(const Duration(milliseconds: 400));
    }

    // 3) other sub-endpoints of one comic
    if (paths.isNotEmpty) {
      final p = paths.first;
      for (final ep in [
        '/api/v3/comic2/$p/query',
        '/api/v3/comic/$p/group/default/chapters?limit=100&offset=0&_update=true',
      ]) {
        final (st, code, short) = await probe('$api$ep');
        // ignore: avoid_print
        print('SUB $ep -> http=$st code=$code ${short.replaceAll('\n', ' ')}');
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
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
