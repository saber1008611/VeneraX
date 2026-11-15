import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/js_engine.dart';
import 'package:venera/network/app_dio_io.dart' show nativeInitRhttp;
import 'package:venera/utils/translations.dart';

/// Probe: what does each app_img_shunt value really return *through the app's
/// own request path*? Runs the source's own helpers inside QuickJS so token
/// generation and AES response decryption are exactly what the app uses.
const _root = r'G:\code\venera\venera-configs';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('jm-shunt-');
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

  test('shunt hosts as the app sees them', () async {
    final js =
        File('$_root\\jm.js').readAsStringSync().replaceAll('\r\n', '\n');
    final src = await ComicSourceParser().parse(js, '$_root\\jm.js');
    ComicSourceManager().add(src);
    var res = JsEngine().runCode('''
      (async () => {
        let src = ComicSource.sources.jm
        let out = {}
        for (let shunt of [0, 1, 2, 3, 4]) {
          try {
            let raw = await src.get(src.baseUrl + "/setting?app_img_shunt=" + shunt + "&express=")
            let setting = JSON.parse(raw)
            out[shunt] = setting["img_host"] ?? null
          } catch (e) {
            out[shunt] = "ERR " + e
          }
        }
        out["app_shunts"] = await (async () => {
          try {
            let raw = await src.get(src.baseUrl + "/setting?app_img_shunt=0&express=")
            return JSON.parse(raw)["app_shunts"] ?? null
          } catch (e) { return "ERR " + e }
        })()
        return JSON.stringify(out)
      })()
    ''');
    if (res is Future) res = await res;
    // ignore: avoid_print
    print('SHUNTS $res');
  }, timeout: const Timeout(Duration(minutes: 10)));
}
