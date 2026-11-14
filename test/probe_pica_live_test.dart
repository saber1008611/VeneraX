import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/js_engine.dart';

/// 哔咔源的联网探针：登录 → 列表 → 详情 → 章节图片。
/// 手工排查用（依赖本机网络），不属于 CI 用例。
const _sourceRoot = r'G:\code\venera\venera-configs';

String _readSource(String name) =>
    File('$_sourceRoot\\$name').readAsStringSync().replaceAll('\r\n', '\n');

void _stubRuntime() {
  JsEngine().runCode("""
    globalThis.__stores = {};
    ComicSource.prototype.loadData = function (key) {
      const k = this.key;
      const store = globalThis.__stores[k] || (globalThis.__stores[k] = {});
      const v = store[key];
      return v === undefined ? null : v;
    };
    ComicSource.prototype.saveData = function (key, value) {
      const k = this.key;
      const store = globalThis.__stores[k] || (globalThis.__stores[k] = {});
      store[key] = value;
    };
    ComicSource.prototype.deleteData = function (key) {
      const k = this.key;
      const store = globalThis.__stores[k];
      if (store) { delete store[key]; }
    };
    ComicSource.prototype.loadSetting = function (key) { return null; };
  """);
}

void _mount(String name, String className, String globalKey) {
  final js = _readSource(name);
  JsEngine().runCode("""
    (() => {
      $js
      this['$globalKey'] = new $className()
    }).call()
  """, name);
}

Future<dynamic> _call(String key, String expr) async {
  final result = await JsEngine().runCode(expr.replaceAll('PICA', "this['$key']"));
  return result;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late String previousDataPath;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('pica-live-');
    previousDataPath = App.dataPath;
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    App.dataPath = root.path;
    App.cachePath = (await Directory('${root.path}/cache').create()).path;
    await appdata.init();
    await JsEngine().init();
    _stubRuntime();
    _mount('picacomic.js', 'Picacomic', 'picaTemp');
  });

  tearDownAll(() async {
    try {
      JsEngine().runCode("this['picaTemp'] = null");
      await Future<void>.delayed(const Duration(milliseconds: 100));
      JsEngine().dispose();
    } catch (_) {}
    App.dataPath = previousDataPath;
    if (root.existsSync()) {
      await root.delete(recursive: true);
    }
  });

  test('login, list, detail, chapter pages', () async {
    final ok = await _call('picaTemp', "PICA.login('rider2280', 'qq2391900')");
    debugPrint('login: $ok');
    expect(ok, isTrue);

    for (final entry in {
      'default': "{'排序':'dd','类型':'','榜单':'','只看收藏':'false'}",
      'category 全彩': "{'排序':'dd','类型':'全彩','榜单':'','只看收藏':'false'}",
      'rank H24': "{'排序':'dd','类型':'','榜单':'H24','只看收藏':'false'}",
      'favourite': "{'排序':'dd','类型':'','榜单':'','只看收藏':'true'}",
    }.entries) {
      final res = await _call(
        'picaTemp',
        "PICA.explore[0].load(1, ['dd','','','false'], ${entry.value})",
      );
      final map = Map<String, dynamic>.from(res as Map);
      final comics = (map['comics'] as List).cast<Map>();
      debugPrint(
        'explore ${entry.key}: ${comics.length} items maxPage=${map['maxPage']} '
        'first=${comics.isEmpty ? '' : comics.first['title']}',
      );
      expect(comics, isNotEmpty);
    }

    final list = await _call('picaTemp', "PICA.request('/comics?page=1&s=dd')");
    final docs = (Map<String, dynamic>.from(list)['comics'] as Map)['docs'] as List;
    debugPrint('list: ${docs.length} first=${docs.first['title']}');
    expect(docs, isNotEmpty);

    final first = docs.first as Map;
    final info = await _call(
      'picaTemp',
      "PICA.comic.loadInfo('${first['_id']}', '')",
    );
    final infoMap = Map<String, dynamic>.from(info);
    debugPrint('info title=${infoMap['title']} chapters=${(infoMap['chapters'] as Map).length}');

    final orders = (infoMap['chapters'] as Map).keys.toList();
    debugPrint('orders: $orders');

    final ep = await _call(
      'picaTemp',
      "PICA.comic.loadEp('${first['_id']}', '${orders.first}')",
    );
    final images = (Map<String, dynamic>.from(ep)['images'] as List).cast<String>();
    debugPrint('images: ${images.length} first=${images.isEmpty ? '' : images.first}');
    expect(images, isNotEmpty);

    if (images.isNotEmpty) {
      final client = HttpClient();
      final request = await client.getUrl(Uri.parse(images.first));
      final response = await request.close();
      final bytes = await response.fold<int>(0, (sum, chunk) => sum + chunk.length);
      client.close();
      debugPrint('image status=${response.statusCode} bytes=$bytes');
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
