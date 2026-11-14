import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/features/comic_storage/remote_pdf.dart';

const _base = 'http://192.168.101.28:29798/dav';
const _user = '178125576@qq.com';
const _pass = 'qq2391900';
const _dir = '/115/长篇漫画/PDF单页[麻辣教师GTO 1-12卷][藤沢享][东立]/';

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
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          return Directory.systemTemp.path;
        });
  });

  test('render pages 1..12 of a GTO volume', () async {
    HttpOverrides.global = null;
    final volume =
        Platform.environment['PROBE_VOL'] ?? 'Vol.01';
    final name = volume == 'Vol.12'
        ? 'Vol.12end.pdf'
        : '$volume.pdf';
    final reader = _DavReader('$_dir[麻辣教師GTO愛藏版][藤沢亨][東立]$name');
    final size = await reader.size();
    final index = await RemotePdfReader.inspect(
      size: size,
      read: reader.read,
      sourceName: 'probe:gto:$name',
    );
    // ignore: avoid_print
    print('inspect pages=${index.pageCount} requests=${reader.requests}');
    for (var page = 1; page <= 12; page++) {
      final watch = Stopwatch()..start();
      try {
        final data = await RemotePdfReader.renderPage(
          size: size,
          read: reader.read,
          sourceName: 'probe:gto:$name',
          pageNumber: page,
          expectedPageCount: index.pageCount,
        );
        // ignore: avoid_print
        print(
          'page$page bytes=${data.length} ms=${watch.elapsedMilliseconds} '
          'requests=${reader.requests} bytes=${reader.bytes}',
        );
      } catch (error) {
        // ignore: avoid_print
        print('page$page FAILED: $error');
        break;
      }
    }
    await RemotePdfReader.releaseSessions();
    reader.close();
  }, timeout: const Timeout(Duration(minutes: 25)));
}
