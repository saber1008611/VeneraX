import 'package:flutter_test/flutter_test.dart';
import 'package:rhttp/rhttp.dart' as rhttp;
import 'package:venera/network/app_dio_io.dart' show nativeInitRhttp;
import 'package:venera/network/http3_client_pool.dart';

/// Reads the copymanga landing page and probes its API hosts.
///
/// Both are currently unreachable over TCP here; the landing page may still
/// answer over QUIC, which is how a browser reaches it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<String?> fetch(String url, {bool h3 = true, int bodyLimit = 2 << 20}) async {
    final settings = rhttp.ClientSettings(
      httpVersionPref:
          h3 ? rhttp.HttpVersionPref.http3 : rhttp.HttpVersionPref.http2,
      timeoutSettings: const rhttp.TimeoutSettings(
        connectTimeout: Duration(seconds: 8),
        timeout: Duration(seconds: 22),
      ),
    );
    try {
      final client = await Http3ClientPool.acquire(settings);
      final res = await client.request(
        method: rhttp.HttpMethod.get,
        url: url,
        expectBody: rhttp.HttpExpectBody.bytes,
        headers: rhttp.HttpHeaders.rawMap({
          'user-agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) '
              'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36',
          'accept': 'text/html,application/xhtml+xml',
        }),
      );
      Http3ClientPool.touch(settings);
      if (res is rhttp.HttpBytesResponse) {
        final take = res.body.length > bodyLimit ? res.body.sublist(0, bodyLimit) : res.body;
        return String.fromCharCodes(take);
      }
      if (res is rhttp.HttpTextResponse) return res.body;
      return null;
    } catch (e) {
      // ignore: avoid_print
      print('FETCH ${h3 ? "h3" : "h2"} FAIL $url -> ${e.toString().split('\n').first}');
      return null;
    }
  }

  test('copymanga landing page + api hosts', () async {
    await nativeInitRhttp();

    // 1) landing page over both protocols
    for (final h3 in [false, true]) {
      final html = await fetch('https://copymanga.wwwnav.com/rkfby.html', h3: h3);
      // ignore: avoid_print
      print('COPY landing ${h3 ? "h3" : "h2"}: ${html == null ? "FAIL" : "${html.length} bytes"}');
      if (html != null) {
        final links = RegExp('https?://[^"\'<> ]*copymanga[^"\'<> ]*')
            .allMatches(html)
            .map((m) => m.group(0)!)
            .toSet();
        // ignore: avoid_print
        print('COPY links found: $links');
        final anyLink = RegExp('https?://[^"\'<> ]+')
            .allMatches(html)
            .map((m) => m.group(0)!)
            .where((u) => !u.contains('wwwnav'))
            .toSet();
        // ignore: avoid_print
        print('COPY other links: ${anyLink.take(15).toList()}');
      }
    }

    // 2) api hosts the source already knows, over QUIC
    const hosts = <String>[
      'https://api.copy-manga.com/api/v3/comics?limit=1&offset=0',
      'https://api.copy4000.com/api/v3/comics?limit=1&offset=0',
      'https://api.copy202601.com/api/v3/comics?limit=1&offset=0',
      'https://api.copy5000.com/api/v3/comics?limit=1&offset=0',
      'https://api.copy2000.online/api/v3/comics?limit=1&offset=0',
    ];
    for (final h in hosts) {
      final body = await fetch(h, bodyLimit: 400);
      // ignore: avoid_print
      print('COPY api $h -> ${body == null ? "FAIL" : "OK ${body.length}B ${body.substring(0, body.length > 80 ? 80 : body.length).replaceAll("\n", " ")}"}');
    }
  }, timeout: const Timeout(Duration(minutes: 6)));
}
