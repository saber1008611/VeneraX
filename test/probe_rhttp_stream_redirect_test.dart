import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rhttp/rhttp.dart';

/// 对比 bytes / stream 两种响应体模式下 rhttp 是否跟随 301。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const url =
      'https://storage-b.go2778.com/static/tobs/sub_storage_1/4a/71/'
      '4a71dc14-1b3a-43d9-a1d1-1adfe18d9c73.jpg';

  final settings = ClientSettings(
    redirectSettings: const RedirectSettings.limited(5),
    throwOnStatusCode: false,
  );

  test('bytes', () async {
    await Rhttp.init();
    final res = await Rhttp.request(
      method: HttpMethod.get,
      url: url,
      settings: settings,
      expectBody: HttpExpectBody.bytes,
    ) as HttpBytesResponse;
    debugPrint('bytes: status=${res.statusCode} len=${res.body.length}');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('stream', () async {
    final res = await Rhttp.request(
      method: HttpMethod.get,
      url: url,
      settings: settings,
      expectBody: HttpExpectBody.stream,
    ) as HttpStreamResponse;
    var total = 0;
    await for (final chunk in res.body) {
      total += chunk.length;
    }
    debugPrint('stream: status=${res.statusCode} len=$total');
  }, timeout: const Timeout(Duration(minutes: 2)));
}
