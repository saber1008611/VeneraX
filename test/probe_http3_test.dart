import 'package:flutter_test/flutter_test.dart';
import 'package:rhttp/rhttp.dart' as rhttp;
import 'package:venera/network/app_dio_io.dart' show nativeInitRhttp;
import 'package:venera/network/http3_client_pool.dart';

/// Measures whether wnacg / zerobyw / jm are reachable over QUIC.
///
/// Browsers reach these hosts over HTTP/3 and keep one connection alive, which
/// is why a browser opens them while a fresh TCP connect just times out. The app
/// has an HTTP/3 path but it only engages after a specific TLS-reset error — a
/// plain connect *timeout* never triggers it. This probe reuses the app's own
/// Http3ClientPool so the numbers reflect real app behaviour.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const targets = <String>[
    'https://www.wnacg.site/',
    'https://www.zerobyw33.com/',
    'https://comic18j-neo.com/?shunt=1',
  ];

  const ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36';

  Future<String> once(String url, rhttp.HttpVersionPref pref) async {
    final sw = Stopwatch()..start();
    final settings = rhttp.ClientSettings(
      httpVersionPref: pref,
      timeoutSettings: const rhttp.TimeoutSettings(
        connectTimeout: Duration(seconds: 8),
        timeout: Duration(seconds: 20),
      ),
    );
    try {
      final client = await Http3ClientPool.acquire(settings);
      final res = await client.request(
        method: rhttp.HttpMethod.get,
        url: url,
        expectBody: rhttp.HttpExpectBody.stream,
        headers: rhttp.HttpHeaders.rawMap({'user-agent': ua}),
      );
      // HttpExpectBody.stream yields HttpStreamResponse; drain it so the byte
      // count reflects a real transfer.
      var bytes = 0;
      if (res is rhttp.HttpStreamResponse) {
        await for (final chunk in res.body) {
          bytes += chunk.length;
          if (bytes > 4 * 1024 * 1024) break;
        }
      } else if (res is rhttp.HttpBytesResponse) {
        bytes = res.body.length;
      } else if (res is rhttp.HttpTextResponse) {
        bytes = res.body.length;
      }
      sw.stop();
      Http3ClientPool.touch(settings);
      return 'HTTP ${res.statusCode} ${bytes}B ${res.version.name} '
          '${sw.elapsedMilliseconds}ms';
    } catch (e) {
      sw.stop();
      final s = e.toString().replaceAll('\n', ' ');
      return 'FAIL ${sw.elapsedMilliseconds}ms '
          '${s.length > 90 ? s.substring(0, 90) : s}';
    }
  }

  test('http2 vs http3 reliability', () async {
    // The HTTP/3 pool talks to the Rust side directly; without this bridge init
    // every call throws before it reaches the network.
    await nativeInitRhttp();
    for (final url in targets) {
      final h2 = <String>[];
      for (var i = 0; i < 2; i++) {
        h2.add(await once(url, rhttp.HttpVersionPref.http2));
      }
      final h3 = <String>[];
      for (var i = 0; i < 4; i++) {
        h3.add(await once(url, rhttp.HttpVersionPref.http3));
      }
      // ignore: avoid_print
      print('PROBE $url\n  http2: $h2\n  http3: $h3');
    }
  }, timeout: const Timeout(Duration(minutes: 8)));
}
