import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/js_engine.dart';
import 'package:venera/network/app_dio_io.dart' show nativeInitRhttp;
import 'package:venera/utils/translations.dart';

/// Probe: why does the measured "fastest" jm image host come out as tencent?
const _root = r'G:\code\venera\venera-configs';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('jm-probe-');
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

  test('per-host measurement detail', () async {
    final js =
        File('$_root\\jm.js').readAsStringSync().replaceAll('\r\n', '\n');
    final src = await ComicSourceParser().parse(js, '$_root\\jm.js');
    ComicSourceManager().add(src);
    var res = JsEngine().runCode('''
      (async () => {
        let jm = ComicSource.sources.jm
        let hosts = await jm.candidateImgHosts()
        let path = "/media/photos/1490702/00001.webp"
        let headers = jm.getImgHeaders()
        headers["Range"] = "bytes=0-262143"
        let out = []
        for (let host of hosts) {
          let start = Date.now()
          try {
            let r = await Network.fetchBytes("GET", host + path, headers, undefined, { allowHttp3Fallback: true })
            let size = r.body ? r.body.byteLength : 0
            out.push({host: host, status: r.status, size: size, ms: Date.now() - start})
          } catch (e) {
            out.push({host: host, error: "" + e, ms: Date.now() - start})
          }
        }
        return JSON.stringify({hosts: hosts, rows: out})
      })()
    ''');
    if (res is Future) res = await res;
    // ignore: avoid_print
    print('MEASURE $res');
  }, timeout: const Timeout(Duration(minutes: 10)));
}
