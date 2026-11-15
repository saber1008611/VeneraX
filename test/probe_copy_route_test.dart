import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/js_engine.dart';
import 'package:venera/foundation/res.dart';
import 'package:venera/network/app_dio.dart';
import 'package:venera/network/app_dio_io.dart' show nativeInitRhttp;
import 'package:venera/utils/translations.dart';

/// Probes copy_manga.js's dual-route reading path:
/// copy domains are 210-banned for detail/chapters/pages on this network, so
/// the source must fall over to the 熱辣 (hot) API hosts transparently.
const _root = r'G:\code\venera\venera-configs';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('copyroute-');
    App.dataPath = tmp.path;
    App.cachePath = (await Directory('${tmp.path}/c').create()).path;
    await appdata.init();
    await AppTranslation.init();
    final pubspec =
        File('G:\\code\\venera\\VeneraX\\pubspec.yaml').readAsStringSync();
    final version = RegExp(r'^version:\s*([0-9]+\.[0-9]+\.[0-9]+)',
            multiLine: true)
        .firstMatch(pubspec)!
        .group(1)!;
    App.versionForTest = version;
    await nativeInitRhttp();
    await JsEngine().init();
  });

  tearDownAll(() async {
    try {
      JsEngine().dispose();
    } catch (_) {}
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  test('copy_manga dual route', () async {
    final row = <String, dynamic>{};
    final path = '$_root\\copy_manga.js';
    final js = File(path).readAsStringSync().replaceAll('\r\n', '\n');
    final src = await ComicSourceParser().parse(js, path);
    ComicSourceManager().add(src);
    row['ver'] = src.version;
    row['name'] = src.name;

    final page = src.explorePages.first;

    final sw = Stopwatch()..start();
    Res<List<Comic>> listRes;
    try {
      listRes = page.loadPageWithOptions != null
          ? await page.loadPageWithOptions!(1, const [])
          : (await page.loadPage!(1))!;
    } catch (e) {
      row['list'] = 'FAIL ${_short(e)}';
      print('ROUTE ${jsonEncode(row)}');
      return;
    }
    sw.stop();
    row['list_ms'] = sw.elapsedMilliseconds;
    final comics = listRes.dataOrNull ?? const <Comic>[];
    row['list'] = listRes.error
        ? 'FAIL ${_short(listRes.errorMessage)}'
        : '${comics.length} items';
    if (comics.isEmpty) {
      print('ROUTE ${jsonEncode(row)}');
      return;
    }

    // detail: this is the leg that copy 210-bans, so it must come from hot
    // First record what the two routes answer right now, so the fallback is
    // proven rather than assumed.
    final probeId = comics.first.id;
    for (final host in const [
      'https://api.mangacopy.com',
      'https://mapi.hotmangasd.com'
    ]) {
      try {
        final r = await AppDio().get<dynamic>(
          '$host/api/v3/comic2/$probeId',
          options: Options(
            responseType: ResponseType.plain,
            headers: const {
              'Accept': 'application/json',
              'User-Agent': 'Mozilla/5.0',
            },
            extra: const {'retryDisabled': true, 'cache-time': 'no'},
          ),
        );
        row['raw_${Uri.parse(host).host}'] = '${r.statusCode}';
      } catch (e) {
        row['raw_${Uri.parse(host).host}'] = 'FAIL ${_short(e)}';
      }
    }

    late Res<ComicDetails> info;
    late Comic chosen;
    final dsw = Stopwatch()..start();
    Res<ComicDetails>? best;
    Comic? bestComic;
    for (final cand in comics.take(5)) {
      try {
        final r = await src.loadComicInfo!(cand.id);
        if (r.error) {
          row['detail_err'] = _short(r.errorMessage);
          continue;
        }
        if (best == null ||
            (r.data.chapters?.length ?? 0) > (best.data.chapters?.length ?? 0)) {
          best = r;
          bestComic = cand;
        }
        if ((r.data.chapters?.length ?? 0) > 0) break;
      } catch (e) {
        row['detail_err'] = _short(e);
      }
    }
    dsw.stop();
    if (best == null) {
      row['detail'] = 'FAIL';
      print('ROUTE ${jsonEncode(row)}');
      return;
    }
    info = best;
    chosen = bestComic!;
    row['detail_ms'] = dsw.elapsedMilliseconds;
    row['id'] = chosen.id;
    row['title'] = info.data.title;
    row['chapters'] = info.data.chapters?.length ?? 0;
    row['read_route'] = src.data['_read_route'] ?? 'unset';
    row['blocked_copy'] = src.data['_blocked_copy'] != null;
    final reg = ComicSource.find('copy_manga');
    row['reg_is_src'] = identical(reg, src);
    row['reg_keys'] = reg?.data.keys.toList() ?? const [];

    final ids = info.data.chapters?.ids.toList() ?? const [];
    if (ids.isEmpty) {
      print('ROUTE ${jsonEncode(row)}');
      return;
    }

    try {
      final psw = Stopwatch()..start();
      final p = await src.loadComicPages!(chosen.id, ids.first);
      psw.stop();
      if (p.error) {
        row['pages'] = 'FAIL ${_short(p.errorMessage)}';
        print('ROUTE ${jsonEncode(row)}');
        return;
      }
      row['pages_ms'] = psw.elapsedMilliseconds;
      row['images'] = p.data.length;
      row['img_first'] = p.data.isEmpty
          ? ''
          : Uri.tryParse(p.data.first)?.host ?? p.data.first;
      if (p.data.isNotEmpty) {
        final sizes = <String>[];
        for (final url in p.data.take(3)) {
          final cfg = (await src.getImageLoadingConfig?.call(
                  url, chosen.id, ids.first)) ??
              <String, dynamic>{};
          final realUrl = (cfg['url'] as String?) ?? url;
          final headers = <String, String>{
            'user-agent': 'Mozilla/5.0',
            ...Map<String, String>.from((cfg['headers'] as Map?) ?? {}),
          };
          final isw = Stopwatch()..start();
          try {
            final ir = await AppDio().get<dynamic>(
              realUrl,
              options: Options(
                responseType: ResponseType.bytes,
                headers: headers,
                extra: const {'retryDisabled': true, 'cache-time': 'no'},
              ),
            );
            isw.stop();
            final bytes = ir.data as List;
            sizes.add('${ir.statusCode} ${bytes.length}B ${isw.elapsedMilliseconds}ms '
                '${ir.headers.value('content-type')}');
          } catch (e) {
            sizes.add('FAIL ${_short(e)}');
          }
        }
        row['imgs'] = sizes;
      }
    } catch (e) {
      row['pages'] = 'FAIL ${_short(e)}';
    }

    print('ROUTE ${jsonEncode(row)}');
  }, timeout: const Timeout(Duration(minutes: 10)));
}

String _short(Object? e) {
  final s = e.toString().replaceAll('\n', ' ');
  return s.length <= 140 ? s : '${s.substring(0, 140)}…';
}
