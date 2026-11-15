import 'package:flutter_test/flutter_test.dart';
import 'package:rhttp/rhttp.dart' as rhttp;
import 'package:venera/network/app_dio_io.dart' show nativeInitRhttp;
import 'package:venera/network/http3_client_pool.dart';

/// Reads the zerobyw landing page over HTTP/3 to discover the current domain.
///
/// The landing page (GitHub Pages) is unreachable over TCP from this machine but
/// answers over QUIC, same as the rest of these hosts.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<String?> fetch(String url) async {
    final settings = rhttp.ClientSettings(
      httpVersionPref: rhttp.HttpVersionPref.http3,
      timeoutSettings: const rhttp.TimeoutSettings(
        connectTimeout: Duration(seconds: 8),
        timeout: Duration(seconds: 25),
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
        }),
      );
      Http3ClientPool.touch(settings);
      if (res is rhttp.HttpBytesResponse) {
        // GitHub Pages serves UTF-8; latin1 keeps every byte addressable.
        return String.fromCharCodes(res.body);
      }
      if (res is rhttp.HttpTextResponse) return res.body;
      return null;
    } catch (e) {
      // ignore: avoid_print
      print('FETCH FAIL $url -> ${e.toString().split('\n').first}');
      return null;
    }
  }

  test('discover zerobyw current domain', () async {
    await nativeInitRhttp();
    final html = await fetch('https://zerobyw.github.io/');
    if (html == null) {
      // ignore: avoid_print
      print('ZERO landing page unreachable over HTTP/3 as well');
      return;
    }
    // ignore: avoid_print
    print('ZERO page length: ${html.length}');
    final domains = RegExp("[^\"'<> ]*zerobyw[^\"'<> ]*")
        .allMatches(html)
        .map((m) => m.group(0)!)
        .toSet();
    // ignore: avoid_print
    print('ZERO domains found: $domains');
    // The page is a redirect stub most of the time; surface that too.
    final refresh = RegExp(r'(?:window\.location|location\.href|http-equiv=.refresh.)[^>]{0,200}')
        .firstMatch(html);
    if (refresh != null) {
      // ignore: avoid_print
      print('ZERO redirect hint: ${refresh.group(0)}');
    }
    // ignore: avoid_print
    print('ZERO head: ${html.length > 600 ? html.substring(0, 600) : html}');
  }, timeout: const Timeout(Duration(minutes: 3)));
}
