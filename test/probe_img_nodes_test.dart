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

/// Probe: which image hosts do 绅士漫画 (wnacg) and 禁漫 (jm) really use, and
/// how fast is each mirror from this network? Prints the host actually used by
/// the source plus a timing for the same page image fetched from every
/// candidate mirror, so we can pick a faster one.
const _root = r'G:\code\venera\venera-configs';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('imgnodes-');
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
    final js = File('$_root\\$file').readAsStringSync().replaceAll('\r\n', '\n');
    final src = await ComicSourceParser().parse(js, '$_root\\$file');
    ComicSourceManager().add(src);
    return src;
  }

  Future<String> timeDownload(String url, Map<String, dynamic>? headers) async {
    final sw = Stopwatch()..start();
    try {
      final res = await AppDio().get<dynamic>(
        url,
        options: Options(
          responseType: ResponseType.bytes,
          connectTimeout: const Duration(seconds: 4),
          // Bypass NetworkCacheManager, otherwise the second host in the list
          // reports a 0 ms "hit" for a file the first one downloaded.
          headers: <String, dynamic>{'cache-time': 'no', ...?headers},
          extra: const {'retryDisabled': true},
        ),
      );
      sw.stop();
      final bytes = (res.data as List).length;
      final kb = bytes / 1024;
      final secs = sw.elapsedMilliseconds / 1000;
      return '${res.statusCode} ${kb.toStringAsFixed(0)}KB '
          '${secs.toStringAsFixed(2)}s ${(kb / secs).toStringAsFixed(0)}KB/s';
    } catch (e) {
      sw.stop();
      return 'ERR ${sw.elapsedMilliseconds}ms ${'$e'.split('\n').first}';
    }
  }

  test('wnacg image hosts', () async {
    final src = await load('wnacg.js');
    final page = src.explorePages.first;
    final listRes = page.loadPageWithOptions != null
        ? await page.loadPageWithOptions!(1, const [])
        : await page.loadPage!(1);
    final comics = listRes.dataOrNull ?? const [];
    if (comics.isEmpty) {
      // ignore: avoid_print
      print('WNACG LIST FAIL ${listRes.errorMessage}');
      return;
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
      print('WNACG no comic with chapters');
      return;
    }
    final epId = info!.data.chapters!.ids.first;
    // ignore: avoid_print
    print('WNACG comic=${chosen.id} ep=$epId '
        'chapters=${info.data.chapters!.length}');
    final pages = await src.loadComicPages!(chosen.id, epId);
    if (pages.error) {
      // ignore: avoid_print
      print('WNACG pages FAIL ${pages.errorMessage}');
      return;
    }
    final images = pages.data;
    final hosts = <String>{};
    for (final u in images) {
      final uri = Uri.tryParse(u);
      if (uri != null) hosts.add(uri.host);
    }
    // ignore: avoid_print
    print('WNACG images=${images.length} hosts=$hosts');
    // ignore: avoid_print
    print('WNACG sample=${images.take(2).join(' | ')}');

    final uri = Uri.parse(images.first);
    for (final host in [
      uri.host,
      'img.wnacg.site',
      for (final n in [1, 2, 3, 4, 5, 6, 7, 8, 9]) 'img$n.wnacg.site',
      'img1.wnacg.cc',
      'img2.wnacg.cc',
      'img.wnacg.com',
    ].toSet()) {
      final url = uri.replace(host: host).toString();
      final cfg = (await src.getImageLoadingConfig
              ?.call(url, chosen.id, epId)) ??
          <String, dynamic>{};
      final realUrl = (cfg['url'] as String?) ?? url;
      final headers = <String, dynamic>{
        'user-agent': 'Mozilla/5.0',
        ...Map<String, dynamic>.from((cfg['headers'] as Map?) ?? {}),
      };
      final result = await timeDownload(realUrl, headers);
      // ignore: avoid_print
      print('WNACG $host -> $result');
    }
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('jm image hosts', () async {
    final src = await load('jm.js');
    final page = src.explorePages.first;
    final listRes = page.loadPageWithOptions != null
        ? await page.loadPageWithOptions!(1, const [])
        : await page.loadPage!(1);
    final comics = listRes.dataOrNull ?? const [];
    if (comics.isEmpty) {
      // ignore: avoid_print
      print('JM LIST FAIL ${listRes.errorMessage}');
      return;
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
      print('JM no comic with chapters');
      return;
    }
    final epId = info!.data.chapters!.ids.first;
    final pages = await src.loadComicPages!(chosen.id, epId);
    if (pages.error) {
      // ignore: avoid_print
      print('JM pages FAIL ${pages.errorMessage}');
      return;
    }
    final images = pages.data;
    // ignore: avoid_print
    print('JM comic=${chosen.id} ep=$epId images=${images.length}');
    // ignore: avoid_print
    print('JM sample=${images.first}');

    final uri = Uri.parse(images.first);
    for (final host in [
      uri.host,
      'cdn-msp.jmapinodeudzn.net',
      'cdn-msp.jmapiproxy1.cc',
      'cdn-msp2.jmapiproxy3.cc',
      'cdn-msp3.jmdanjonproxy.vip',
      'cdn-msp.jmdanjonproxy.xyz',
      'tencent.jmdanjonproxy.xyz',
    ]) {
      final url = uri.replace(host: host).toString();
      final cfg = (await src.getImageLoadingConfig
              ?.call(url, chosen.id, epId)) ??
          <String, dynamic>{};
      final realUrl = (cfg['url'] as String?) ?? url;
      final headers = <String, dynamic>{
        'user-agent': 'Mozilla/5.0',
        ...Map<String, dynamic>.from((cfg['headers'] as Map?) ?? {}),
      };
      String result = '';
      for (var i = 0; i < 2; i++) {
        result = await timeDownload(realUrl, headers);
      }
      // ignore: avoid_print
      print('JM $host -> $result');
    }
  }, timeout: const Timeout(Duration(minutes: 10)));
}
