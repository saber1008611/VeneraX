import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/network/app_dio_io.dart';
import 'package:venera/network/proxy.dart';

/// Live regression probe for the Pica image transport. No proxy is used.
/// Run with:
/// flutter test test/pica_io_transport_test.dart
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('dart:io image adapter honors pinned DNS and reuses connections', () async {
    // flutter_test replaces HttpClient with a mock returning 400. This probe
    // intentionally measures the real dart:io socket/TLS path.
    HttpOverrides.global = null;
    final root = await Directory.systemTemp.createTemp('pica-io-probe-');
    App.dataPath = root.path;
    App.cachePath = (await Directory('${root.path}/cache').create()).path;
    await appdata.init();
    appdata.settings['proxy'] = 'direct';
    appdata.settings['enableDnsOverrides'] = true;
    appdata.settings['dnsOverrides'] = {
      'storage1.picacomic.com': ['104.20.42.9', '172.66.173.71'],
    };
    appdata.settings['ignoreBadCertificate'] = false;
    final proxy = await getProxy();
    expect(proxy, isNull);

    final urls = File(
      r'G:\code\venera\venera-configs\docs\learning\pica_storage1_samples_20261227.txt',
    ).readAsLinesSync().where((line) => line.trim().startsWith('https://')).toList();
    final adapter = sharedIOImageAdapter(proxy: proxy);
    expect(identical(adapter, sharedIOImageAdapter(proxy: proxy)), isTrue);
    final sw = Stopwatch()..start();
    var next = 0;
    final results = <Map<String, dynamic>>[];
    Future<void> worker() async {
      while (next < urls.length) {
        final url = urls[next++];
        final start = sw.elapsedMilliseconds;
        try {
          final dio = Dio(BaseOptions(responseType: ResponseType.bytes));
          dio.httpClientAdapter = adapter;
          final response = await dio.get<List<int>>(
            url,
            options: Options(
              headers: {
                'user-agent': 'okhttp/3.8.1',
                'accept': 'image/*,*/*',
              },
            ),
          );
          final bytes = response.data!;
          results.add({
            'ok': response.statusCode == 200 && bytes.length > 1000,
            'ms': sw.elapsedMilliseconds - start,
            'bytes': bytes.length,
            'kind': url.endsWith('/cover.webp') ? 'cover' : 'original',
            'error': null,
          });
        } catch (e) {
          results.add({
            'ok': false,
            'ms': sw.elapsedMilliseconds - start,
            'bytes': 0,
            'kind': url.endsWith('/cover.webp') ? 'cover' : 'original',
            'error': '$e',
          });
        }
      }
    }

    await Future.wait(List.generate(6, (_) => worker()));
    results.sort((a, b) => (a['ms'] as int).compareTo(b['ms'] as int));
    int pct(double p) => results[(results.length * p).floor().clamp(0, results.length - 1)]['ms'] as int;
    final ok = results.where((r) => r['ok'] == true).length;
    final bytes = results.fold<int>(0, (sum, r) => sum + (r['bytes'] as int));
    print('Pica IO direct total=${results.length} ok=$ok bytes=$bytes '
        'wallMs=${sw.elapsedMilliseconds} p50=${pct(.5)} p95=${pct(.95)} max=${pct(1)}');
    for (final failure in results.where((r) => r['ok'] != true).take(3)) {
      print('FAIL $failure');
    }
    expect(ok, results.length);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
