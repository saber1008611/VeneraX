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

/// Probe: is the hot-manga backend the same catalogue as copy-manga? Does a
/// full read (detail -> chapters -> chapter content -> image bytes) work there
/// while the copy domains are stuck on HTTP 210?
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('copy-hot2-');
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

  Future<(int, Map<String, dynamic>?, String)> json(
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
      Map<String, dynamic>? j;
      try {
        j = jsonDecode(body) as Map<String, dynamic>;
      } catch (_) {}
      return (res.statusCode ?? 0, j,
          body.length > 140 ? body.substring(0, 140) : body);
    } catch (e) {
      return (-1, null, '${'$e'}'.split('\n').first);
    }
  }

  test('hot backend read path', () async {
    const hot = 'https://mapi.hotmangasd.com';
    const copy = 'https://api.mangacopy.com';
    const path = 'gone';

    // copy side: list/search still works, so we can compare metadata
    final (cSt, cJ, cShort) =
        await json('$copy/api/v3/search/comic?limit=5&offset=0&q=gone', {
      ...hotHeaders,
      'Origin': 'https://2025copy.com',
      'Version': '2026.08.21',
      'Webp': '0',
    });
    // ignore: avoid_print
    print('COPY search "gone" -> http=$cSt ${cShort.replaceAll('\n', ' ')}');

    // hot detail
    final (st, j, short) = await json('$hot/api/v3/comic2/$path', hotHeaders);
    // ignore: avoid_print
    print('HOT detail -> http=$st ${short.replaceAll('\n', ' ')}');
    final comic = j?['results']?['comic'] as Map?;
    // ignore: avoid_print
    print('HOT comic: name=${comic?['name']} author=${comic?['author']} '
        'status=${comic?['status']} groups=${(j?['results']?['groups'] as Map?)?.keys}');

    final groups = (j?['results']?['groups'] as Map?) ?? {};
    final firstGroup = groups.keys.isEmpty ? 'default' : groups.keys.first;
    final (chSt, chJ, chShort) = await json(
        '$hot/api/v3/comic/$path/group/$firstGroup/chapters?limit=100&offset=0&_update=true',
        hotHeaders);
    // ignore: avoid_print
    print('HOT chapters(group=$firstGroup) -> http=$chSt ${chShort.replaceAll('\n', ' ')}');
    final list = (chJ?['results']?['list'] as List?) ?? [];
    // ignore: avoid_print
    print('HOT chapter count=${list.length}');
    if (list.isEmpty) {
      // ignore: avoid_print
      print('cJ keys: ${cJ?.keys}');
      return;
    }
    final uuid = (list.first as Map)['uuid'];
    final name = (list.first as Map)['name'];
    // ignore: avoid_print
    print('HOT first chapter: $name uuid=$uuid');

    final (epSt, epJ, epShort) =
        await json('$hot/api/v3/comic/$path/chapter2/$uuid', hotHeaders);
    // ignore: avoid_print
    print('HOT chapter content -> http=$epSt ${epShort.replaceAll('\n', ' ')}');
    final contents = ((epJ?['results']?['chapter'] as Map?)?['contents'] as List?) ?? [];
    // ignore: avoid_print
    print('HOT image count=${contents.length}');
    if (contents.isEmpty) return;
    final url = (contents.first as Map)['url'] as String;
    // ignore: avoid_print
    print('HOT first image url=$url');

    final sw = Stopwatch()..start();
    try {
      final img = await AppDio().get<dynamic>(
        url,
        options: Options(
          headers: {
            'cache-time': 'no',
            'user-agent': desktopUa,
            'referer': url.contains('relamanhua') || url.contains('hotmanga')
                ? 'https://m.relamanhua.org/'
                : 'https://www.copy20.com/',
          },
          responseType: ResponseType.bytes,
          extra: const {'retryDisabled': true},
        ),
      );
      sw.stop();
      final bytes = (img.data as List).cast<int>();
      // ignore: avoid_print
      print('HOT image bytes -> ${img.statusCode} ${(bytes.length / 1024).toStringAsFixed(0)}KB '
          '${sw.elapsedMilliseconds}ms ${(bytes.length / 1024 / (sw.elapsedMilliseconds / 1000)).toStringAsFixed(0)}KB/s');
    } catch (e) {
      sw.stop();
      // ignore: avoid_print
      print('HOT image FAIL ${sw.elapsedMilliseconds}ms ${'$e'.split('\n').first}');
    }
  }, timeout: const Timeout(Duration(minutes: 8)));
}
