import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/cache_manager.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/sqlite_connection.dart';
import 'package:venera/network/app_dio_io.dart' show nativeInitRhttp;
import 'package:venera/network/images.dart' show ImageDownloader;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'actual ImageDownloader uses per-request transport for all source fixtures',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'reader-legacy-transport',
      );
      final originalPath = App.dataPath, originalCache = App.cachePath;
      final oldProxy = appdata.settings['proxy'],
          oldDns = appdata.settings['enableDnsOverrides'];
      HttpServer? server;
      StreamSubscription<HttpRequest>? listener;
      final ports = <String, Set<int>>{};
      final tags = <String, List<String?>>{};
      final requests = <String, int>{};
      final delays = <String, int>{};
      try {
        App.dataPath = root.path;
        App.cachePath = root.path;
        appdata.settings['proxy'] = 'direct';
        appdata.settings['enableDnsOverrides'] = false;
        await CacheManager.instance?.close();
        CacheManager.instance = null;
        await nativeInitRhttp();
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final origin = 'http://127.0.0.1:${server.port}';
        listener = server.listen((req) async {
          final source = req.uri.pathSegments.first;
          final sourcePorts = ports.putIfAbsent(source, () => <int>{});
          final isNew = sourcePorts.add(req.connectionInfo!.remotePort);
          requests.update(source, (n) => n + 1, ifAbsent: () => 1);
          tags
              .putIfAbsent(source, () => [])
              .add(req.headers.value('x-fixture-page'));
          // Deterministic server-side simulation of a per-connection startup
          // cost. This is NOT a measurement of actual remote CDN latency.
          if (isNew)
            await Future<void>.delayed(const Duration(milliseconds: 80));
          req.response.headers.contentType = ContentType.binary;
          req.response.contentLength = 4;
          req.response.add([5, 6, 7, 8]);
          await req.response.close();
        });
        for (final source in ['legacy_fixture', 'wnacg', 'miwu']) {
          final src = ComicSource(
            'Synthetic source',
            source,
            null,
            null,
            null,
            null,
            const [],
            null,
            null,
            null,
            null,
            null,
            (image, cid, eid) => Future.value(<String, dynamic>{
              'url': image,
              'headers': {
                'x-fixture-page': Uri.parse(image).path,
                'cache-time': 'no',
              },
            }),
            null,
            'fixture.js',
            '',
            '1.0.0',
            null,
            null,
            null,
            null,
            null,
            null,
            null,
            null,
            null,
            null,
            null,
            null,
            false,
            false,
            null,
            null,
          );
          ComicSourceManager().add(src);
          final timer = Stopwatch()..start();
          for (var i = 1; i <= 3; i++) {
            final url = '$origin/$source/page$i';
            final result = await ImageDownloader.loadComicImage(
              url,
              source,
              'synthetic-comic',
              'synthetic-chapter',
            ).firstWhere((event) => event.imageBytes != null);
            expect(result.imageBytes, [5, 6, 7, 8]);
          }
          timer.stop();
          delays[source] = timer.elapsedMilliseconds;
          expect(tags[source], [
            '/$source/page1',
            '/$source/page2',
            '/$source/page3',
          ]);
          expect(requests[source], 3);
          expect(ports[source]!.length, 3);
        }
        expect(ports['wnacg']!.intersection(ports['miwu']!), isEmpty);
        print(
          'Actual ImageDownloader direct localhost: legacy 3 GETs/3 TCP '
          '(${delays['legacy_fixture']}ms), WNACG 3 GETs/3 TCP '
          '(${delays['wnacg']}ms), Miwu 3 GETs/3 TCP '
          '(${delays['miwu']}ms); synthetic 80ms new-connection cost, '
          'fresh headers and bytes verified.',
        );
      } finally {
        ImageDownloader.cancelAllLoadingImages();
        for (final source in ['legacy_fixture', 'wnacg', 'miwu']) {
          ComicSourceManager().remove(source);
        }
        await listener?.cancel();
        await server?.close(force: true);
        await CacheManager().clear();
        DatabaseGateway.instance.closeManaged('${App.dataPath}/cache.db');
        await CacheManager.instance?.close();
        CacheManager.instance = null;
        App.dataPath = originalPath;
        App.cachePath = originalCache;
        appdata.settings['proxy'] = oldProxy;
        appdata.settings['enableDnsOverrides'] = oldDns;
        await root.delete(recursive: true);
      }
    },
    skip: !Platform.isWindows,
    timeout: const Timeout(Duration(seconds: 45)),
  );
}
