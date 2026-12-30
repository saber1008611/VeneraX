import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/js_engine.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'explicitly imported bundled source fixtures register in Discover in an isolated profile',
    () async {
      final temp = await Directory.systemTemp.createTemp(
        'filter-registration-',
      );
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      App.versionForTest = '4.42.7';
      App.dataPath = temp.path;
      App.cachePath = (await Directory('${temp.path}/cache').create()).path;
      await appdata.init();
      await JsEngine().init();
      JsEngine().runCode('''
    Network.get = Network.post = Network.sendRequest = Network.fetchBytes = async () => {throw Error("Offline test");};
    ComicSource.sources=new Proxy(ComicSource.sources,{set:(target,key,src)=>{src.init=()=>{};target[key]=src;return true;}});
    void 0
   ''');
      final scripts = await Directory(
        '${temp.path}/comic_source',
      ).create(recursive: true);
      final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
      for (final path in manifest.listAssets().where(
        (p) => p.startsWith('assets/source_updates/') && p.endsWith('.js'),
      )) {
        await File(
          '${scripts.path}/${path.split("/").last}',
        ).writeAsString(await rootBundle.loadString(path), flush: true);
      }
      await ComicSourceManager().init();
      final sources = ComicSourceManager().scriptSources;
      expect(sources, hasLength(14));
      final titles = appdata.settings['explore_pages'] as List;
      for (final s in sources) {
        final title = s.explorePages.first.title;
        expect(titles, contains(title), reason: s.key);
        debugPrint('${s.key} => $title');
      }
      expect(
        sources.map((s) => s.explorePages.first.title).toSet(),
        hasLength(14),
      );
      await Future<void>.delayed(const Duration(milliseconds: 200));
      debugDefaultTargetPlatformOverride = null;
    },
  );
}
