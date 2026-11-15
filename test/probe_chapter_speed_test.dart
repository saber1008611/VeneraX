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

/// Probe: download a whole chapter the way the reader does (4 concurrent image
/// requests through AppDio, source-provided headers) and report bytes/second.
/// This tells us whether "images load slowly" is real in-app slowness or just
/// an artefact of the single-image curl measurements.
const _root = r'G:\code\venera\venera-configs';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('chapter-speed-');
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
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<ComicSource> load(String file) async {
    final js = File('$_root\\$file')
        .readAsStringSync()
        .replaceAll('\r\n', '\n');
    final src = await ComicSourceParser().parse(js, '$_root\\$file');
    ComicSourceManager().add(src);
    return src;
  }

  Future<(int, int)> timedChapter(String tag, String file, int concurrency) async {
    final src = await load(file);
    final page = src.explorePages.first;
    final listRes = page.loadPageWithOptions != null
        ? await page.loadPageWithOptions!(1, const [])
        : await page.loadPage!(1);
    final comics = listRes.dataOrNull ?? const [];
    if (comics.isEmpty) {
      // ignore: avoid_print
      print('$tag LIST FAIL ${listRes.errorMessage}');
      return (0, 0);
    }
    Res<ComicDetails>? info;
    Comic? chosen;
    for (final cand in comics.take(6)) {
      final r = await src.loadComicInfo!(cand.id);
      if (!r.error && (r.data.chapters?.length ?? 0) > 0) {
        info = r;
        chosen = cand;
        break;
      }
    }
    if (chosen == null) {
      // ignore: avoid_print
      print('$tag no comic with chapters');
      return (0, 0);
    }
    final epId = info!.data.chapters!.ids.first;
    final pages = await src.loadComicPages!(chosen.id, epId);
    if (pages.error) {
      // ignore: avoid_print
      print('$tag pages FAIL ${pages.errorMessage}');
      return (0, 0);
    }
    final images = pages.data;
    // ignore: avoid_print
    print('$tag comic=${chosen.id} ep=$epId images=${images.length} '
        'concurrency=$concurrency');

    var bytes = 0;
    final sw = Stopwatch()..start();
    final queue = List<String>.from(images);
    Future<void> worker(int index) async {
      while (queue.isNotEmpty) {
        final url = queue.removeAt(0);
        final cfg =
            (await src.getImageLoadingConfig?.call(url, chosen!.id, epId)) ??
                <String, dynamic>{};
        final realUrl = (cfg['url'] as String?) ?? url;
        final headers = <String, dynamic>{
          'cache-time': 'no',
          ...Map<String, dynamic>.from((cfg['headers'] as Map?) ?? {}),
        };
        try {
          final res = await AppDio().get<dynamic>(
            realUrl,
            options: Options(
              responseType: ResponseType.bytes,
              headers: headers,
              extra: const {'retryDisabled': true},
            ),
          );
          bytes += (res.data as List).length;
        } catch (e) {
          // ignore: avoid_print
          print('$tag worker$index ERR ${'$e'.split('\n').first}');
        }
      }
    }

    await Future.wait([for (var i = 0; i < concurrency; i++) worker(i)]);
    sw.stop();
    final mb = bytes / 1024 / 1024;
    final secs = sw.elapsedMilliseconds / 1000;
    // ignore: avoid_print
    print('$tag TOTAL ${mb.toStringAsFixed(2)}MB in '
        '${secs.toStringAsFixed(2)}s = '
        '${(mb * 1024 / secs).toStringAsFixed(0)}KB/s');
    return (bytes, sw.elapsedMilliseconds);
  }

  test('jm chapter full download', () async {
    await timedChapter('JM', 'jm.js', 4);
  }, timeout: const Timeout(Duration(minutes: 15)));

  test('wnacg chapter full download', () async {
    await timedChapter('WNACG', 'wnacg.js', 4);
  }, timeout: const Timeout(Duration(minutes: 15)));
}
