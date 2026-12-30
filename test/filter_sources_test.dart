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
    '14 bundled sources parse with VeneraX QuickJS and expose filters',
    () async {
      final temp = await Directory.systemTemp.createTemp('filter-sources-');
      final previous = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      App.versionForTest = '4.42.7';
      App.dataPath = temp.path;
      App.cachePath = (await Directory('${temp.path}/cache').create()).path;
      await appdata.init();
      await JsEngine().init();
      try {
        JsEngine().runCode(
          'Network.get = Network.post = Network.sendRequest = Network.fetchBytes = async () => {throw Error("Offline test");};void 0',
        );
        final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
        final paths = manifest
            .listAssets()
            .where(
              (p) =>
                  p.startsWith('assets/source_updates/') && p.endsWith('.js'),
            )
            .toList();
        expect(paths, hasLength(14));
        final keys = <String>{};
        var links = 0;
        for (final path in paths) {
          final script = await rootBundle.loadString(path);
          final s = await ComicSourceParser().parse(
            script,
            '${temp.path}/${path.split('/').last}',
          );
          // Keep the parser's delayed startup callback offline.
          JsEngine().runCode(
            'void (ComicSource.sources.${s.key}.init = () => {})',
          );
          expect(keys.add(s.key), isTrue);
          final page = s.explorePages.first;
          expect(page.loadPageWithOptions, isNotNull);
          final groups = page.filterOptions!;
          expect(groups, isNotEmpty);
          for (final g in groups) {
            if (g.label == '榜单') {
              expect(g.defaultValue, '');
              links += g.options.keys.where((k) => k.isNotEmpty).length;
            }
            if (s.key == 'bakamh' && g.label == '分类') expect(g.type, 'select');
            if (s.key == 'dm5' && g.label == '排序')
              expect(g.options.keys.toList(), ['10', '2', '18']);
          }
          debugPrint(
            '${s.key} ${groups.map((g) => "${g.label}(${g.options.length})").join(", ")}',
          );
        }
        expect(keys, contains('dm5'));
        expect(keys, isNot(contains('qingman')));
        expect(links, 54);
        await Future<void>.delayed(const Duration(milliseconds: 200));
      } finally {
        // The settings callbacks live until the test isolate shuts down.
        // Closing QuickJS while Dart still holds them causes a reference error.
        debugDefaultTargetPlatformOverride = previous;
      }
    },
  );
}
