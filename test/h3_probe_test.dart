// 诊断：判断本机 HTTP/3（QUIC/UDP 443）是否可用，以及 rhttp 的 h3 取体是否
// 对所有站点都失败。仅用于排障，不参与打包。
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:rhttp/rhttp.dart' as rhttp;

const ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:109.0) '
    'Gecko/20100101 Firefox/121.0';

Future<String> probe(String url, rhttp.HttpVersionPref pref) async {
  final settings = const rhttp.ClientSettings().copyWith(httpVersionPref: pref);
  try {
    final res = await rhttp.Rhttp.request(
      method: rhttp.HttpMethod.get,
      url: url,
      settings: settings,
      expectBody: rhttp.HttpExpectBody.bytes,
      headers: rhttp.HttpHeaders.rawMap({
        'user-agent': ua,
        'accept': '*/*',
      }),
    );
    if (res is rhttp.HttpBytesResponse) {
      return 'status=${res.statusCode} bytes=${res.body.length} '
          'ver=${res.version} ip=${res.remoteIp}';
    }
    return 'unexpected ${res.runtimeType}';
  } catch (e) {
    return 'ERROR $e';
  }
}

void main() {
  test('probe h3 availability', () async {
    await rhttp.Rhttp.init();
    final targets = <String, String>{
      'alidns h3': 'https://dns.alidns.com/resolve',
      'cloudflare-quic': 'https://cloudflare-quic.com/',
      'quic nginx': 'https://quic.nginx.org/',
      'wnacg': 'https://www.wnacg.site/',
      'baidu h3': 'https://www.baidu.com/',
    };
    for (final entry in targets.entries) {
      final h3 = await probe(entry.value, rhttp.HttpVersionPref.http3);
      final h1 = await probe(entry.value, rhttp.HttpVersionPref.http1_1);
      // ignore: avoid_print
      print('${entry.key}: h3=[$h3] h1=[$h1]');
    }
    final empty = Uint8List(0);
    expect(empty.length, 0);
  }, timeout: const Timeout(Duration(minutes: 4)));
}
