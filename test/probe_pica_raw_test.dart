import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/js_engine.dart';

/// 临时探针：看 pica 登录接口的真实响应结构与状态码。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late String previousDataPath;
  late String previousCachePath;
  late TargetPlatform? previousTarget;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('pica-raw-');
    previousDataPath = App.dataPath;
    previousCachePath = App.cachePath;
    previousTarget = debugDefaultTargetPlatformOverride;
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    App.dataPath = root.path;
    App.cachePath = (await Directory('${root.path}/cache').create()).path;
    await appdata.init();
    await JsEngine().init();
  });

  tearDownAll(() async {
    try {
      JsEngine().dispose();
    } catch (_) {}
    App.dataPath = previousDataPath;
    App.cachePath = previousCachePath;
    debugDefaultTargetPlatformOverride = previousTarget;
  });

  test('pica sign-in raw response', () async {
    final src = File(r'G:\code\venera\venera-configs\picacomic.js')
        .readAsStringSync()
        .replaceAll('\r\n', '\n');
    JsEngine().runCode("""
      globalThis.__stores = {};
      ComicSource.prototype.loadData = function (key) {
        const k = this.key;
        const store = globalThis.__stores[k] || (globalThis.__stores[k] = {});
        return store[key] === undefined ? null : store[key];
      };
      ComicSource.prototype.saveData = function (key, value) {
        const k = this.key;
        const store = globalThis.__stores[k] || (globalThis.__stores[k] = {});
        store[key] = value;
      };
      ComicSource.prototype.deleteData = function () {
      };
      (() => {
        $src
        this['pica'] = new Picacomic()
      }).call()
    """);

    final result = await JsEngine().runCode("""
      (async () => {
        const path = '/auth/sign-in'
        const headers = this['pica'].buildHeaders(path, 'POST')
        const res = await Network.post(
          this['pica'].constructor.apiUrl + path, headers,
          JSON.stringify({ email: 'rider2280', password: 'qq2391900' })
        )
        return JSON.stringify({
          status: res.status,
          keys: Object.keys(res),
          bodyType: typeof res.body,
          body: (typeof res.body === 'string' ? res.body : JSON.stringify(res.body)).slice(0, 400)
        })
      })()
    """);
    debugPrint('RAW: $result');
  });
}
