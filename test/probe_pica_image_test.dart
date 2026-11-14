import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

const _url =
    'https://storage-b.go2778.com/static/tobs/sub_storage_1/4a/71/4a71dc14-1b3a-43d9-a1d1-1adfe18d9c73.jpg';

Future<void> _fetch(String label, {bool headers = false, bool follow = true}) async {
  final client = HttpClient()..autoUncompress = true;
  client.connectionTimeout = const Duration(seconds: 20);
  final request = await client.getUrl(Uri.parse(_url));
  request.followRedirects = follow;
  if (headers) {
    request.headers.set('user-agent', 'okhttp/3.8.1');
    request.headers.set('accept', 'image/*,*/*');
  }
  final response = await request.close();
  final bytes = await response.fold<int>(0, (sum, chunk) => sum + chunk.length);
  client.close();
  debugPrint('$label: status=${response.statusCode} bytes=$bytes');
  if (response.statusCode != 200) {
    debugPrint('$label headers: ${response.headers}');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('image fetch', () async {
    await _fetch('plain+follow');
    await _fetch('plain+follow', headers: true);
    await _fetch('no-follow', follow: false);
  }, timeout: const Timeout(Duration(minutes: 2)));
}
