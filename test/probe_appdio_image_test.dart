import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/network/app_dio.dart';

/// 用 App 自己的 AppDio 取哔咔图片，确认它在适配器层是否跟随 301。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    appdata.settings['proxy'] = 'direct';
    appdata.settings['enableDnsOverrides'] = false;
  });

  test('appdio image', () async {
    final dio = AppDio(BaseOptions(validateStatus: (s) => s != null));
    const url =
        'https://storage-b.go2778.com/static/tobs/sub_storage_1/4a/71/'
        '4a71dc14-1b3a-43d9-a1d1-1adfe18d9c73.jpg';
    final res = await dio.get<dynamic>(
      url,
      options: Options(
        responseType: ResponseType.bytes,
        headers: {'user-agent': 'okhttp/3.8.1'},
      ),
    );
    final data = res.data;
    debugPrint(
      'appdio: status=${res.statusCode} '
      'len=${data is List ? data.length : -1} '
      'location=${res.headers.value('location')}',
    );
  }, timeout: const Timeout(Duration(minutes: 2)));
}
