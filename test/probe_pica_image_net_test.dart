import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/js_engine.dart';

/// 用 App 自己的网络栈（rhttp）取一张哔咔图片，确认 301 跨域跳转能被跟随。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('app network follows pica image redirect', () async {
    await JsEngine().init();
    const url =
        'https://storage-b.go2778.com/static/tobs/sub_storage_1/4a/71/'
        '4a71dc14-1b3a-43d9-a1d1-1adfe18d9c73.jpg';
    final result = await JsEngine().runCode("""
      (async () => {
        const res = await Network.get("$url", {
          "user-agent": "okhttp/3.8.1",
          "accept": "image/*,*/*",
        }, { allowHttp3Fallback: false })
        return { status: res.status, size: res.body.length }
      })()
    """);
    final map = Map<String, dynamic>.from(result as Map);
    debugPrint('image: status=${map['status']} size=${map['size']}');
    expect(map['status'], 200);
    expect(map['size'], greaterThan(10000));
  }, timeout: const Timeout(Duration(minutes: 2)));

  tearDownAll(() {
    JsEngine().dispose();
  });
}
