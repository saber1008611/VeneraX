import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/js_engine.dart';
import 'package:venera/utils/translations.dart';

/// Reproduces the app's real login path for vomic and picacomic.
///
/// Unlike the earlier probe this does NOT stub loadData/saveData: it runs the
/// same `account.login` closure the UI invokes, against the real JS engine, and
/// reports the exact error text the user would see.
const _root = r'G:\code\venera\venera-configs';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('login-probe-');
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
    await JsEngine().init();
  });

  tearDownAll(() async {
    try {
      JsEngine().dispose();
    } catch (_) {}
  });

  Future<ComicSource> mount(String file) async {
    final js = File('$_root\\$file')
        .readAsStringSync()
        .replaceAll('\r\n', '\n');
    return ComicSourceParser().parse(js, '$_root\\$file');
  }

  test('vomic login with the real account', () async {
    final source = await mount('vomicmh.js');
    // ignore: avoid_print
    print('VOMIC parsed: ${source.name} v${source.version}');
    final loginFunc = source.account?.login;
    // ignore: avoid_print
    print('VOMIC login closure present: ${loginFunc != null}');
    if (loginFunc == null) {
      fail('vomic exposes no account.login');
    }

    final res = await loginFunc('13435801376', 'qq2391900');
    // ignore: avoid_print
    print('VOMIC login result: error=${res.error} '
        'msg=${res.errorMessage} data=${res.dataOrNull}');
    expect(res.error, isFalse, reason: 'login must succeed with a real account');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('picacomic login with the real account', () async {
    final source = await mount('picacomic.js');
    // ignore: avoid_print
    print('PICA parsed: ${source.name} v${source.version}');
    final loginFunc = source.account?.login;
    // ignore: avoid_print
    print('PICA login closure present: ${loginFunc != null}');
    if (loginFunc == null) {
      fail('picacomic exposes no account.login');
    }

    final res = await loginFunc('rider2280', 'qq2391900');
    // ignore: avoid_print
    print('PICA login result: error=${res.error} '
        'msg=${res.errorMessage} data=${res.dataOrNull}');
  }, timeout: const Timeout(Duration(minutes: 2)));
}
