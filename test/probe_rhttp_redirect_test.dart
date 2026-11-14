import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rhttp/rhttp.dart';

/// 直接测 rhttp 是否跟随 301（App 的图片 CDN 依赖它）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('rhttp follows redirect', () async {
    await Rhttp.init();
    const url =
        'https://storage-b.go2778.com/static/tobs/sub_storage_1/4a/71/'
        '4a71dc14-1b3a-43d9-a1d1-1adfe18d9c73.jpg';
    final settings = ClientSettings(
      redirectSettings: const RedirectSettings.limited(5),
      throwOnStatusCode: false,
    );
    final res = await Rhttp.request(
      method: HttpMethod.get,
      url: url,
      settings: settings,
      expectBody: HttpExpectBody.bytes,
      headers: HttpHeaders.rawMap(const {'user-agent': 'okhttp/3.8.1'}),
    );
    if (res is HttpBytesResponse) {
      debugPrint('rhttp: status=${res.statusCode} bytes=${res.body.length}');
    } else {
      debugPrint('rhttp: ${res.runtimeType}');
    }

    final client = await RhttpClient.create(settings: settings);
    final res2 = await client.request(
      method: HttpMethod.get,
      url: url,
      expectBody: HttpExpectBody.bytes,
    );
    if (res2 is HttpBytesResponse) {
      debugPrint('client: status=${res2.statusCode} bytes=${res2.body.length}');
    }
    client.dispose();
  }, timeout: const Timeout(Duration(minutes: 2)));

  tearDownAll(() {});
}
