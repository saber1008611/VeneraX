import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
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
    tmp = await Directory.systemTemp.createTemp('copy-headers-');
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

  // copymanga-copy20 v1.6.87: ApiRepo.COPY_MANGA_HEADER + HeadersInterceptor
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
    'sec-fetch-user': '?1',
    'upgrade-insecure-requests': '1',
    'User-Agent': desktopUa,
  };

  Map<String, dynamic> appHeaders() {
    final now = DateTime.now();
    final ts = (now.millisecondsSinceEpoch ~/ 1000).toString();
    final secret = base64Decode('M2FmMDg1OTAzMTEwMzJlZmUwNjYwNTUwYTA1NjNhNTM=');
    final sig = Hmac(sha256, secret).convert(utf8.encode(ts)).toString();
    String d2(int v) => v.toString().padLeft(2, '0');
    return {
      'User-Agent': 'COPY/3.0.6',
      'source': 'copyApp',
      'deviceinfo': '1234567V-1234',
      'dt': '${now.year}.${d2(now.month)}.${d2(now.day)}',
      'platform': '3',
      'referer': 'com.copymanga.app-3.0.6',
      'version': '3.0.6',
      'device': 'AA1B.123456.789',
      'pseudoid': 'abcdefghijklmnop',
      'Accept': 'application/json',
      'region': '0',
      'umstring': 'b4c89ca4104ea9a97750314d791520ac',
      'x-auth-timestamp': ts,
      'x-auth-signature': sig,
    };
  }

  Future<Map<String, dynamic>> fetch(String url, Map<String, dynamic> h) async {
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
      return {
        'status': res.statusCode,
        'code': body.isEmpty ? 'EMPTY' : _code(body),
        'body': body,
        'short': body.length > 200 ? body.substring(0, 200) : body,
      };
    } catch (e) {
      return {
        'status': 'ERR',
        'code': 'ERR',
        'body': '',
        'short': '${'$e'}'.split('\n').first,
      };
    }
  }

  test('compare header sets against copymanga API', () async {
    const api = 'https://api.mangacopy.com';
    final sets = <(String, Map<String, dynamic>, String)>[
      ('web', webHeaders, ''),
      ('app', appHeaders(), 'in_mainland=true&platform=3&'),
      ('app-noquery', appHeaders(), ''),
    ];
    for (final (name, headers, q) in sets) {
      // ignore: avoid_print
      print('\n===== header set: $name =====');
      final list = await fetch(
        '$api/api/v3/comics?limit=3&offset=0&ordering=-datetime_updated',
        headers,
      );
      // ignore: avoid_print
      print('list -> ${list['status']} code=${list['code']} ${list['short']}');
      String? path;
      try {
        final j = jsonDecode(list['body'] as String) as Map;
        final results = (j['results'] as Map?)?['list'] as List?;
        path = ((results?.first as Map?)?['path_word']) as String?;
      } catch (_) {}
      // ignore: avoid_print
      print('path_word=$path');
      if (path == null) continue;

      var bad = 0;
      for (var i = 0; i < 10; i++) {
        final sw = Stopwatch()..start();
        final r = await fetch('$api/api/v3/comic2/$path?$q', headers);
        sw.stop();
        final ok = '${r['code']}' == '200';
        if (!ok) bad++;
        // ignore: avoid_print
        print('detail[$i] ${r['status']} code=${r['code']} '
            '${sw.elapsedMilliseconds}ms ${ok ? '' : r['short']}');
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }

      final ch = await fetch(
        '$api/api/v3/comic/$path/group/default/chapters?limit=100&offset=0&_update=true',
        headers,
      );
      // ignore: avoid_print
      print('chapters -> ${ch['status']} code=${ch['code']} ${ch['short']}');
      String? uuid;
      try {
        final j = jsonDecode(ch['body'] as String) as Map;
        final list2 = (j['results'] as Map?)?['list'] as List?;
        uuid = ((list2?.first as Map?)?['uuid']) as String?;
      } catch (_) {}
      var badEp = 0;
      if (uuid != null) {
        for (var i = 0; i < 5; i++) {
          final sw = Stopwatch()..start();
          final r = await fetch(
            '$api/api/v3/comic/$path/chapter2/$uuid?$q',
            headers,
          );
          sw.stop();
          final ok = '${r['code']}' == '200';
          if (!ok) badEp++;
          // ignore: avoid_print
          print('chapter[$i] ${r['status']} code=${r['code']} '
              '${sw.elapsedMilliseconds}ms ${ok ? '' : r['short']}');
          await Future<void>.delayed(const Duration(milliseconds: 120));
        }
      }
      // ignore: avoid_print
      print('SUMMARY $name: detail_bad=$bad/10 chapter_bad=$badEp/5');
    }
  }, timeout: const Timeout(Duration(minutes: 10)));
}

String _code(String body) {
  try {
    final j = jsonDecode(body);
    if (j is Map) return '${j['code']}';
    return 'NOJSON';
  } catch (_) {
    return 'NOJSON';
  }
}
