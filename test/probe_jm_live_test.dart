import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/js_engine.dart';

/// 联网探针（非确定性，仅供人工排查）：走真实源脚本的请求链路，验证
/// 1) 换线路 + 超时是否生效；2) 响应解密是否正确；3) 单次请求耗时。
/// 跑法：flutter test test\probe_jm_live_test.dart
const _sourceRoot = r'G:\code\venera\venera-configs';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late String previousDataPath;
  late String previousCachePath;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('jm-live-');
    previousDataPath = App.dataPath;
    previousCachePath = App.cachePath;
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    App.dataPath = root.path;
    App.cachePath = (await Directory('${root.path}/cache').create()).path;
    await appdata.init();
    await JsEngine().init();
    // 单测里没有 Dart 侧的源注册表，把存储钩子换成内存实现。
    JsEngine().runCode("""
      ComicSource.prototype.loadData = function () { return null };
      ComicSource.prototype.loadSetting = function () { return null };
      ComicSource.prototype.saveData = function () {};
      ComicSource.prototype.deleteData = function () {};
    """);
    final js = File('$_sourceRoot\\jm.js').readAsStringSync().replaceAll('\r\n', '\n');
    JsEngine().runCode("""
      (() => {
        $js
        this['jm'] = new JM()
      }).call()
    """, 'jm.js');
  });

  tearDownAll(() async {
    try {
      JsEngine().runCode("this['jm'] = null");
      JsEngine().dispose();
    } catch (_) {}
    App.dataPath = previousDataPath;
    App.cachePath = previousCachePath;
    if (root.existsSync()) await root.delete(recursive: true);
  });

  test('jm /setting and /categories/filter through the source script', () async {
    final started = DateTime.now();
    final setting = await JsEngine().runCode(
      "this['jm'].get('https://www.cdngwc.net/setting?app_img_shunt=1&express=')",
    );
    final settingMs = DateTime.now().difference(started).inMilliseconds;
    final settingJson = jsonDecode(setting as String) as Map<String, dynamic>;
    // ignore: avoid_print
    print('setting: ${settingMs}ms img_host=${settingJson['img_host']}');

    final listStarted = DateTime.now();
    final list = await JsEngine().runCode(
      "this['jm'].get('https://www.cdngwc.net/categories/filter?o=mr&page=1')",
    );
    final listMs = DateTime.now().difference(listStarted).inMilliseconds;
    final listJson = jsonDecode(list as String) as Map<String, dynamic>;
    final content = (listJson['content'] as List?) ?? const [];
    // ignore: avoid_print
    print('list: ${listMs}ms total=${listJson['total']} items=${content.length}');

    expect(settingJson.containsKey('img_host'), isTrue);
    expect(content, isNotEmpty);
    // 死线路 40 秒超时的老问题：单次请求不应该再拖到 20 秒以上。
    expect(settingMs, lessThan(20000));
    expect(listMs, lessThan(20000));
  }, timeout: const Timeout(Duration(minutes: 4)));
}
