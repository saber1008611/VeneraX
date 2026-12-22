import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/js_engine.dart';

/// 直接加载仓库里的源脚本，验证与图片加载 / 线路切换相关的 JS 钩子。
/// 这些是纯 JS 逻辑，不需要联网，所以放在单元测试里；真实网络行为另由探针脚本测。
const _sourceRoot = r'G:\code\venera\venera-configs';

String _readSource(String name) {
  final file = File('$_sourceRoot\\$name');
  if (!file.existsSync()) {
    throw StateError('source script not found: ${file.path}');
  }
  return file.readAsStringSync().replaceAll('\r\n', '\n');
}

/// 源脚本在构造时会读写自身设置（走 Dart 侧的 ComicSource 注册表）。
/// 单测里没有注册表，所以先把这几个存储方法换成内存实现。
void _stubRuntime() {
  JsEngine().runCode("""
    ComicSource.prototype.loadData = function () { return null };
    ComicSource.prototype.loadSetting = function () { return null };
    ComicSource.prototype.saveData = function () {};
    ComicSource.prototype.deleteData = function () {};
  """);
}

/// 脚本只声明 class，这里按 parser 的方式把它实例化并挂到全局，供断言使用。
void _mount(String name, String className, String globalKey) {
  final js = _readSource(name);
  JsEngine().runCode("""
    (() => {
      $js
      this['$globalKey'] = new $className()
    }).call()
  """, name);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late String previousDataPath;
  late String previousCachePath;
  late TargetPlatform? previousTarget;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('source-hooks-');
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
    // 释放挂到全局的实例，否则 QuickJS 关闭时会报 reference leak。
    try {
      JsEngine().runCode("""
        this['komiicTemp'] = null;
        this['komiicTemp2'] = null;
        this['komiicCoverTemp'] = null;
        this['temp_HotManga'] = null;
        this['temp_CopyManga'] = null;
        this['temp_VomicPlus'] = null;
        this['jmTemp'] = null;
        this['jmTemp2'] = null;
        this['jmTemp3'] = null;
        this['jmLegacyCover'] = null;
        this['jmHealthyCover'] = null;
      """);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      JsEngine().dispose();
    } catch (_) {
      // 引擎关闭失败不影响断言结果，进程退出时资源会一起回收。
    }
    App.dataPath = previousDataPath;
    App.cachePath = previousCachePath;
    debugDefaultTargetPlatformOverride = previousTarget;
    if (root.existsSync()) {
      await root.delete(recursive: true);
    }
  });

  test('komiic image requests carry the chapter page referer', () {
    _mount('komiic.js', 'Komiic', 'komiicTemp');

    final config = JsEngine().runCode(
      "this['komiicTemp'].comic.onImageLoad("
      "'https://komiic.cc/api/image/abc123', '42', '777')",
    );

    expect(config, isA<Map>());
    final headers = Map<String, dynamic>.from(config['headers']);
    // 图片服务只认「章节内页」形式的 Referer，缺了会回 400。
    expect(
      headers['referer'],
      'https://komiic.cc/comic/42/chapter/777/page/1',
    );
    expect(headers['accept'], contains('image'));
  });

  test('komiic thumbnails fall back to the comic page referer', () {
    _mount('komiic.js', 'Komiic', 'komiicTemp2');

    final config = JsEngine().runCode(
      "this['komiicTemp2'].comic.onThumbnailLoad("
      "'https://public.komiic.com/x.webp', '42')",
    );

    expect(config, isA<Map>());
    final headers = Map<String, dynamic>.from(config['headers']);
    expect(headers['referer'], 'https://komiic.cc/comic/42/');
  });

  test('jm skips a cooled down host but keeps it as the last resort', () {
    _mount('jm.js', 'JM', 'jmTemp');

    final result = JsEngine().runCode("""
      (() => {
        const jm = this['jmTemp'];
        jm.loadData = (key) => key === '_host_failures'
          ? JSON.stringify({ '${'www.cdngwc.net'}': Date.now() + 60000 })
          : null;
        jm.saveData = () => {};
        return JSON.stringify({
          alive: jm.aliveHosts(),
          all: jm.candidateHosts(),
        });
      }).call()
    """);
    final data = jsonDecode(result as String) as Map<String, dynamic>;
    final alive = (data['alive'] as List).cast<String>();
    final all = (data['all'] as List).cast<String>();

    expect(all, contains('www.cdngwc.net'));
    expect(alive, isNot(contains('www.cdngwc.net')));
    expect(alive, isNotEmpty);
  });

  test('jm falls back to the full host list when every host failed', () {
    _mount('jm.js', 'JM', 'jmTemp2');

    final result = JsEngine().runCode("""
      (() => {
        const jm = this['jmTemp2'];
        const all = jm.candidateHosts();
        const failures = {};
        for (const host of all) failures[host] = Date.now() + 60000;
        jm.loadData = (key) => key === '_host_failures'
          ? JSON.stringify(failures)
          : null;
        jm.saveData = () => {};
        return JSON.stringify({ alive: jm.aliveHosts(), all: all });
      }).call()
    """);
    final data = jsonDecode(result as String) as Map<String, dynamic>;
    final alive = (data['alive'] as List).cast<String>();
    final all = (data['all'] as List).cast<String>();

    expect(alive, equals(all));
  });

  test('jm request timeout rejects instead of hanging forever', () async {
    _mount('jm.js', 'JM', 'jmTemp3');

    final future = JsEngine().runCode(
      "this['jmTemp3'].withTimeout(new Promise(() => {}), 50, '请求')",
    );

    expect(future, isA<Future>());
    await expectLater(future, throwsA(anything));
  });

  test('komiic covers move off the blocked public.komiic.com host', () {
    _mount('komiic.js', 'Komiic', 'komiicCoverTemp');

    final comic = JsEngine().runCode("""
      this['komiicCoverTemp'].parseComic({
        id: '1',
        title: 't',
        imageUrl: 'https://public.komiic.com/comics/a/cover.webp',
      })
    """);

    // 本机到 public.komiic.com（Cloudflare）会被重置，官方线路 komiic.cc 上
    // 同一个子域是可用的，所以封面要跟着线路走。
    expect(comic['cover'], 'https://public.komiic.cc/comics/a/cover.webp');
  });

  test('jm repairs cover keys recorded before the imageUrl fix', () {
    _mount('jm.js', 'JM', 'jmLegacyCover');

    // 旧版本把静态字段写成 this.imageUrl，历史记录里因此存下了
    // "undefined/media/albums/<id>_3x4.jpg"。这种 key 请求不出去，每次刷新
    // 日志都会刷一行「缩略图地址无法直接请求」。钩子应当就地修好它。
    final config = JsEngine().runCode("""
      this['jmLegacyCover'].comic.onThumbnailLoad(
        'undefined/media/albums/356488_3x4.jpg', '356488')
    """);

    expect(config, isA<Map>());
    final url = config['url'] as String;
    expect(url, startsWith('https://'));
    expect(url, contains('/media/albums/356488_3x4.jpg'));
    expect(url, isNot(contains('undefined')));
  });

  test('jm leaves healthy cover keys untouched', () {
    _mount('jm.js', 'JM', 'jmHealthyCover');

    const healthy = 'https://cdn-msp.jmapinodeudzn.net/media/albums/1_3x4.jpg';
    final config = JsEngine().runCode(
      "this['jmHealthyCover'].comic.onThumbnailLoad('$healthy', '1')",
    );

    expect(config, isA<Map>());
    // 没有需要修复的内容时不要额外覆盖 url，否则会把线路改写逻辑架空。
    expect(config['url'], anyOf(isNull, healthy));
  });

  test('every filtered source exposes exactly one explore page', () {
    // 同一个源只保留一个发现页：筛选都做进那一页，避免发现页出现重复条目。
    final sources = {
      if (File('$_sourceRoot/hot_manga.js').existsSync())
        'hot_manga.js': 'HotManga',
      'copy_manga_hot.js': 'CopyManga',
      'zerobyw33.js': 'ZeroByW33',
      'copy_manga.js': 'CopyManga',
      'vomicmh.js': 'VomicPlus',
    };
    sources.forEach((file, className) {
      _mount(file, className, 'temp_$className');
      final pages = JsEngine().runCode(
        "this['temp_$className'].explore.length",
      );
      expect(pages, 1, reason: '$file should expose a single explore page');
      final hasFilters = JsEngine().runCode(
        "(this['temp_$className'].explore[0].optionList || []).length > 0",
      );
      expect(hasFilters, isTrue, reason: '$file explore page needs filters');
    });
  });
}
