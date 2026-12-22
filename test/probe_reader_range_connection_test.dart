import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/network/app_dio_io.dart';
import 'package:venera/network/remote_storage/remote_file_store.dart';
import 'package:venera/network/remote_storage/remote_range_reader.dart';

// Loopback only. Requires the platform rhttp library on the test runner's PATH.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'range requests reuse one connection until the transport changes',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final ports = <int>[];
      server.listen((request) async {
        ports.add(request.connectionInfo!.remotePort);
        final range = request.headers.value('range')!;
        final offset = int.parse(range.split('=').last.split('-').first);
        request.response
          ..statusCode = HttpStatus.partialContent
          ..headers.set('Content-Range', 'bytes $offset-$offset/16')
          ..contentLength = 1
          ..add([offset]);
        await request.response.close();
      });
      appdata.settings['proxy'] = 'direct';
      appdata.settings['ignoreBadCertificate'] = false;
      appdata.settings['enableDnsOverrides'] = false;
      final dio = Dio()..httpClientAdapter = RHttpAdapter();
      addTearDown(dio.close);
      final reader = RemoteRangeReader(
        size: 16,
        dio: dio,
        link: () async =>
            RemoteLink(url: 'http://127.0.0.1:${server.port}/test'),
      );
      for (var i = 0; i < 3; i++) {
        expect(await reader.read(i, 1), [i]);
      }
      expect(ports.toSet(), hasLength(1));
      appdata.settings['ignoreBadCertificate'] = true;
      expect(await reader.read(3, 1), [3]);
      expect(ports[3], isNot(ports[2]));
      appdata.settings['proxy'] = '127.0.0.1:${server.port}';
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      expect(await reader.read(4, 1), [4]);
      expect(ports[4], isNot(ports[3]));
    },
  );
}
