import 'package:flutter_test/flutter_test.dart';
import 'package:rhttp/rhttp.dart' as rhttp;
import 'package:venera/network/app_dio_io.dart' show nativeInitRhttp;
import 'package:venera/network/http3_client_pool.dart';

/// Which jm (禁漫) hosts actually answer, and over which protocol.
///
/// The user reports `https://comic18j-neo.com/?shunt=1` opens in a browser over
/// its own shunt routing, while our source talks to the `www.cdn*.cc/net` API
/// domains. Browsers use HTTP/3 and reuse one connection; the source's TCP
/// attempts simply time out. This probe measures each candidate both ways so we
/// pick hosts that really work instead of guessing.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const targets = <String>[
    'https://www.cdngwc.net/setting?app_img_shunt=1&express=',
    'https://www.cdnutc.cc/setting?app_img_shunt=1&express=',
    'https://www.cdngwc.club/setting?app_img_shunt=1&express=',
    'https://www.cdnbtd.cc/setting?app_img_shunt=1&express=',
    'https://comic18j-neo.com/?shunt=1',
    'https://comic18j-neo.com/?shunt=4',
  ];

  const ua =
      'Mozilla/5.0 (Linux; Android 10; K; wv) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Version/4.0 Chrome/130.0.0.0 Mobile Safari/537.36';

  Future<String> once(String url, rhttp.HttpVersionPref pref) async {
    final sw = Stopwatch()..start();
    final settings = rhttp.ClientSettings(
      httpVersionPref: pref,
      timeoutSettings: const rhttp.TimeoutSettings(
        connectTimeout: Duration(seconds: 7),
        timeout: Duration(seconds: 18),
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
      var bytes = 0;
      if (res is rhttp.HttpStreamResponse) {
        await for (final chunk in res.body) {
          bytes += chunk.length;
          if (bytes > 2 * 1024 * 1024) break;
        }
      }
      sw.stop();
      Http3ClientPool.touch(settings);
      return 'OK ${res.statusCode} ${bytes}B ${sw.elapsedMilliseconds}ms';
    } catch (e) {
      sw.stop();
      final s = e.toString().replaceAll('\n', ' ');
      return 'FAIL ${sw.elapsedMilliseconds}ms '
          '${s.length > 60 ? s.substring(0, 60) : s}';
    }
  }

  test('jm hosts over http2 vs http3', () async {
    await nativeInitRhttp();
    for (final url in targets) {
      final h2 = await once(url, rhttp.HttpVersionPref.http2);
      final h3 = await once(url, rhttp.HttpVersionPref.http3);
      // ignore: avoid_print
      print('JM $url\n   h2: $h2\n   h3: $h3');
    }
  }, timeout: const Timeout(Duration(minutes: 9)));
}
