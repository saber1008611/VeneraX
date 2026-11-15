import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/js_engine.dart';
import 'package:venera/network/app_dio_io.dart' show nativeInitRhttp;
import 'package:venera/utils/translations.dart';

/// Probe: jm image line selection + old-image-URL rewriting.
const _root = r'G:\code\venera\venera-configs';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('jm-img-');
    App.dataPath = tmp.path;
    App.cachePath = (await Directory('${tmp.path}/c').create()).path;
    await appdata.init();
    await AppTranslation.init();
    final pubspec =
        File('G:\\code\\venera\\VeneraX\\pubspec.yaml').readAsStringSync();
    App.versionForTest = RegExp(r'^version:\s*([0-9]+\.[0-9]+\.[0-9]+)',
            multiLine: true)
        .firstMatch(pubspec)!
        .group(1)!;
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

  test('image stream default + rewrite', () async {
    final js =
        File('$_root\\jm.js').readAsStringSync().replaceAll('\r\n', '\n');
    final src = await ComicSourceParser().parse(js, '$_root\\jm.js');
    ComicSourceManager().add(src);
    // ignore: avoid_print
    print('VERSION ${src.version}');
    // ignore: avoid_print
    print('IMGSTREAM ${src.settings?['imageStream']}');
    for (final expr in const [
      'typeof ComicSource.sources.jm.rewriteImgHost',
      'typeof ComicSource.sources.jm.overwriteImgUrl',
      'typeof JM',
      'typeof ComicSource.sources.jm.imageUrl',
    ]) {
      var r = JsEngine().runCode(expr);
      if (r is Future) r = await r;
      // ignore: avoid_print
      print('JS $expr => $r');
    }

    final info = await src.loadComicInfo!('1490702');
    if (info.error) {
      // ignore: avoid_print
      print('DETAIL FAIL ${info.errorMessage}');
      return;
    }
    final epId = info.data.chapters!.ids.first;
    final pages = await src.loadComicPages!('1490702', epId);
    if (pages.error) {
      // ignore: avoid_print
      print('PAGES FAIL ${pages.errorMessage}');
      return;
    }
    final url = pages.data.first;
    // ignore: avoid_print
    print('IMAGES ${pages.data.length} first=$url');
    final cfg =
        (await src.getImageLoadingConfig?.call(url, '1490702', epId)) ?? {};
    // ignore: avoid_print
    print('CFG ${cfg['url']} headers=${cfg['headers']}');

    // Old image key on the slow (tencent) line must be moved to the current one.
    final stale =
        'https://tencent.jmdanjonproxy.xyz/media/photos/1490702/00005.webp';
    final fixed =
        (await src.getImageLoadingConfig?.call(stale, '1490702', epId)) ?? {};
    // ignore: avoid_print
    print('REWRITE ${fixed['url']}');
    final other = (await src.getImageLoadingConfig?.call(
            'https://example.com/media/photos/1/2.webp', '1490702', epId)) ??
        {};
    // ignore: avoid_print
    print('REWRITE_OTHER ${other['url']}');
  }, timeout: const Timeout(Duration(minutes: 10)));
}
