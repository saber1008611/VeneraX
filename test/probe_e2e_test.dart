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

/// End-to-end probe of the nine bundled sources.
///
/// Runs the real parser and the real AppDio, so the HTTP/3 fallback added to
/// shouldFallbackToHttp3 / app_dio_io.dart is exercised exactly as in the app.
/// Covers: list page, cover URL + download, detail, chapter list, first page
/// image download. Login-gated sources are reported as such rather than failed.
const _root = r'G:\code\venera\venera-configs';

const _files = <String>[
  'copy_manga.js',
  'jm.js',
  'hot_manga.js',
  'wnacg.js',
  'zaimanhua.js',
  'zerobyw33.js',
  'komiic.js',
  'vomicmh.js',
  'picacomic.js',
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('e2e-');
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

  test('all sources live', () async {
    final rows = <Map<String, dynamic>>[];

    for (final file in _files) {
      final row = <String, dynamic>{'file': file};
      late ComicSource src;
      try {
        final js =
            File('$_root\\$file').readAsStringSync().replaceAll('\r\n', '\n');
        src = await ComicSourceParser().parse(js, '$_root\\$file');
        // The engine resolves save_data through ComicSource.find(key), which only
        // sees registered sources. The app registers them during startup; a bare
        // parser run does not, so register here or every saveData call throws
        // "Null check operator used on a null value".
        ComicSourceManager().add(src);
        row['parse'] = 'ok';
        row['name'] = src.name;
        row['ver'] = src.version;
      } catch (e) {
        row['parse'] = 'FAIL ${_short(e)}';
        rows.add(row);
        print('E2E ${jsonEncode(row)}');
        continue;
      }

      // ---- list ----
      final page = src.explorePages.isNotEmpty ? src.explorePages.first : null;
      if (page == null) {
        row['list'] = 'no explore page';
        rows.add(row);
        print('E2E ${jsonEncode(row)}');
        continue;
      }

      final sw = Stopwatch()..start();
      Res<List<Comic>>? listRes;
      try {
        listRes = page.loadPageWithOptions != null
            ? await page.loadPageWithOptions!(1, const [])
            : await page.loadPage!(1);
      } catch (e) {
        row['list'] = 'FAIL ${_short(e)}';
      }
      sw.stop();
      row['list_ms'] = sw.elapsedMilliseconds;

      final comics = listRes?.dataOrNull ?? const <Comic>[];
      if (listRes == null) {
        // already recorded
      } else if (listRes.error) {
        row['list'] = 'FAIL ${_short(listRes.errorMessage)}';
      } else {
        row['list'] = '${comics.length} items';
      }

      if (comics.isEmpty) {
        rows.add(row);
        print('E2E ${jsonEncode(row)}');
        continue;
      }

      final first = comics.first;
      row['sample'] = first.title;
      row['id'] = first.id;

      // ---- cover ----
      final cover = first.cover;
      if (cover.isEmpty) {
        row['cover'] = 'EMPTY';
      } else if (cover.contains('undefined')) {
        row['cover'] = 'BROKEN $cover';
      } else {
        row['cover'] = 'url-ok';
        try {
          final cfg = (await src.getThumbnailLoadingConfig?.call(
                cover,
                first.id,
              )) ??
              <String, dynamic>{};
          final url = (cfg['url'] as String?) ?? cover;
          final headers = <String, String>{
            'user-agent': 'Mozilla/5.0',
            ...Map<String, String>.from((cfg['headers'] as Map?) ?? {}),
          };
          final csw = Stopwatch()..start();
          final r = await AppDio().get<dynamic>(
            url,
            options: Options(responseType: ResponseType.bytes, headers: headers),
          );
          csw.stop();
          row['cover_dl'] =
              '${r.statusCode} ${(r.data as List).length}B ${csw.elapsedMilliseconds}ms';
        } catch (e) {
          row['cover_dl'] = 'FAIL ${_short(e)}';
        }
      }

      // ---- detail ----
      if (src.loadComicInfo == null) {
        rows.add(row);
        print('E2E ${jsonEncode(row)}');
        continue;
      }
      // Some sources list placeholders that resolve to zero chapters (vomic
      // publishes empty entries, verified against its API). Walk the first few
      // until one actually has chapters so the pages/image legs get exercised.
      Res<ComicDetails>? info;
      var chosen = first;
      final dsw = Stopwatch()..start();
      for (final cand in comics.take(4)) {
        try {
          final r = await src.loadComicInfo!(cand.id);
          if (r.error) {
            info = r;
            row['detail'] = 'FAIL ${_short(r.errorMessage)}';
            continue;
          }
          info = r;
          chosen = cand;
          if ((r.data.chapters?.length ?? 0) > 0) break;
        } catch (e) {
          row['detail'] = 'FAIL ${_short(e)}';
        }
      }
      dsw.stop();
      row['detail_ms'] = dsw.elapsedMilliseconds;
      row['id'] = chosen.id;
      if (info != null) {
        if (info.error) {
          row['detail'] = 'FAIL ${_short(info.errorMessage)}';
        } else {
          final d = info.data;
          row['detail'] = 'ok';
          row['title'] = d.title;
          row['chapters'] = d.chapters?.length ?? 0;

          final ids = d.chapters?.ids.toList() ?? const [];
          if (ids.isNotEmpty && src.loadComicPages != null) {
            try {
              final psw = Stopwatch()..start();
              final p = await src.loadComicPages!(chosen.id, ids.first);
              psw.stop();
              if (p.error) {
                row['pages'] = 'FAIL ${_short(p.errorMessage)}';
              } else {
                final imgs = p.data;
                row['images'] = imgs.length;
                row['pages_ms'] = psw.elapsedMilliseconds;
                if (imgs.isNotEmpty) {
                  try {
                    final cfg = (await src.getImageLoadingConfig?.call(
                          imgs.first,
                          chosen.id,
                          ids.first,
                        )) ??
                        <String, dynamic>{};
                    final url = (cfg['url'] as String?) ?? imgs.first;
                    final headers = <String, String>{
                      'user-agent': 'Mozilla/5.0',
                      ...Map<String, String>.from((cfg['headers'] as Map?) ?? {}),
                    };
                    final isw = Stopwatch()..start();
                    final ir = await AppDio().get<dynamic>(
                      url,
                      options: Options(
                        responseType: ResponseType.bytes,
                        headers: headers,
                      ),
                    );
                    isw.stop();
                    row['img_dl'] =
                        '${ir.statusCode} ${(ir.data as List).length}B ${isw.elapsedMilliseconds}ms';
                  } catch (e) {
                    row['img_dl'] = 'FAIL ${_short(e)}';
                  }
                }
              }
            } catch (e) {
              row['pages'] = 'FAIL ${_short(e)}';
            }
          }
        }
      }

      rows.add(row);
      print('E2E ${jsonEncode(row)}');
    }

    print('E2E_SUMMARY ${jsonEncode(rows)}');
  }, timeout: const Timeout(Duration(minutes: 15)));
}

String _short(Object? e) {
  final s = e.toString().replaceAll('\n', ' ');
  return s.length <= 110 ? s : '${s.substring(0, 110)}…';
}
