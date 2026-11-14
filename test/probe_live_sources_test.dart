import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/js_engine.dart';

/// 联网探针：把仓库里的源脚本挂到 QuickJS 里，真实调用「筛选列表」接口。
/// 只在人工排查时跑（依赖本机网络与 hosts），不属于 CI 用例。
///
/// 跑法：
///   $env:PATH = "G:\code\venera\VeneraX-win;$env:PATH"   # rhttp.dll
///   flutter test test\probe_live_sources_test.dart
const _sourceRoot = r'G:\code\venera\venera-configs';

String _readSource(String name) {
  final file = File('$_sourceRoot\\$name');
  if (!file.existsSync()) {
    throw StateError('source script not found: ${file.path}');
  }
  return file.readAsStringSync().replaceAll('\r\n', '\n');
}

/// 源脚本会读写自身数据，这里换成内存字典（真机上由 ComicSource.data 承担）。
/// 注意：必须挂在 globalThis 上，挂在实例上时每个实例看不到同一份存储。
void _stubRuntime() {
  JsEngine().runCode("""
    globalThis.__stores = {};
    ComicSource.prototype.loadData = function (key) {
      const k = this.key;
      const store = globalThis.__stores[k] ||
        (globalThis.__stores[k] = {});
      const v = store[key];
      return v === undefined ? null : v;
    };
    ComicSource.prototype.saveData = function (key, value) {
      const k = this.key;
      const store = globalThis.__stores[k] ||
        (globalThis.__stores[k] = {});
      store[key] = value;
    };
    ComicSource.prototype.deleteData = function (key) {
      const k = this.key;
      const store = globalThis.__stores[k];
      if (store) {
        delete store[key];
      }
    };
    ComicSource.prototype.loadSetting = function (key) {
      return null;
    };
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

Future<Map<String, dynamic>> _callLoad(
  String globalKey,
  int page,
  List<String> options,
  Map<String, String> filters,
) async {
  final optionsJson = '[${options.map((e) => "'$e'").join(',')}]';
  final filtersJson =
      '{${filters.entries.map((e) => "'${e.key}':'${e.value}'").join(',')}}';
  // runCode 遇到 Promise 会返回 Future，纯同步结果会直接返回 Map，两种都要接。
  final result = await JsEngine().runCode(
    "this['$globalKey'].explore[$page].load(1, $optionsJson, $filtersJson)",
  );
  return Map<String, dynamic>.from(result as Map);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late String previousDataPath;
  late String previousCachePath;
  late TargetPlatform? previousTarget;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('live-sources-');
    previousDataPath = App.dataPath;
    previousCachePath = App.cachePath;
    previousTarget = debugDefaultTargetPlatformOverride;
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    App.dataPath = root.path;
    App.cachePath = (await Directory('${root.path}/cache').create()).path;
    await appdata.init();
    await JsEngine().init();
    _stubRuntime();
  });

  tearDownAll(() async {
    try {
      JsEngine().runCode("this['pica'] = null; this['copy'] = null; this['hot'] = null;");
      await Future<void>.delayed(const Duration(milliseconds: 100));
      JsEngine().dispose();
    } catch (_) {}
    App.dataPath = previousDataPath;
    App.cachePath = previousCachePath;
    debugDefaultTargetPlatformOverride = previousTarget;
    if (root.existsSync()) {
      await root.delete(recursive: true);
    }
  });

  test('pica: login then filtered list and leaderboard', () async {
    _mount('picacomic.js', 'Picacomic', 'pica');

    // 2026-11-14 实测：/auth/sign-in 与 /comics 都只回 {"code":200,"message":"success"}，
    // 既不给 token 也不返回列表（换 IP、换 app-channel 都一样）→ 上游接口目前是空壳，
    // 这里只验证签名与请求链路能跑通，拿不到 token 就跳过后续断言。
    final login = await JsEngine().runCode(
      "this['pica'].login('rider2280', 'qq2391900')",
    ) as Future;
    try {
      expect(await login, isTrue);
    } catch (e) {
      debugPrint('pica login unavailable: $e');
      return;
    }

    final token = JsEngine().runCode("this['pica'].token") as String;
    debugPrint('pica token length: ${token.length}');
    expect(token.length, greaterThan(100));

    final list = await _callLoad('pica', 0, ['dd', '全部'], {});
    final comics = (list['comics'] as List?) ?? [];
    debugPrint('pica list: ${comics.length} items, maxPage=${list['maxPage']}');
    expect(comics, isNotEmpty);
    debugPrint('pica first: ${comics.first['title']} / ${comics.first['cover']}');

    final rank = await _callLoad('pica', 1, ['H24'], {});
    final rankComics = (rank['comics'] as List?) ?? [];
    debugPrint('pica rank: ${rankComics.length} items');
    expect(rankComics, isNotEmpty);
  });

  test('copy manga: filtered list on the rebuilt explore page', () async {
    _mount('copy_manga.js', 'CopyManga', 'copy');

    final list = await _callLoad(
      'copy',
      1,
      ['全部', '*datetime_updated', ''],
      {'题材': '全部', '排序': '*datetime_updated', '类型': ''},
    );
    final comics = (list['comics'] as List?) ?? [];
    debugPrint(
      'copy filtered: ${comics.length} items, maxPage=${list['maxPage']}',
    );
    expect(comics, isNotEmpty);
    debugPrint('copy first: ${comics.first['title']}');

    final theme = await _callLoad(
      'copy',
      1,
      ['愛情', '*popular', 'japan'],
      {'题材': '愛情', '排序': '*popular', '类型': 'japan'},
    );
    final themed = (theme['comics'] as List?) ?? [];
    debugPrint('copy themed: ${themed.length} items');
    expect(themed, isNotEmpty);
  });

  test('hot manga: ranking page', () async {
    _mount('hot_manga.js', 'HotManga', 'hot');

    final rank = await _callLoad('hot', 1, ['', 'week'], {'地区': '', '时间': 'week'});
    final comics = (rank['comics'] as List?) ?? [];
    debugPrint('hot rank: ${comics.length} items, maxPage=${rank['maxPage']}');
    expect(comics, isNotEmpty);
    debugPrint('hot first: ${comics.first['title']} / ${comics.first['description']}');
  });
}
