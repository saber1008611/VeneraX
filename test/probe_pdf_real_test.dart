import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/features/comic_storage/remote_pdf.dart';

const _base = 'http://192.168.101.28:29798/dav';
const _user = '178125576@qq.com';
const _pass = 'qq2391900';

class _DavReader {
  _DavReader(this.path);

  final String path;
  final HttpClient _client = HttpClient();
  int requests = 0;
  int bytes = 0;

  String get _auth => 'Basic ${base64Encode(utf8.encode('$_user:$_pass'))}';

  Future<Uint8List> read(int offset, int length) async {
    requests++;
    final request = await _client.getUrl(
      Uri.parse('$_base${Uri.encodeFull(path)}'),
    );
    request.headers.set(HttpHeaders.authorizationHeader, _auth);
    request.headers.set(
      HttpHeaders.rangeHeader,
      'bytes=$offset-${offset + length - 1}',
    );
    final response = await request.close();
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response) {
      builder.add(chunk);
    }
    final data = builder.takeBytes();
    bytes += data.length;
    if (response.statusCode != 206 && response.statusCode != 200) {
      throw StateError('range request failed: ${response.statusCode}');
    }
    return data;
  }

  Future<int> size() async {
    final request = await _client.headUrl(
      Uri.parse('$_base${Uri.encodeFull(path)}'),
    );
    request.headers.set(HttpHeaders.authorizationHeader, _auth);
    final response = await request.close();
    await response.drain<void>();
    return int.parse(response.headers.value(HttpHeaders.contentLengthHeader)!);
  }

  void close() => _client.close(force: true);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    // pdfrx needs a temporary directory; the app gets one from path_provider.
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          return Directory.systemTemp.path;
        });
  });

  test('render the first page of a real remote PDF', () async {
    // TestWidgetsFlutterBinding stubs every HttpClient to 400; this probe needs
    // the real network to reach the WebDAV server.
    HttpOverrides.global = null;
    final path =
        Platform.environment['PROBE_PDF'] ?? '/115/长篇漫画/魔都/01卷.pdf';
    final reader = _DavReader(path);
    final size = await reader.size();
    // ignore: avoid_print
    print('size=$size');
    final stopwatch = Stopwatch()..start();
    final index = await RemotePdfReader.inspect(
      size: size,
      read: reader.read,
      sourceName: 'probe:modu',
    );
    // ignore: avoid_print
    print(
      'inspect: pages=${index.pageCount} ms=${stopwatch.elapsedMilliseconds} '
      'requests=${reader.requests} bytes=${reader.bytes}',
    );
    expect(index.pageCount, greaterThan(0));

    for (final page in [1, 2]) {
      final pageWatch = Stopwatch()..start();
      final data = await RemotePdfReader.renderPage(
        size: size,
        read: reader.read,
        sourceName: 'probe:modu',
        pageNumber: page,
        expectedPageCount: index.pageCount,
      );
      // ignore: avoid_print
      print(
        'page$page: bytes=${data.length} ms=${pageWatch.elapsedMilliseconds} '
        'requests=${reader.requests} bytes=${reader.bytes}',
      );
      expect(data.length, greaterThan(1000));
    }
    await RemotePdfReader.releaseSessions();
    reader.close();
  }, timeout: const Timeout(Duration(minutes: 5)));
}
