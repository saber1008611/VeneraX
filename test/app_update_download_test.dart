import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/foundation/app_update.dart';
import 'package:venera/network/app_update_download.dart';

class _ResponseAdapter implements HttpClientAdapter {
  _ResponseAdapter(this.respond);
  final ResponseBody Function(RequestOptions) respond;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => respond(options);

  @override
  void close({bool force = false}) {}
}

void main() {
  test(
    'Android prefers the signed arm64 release in a mixed GitHub release',
    () {
      const apk = 'VeneraX-4.40.44+80057-arm64.apk';
      expect(
        selectAndroidUpdateApk([
          'VeneraX-4.40.44+80057-win64.zip',
          'VeneraX-universal.apk',
          'VeneraX-arm64-v8a-debug.apk',
          'VeneraX-armeabi-v7a.apk',
          apk,
        ]),
        apk,
      );
      expect(selectAndroidUpdateApk(['app-release.apk']), 'app-release.apk');
      expect(
        selectAndroidUpdateApk(['app.apk', 'universal.apk']),
        'universal.apk',
      );
      expect(
        selectAndroidUpdateApk([
          'app-x86_64.apk',
          'app-armeabi-v7a.apk',
          'app-arm64-unsigned.apk',
          'app-arm64-profile.apk',
          'win64.zip',
        ]),
        isNull,
      );
    },
  );

  late Directory directory;
  late File file;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('venerax-update-test-');
    file = File('${directory.path}/package.zip');
  });
  tearDown(() async => directory.delete(recursive: true));

  group('release assets', () {
    const repo = 'saber1008611/VeneraX';
    const browser =
        'https://github.com/$repo/releases/download/4.40.44/VeneraX%2B80057.zip';
    const api = 'https://api.github.com/repos/$repo/releases/assets/42';
    const mirrors = [
      'https://down.mxw.xx.kg/$browser',
      'https://xsadwsd.kdns.fr/$browser',
    ];
    const bytes = [1, 2, 3, 4];
    final requests = <RequestOptions>[];
    late Dio dio;
    late CancelToken token;
    late String? digest;
    ResponseBody valid() => ResponseBody.fromBytes(bytes, 200);

    setUp(() {
      requests.clear();
      token = CancelToken();
      digest = 'sha256:${sha256.convert(bytes)}';
      dio = Dio();
    });
    tearDown(() => dio.close(force: true));

    Future<void> fetch(
      List<ResponseBody> replies, {
      String url = browser,
      String apiUrl = api,
      void Function(double?)? progress,
    }) {
      dio.httpClientAdapter = _ResponseAdapter((request) {
        requests.add(request);
        return replies.removeAt(0);
      });
      return downloadReleaseAsset(
        dio: dio,
        repository: repo,
        browserUrl: url,
        apiUrl: apiUrl,
        digest: digest,
        expectedSize: bytes.length,
        destination: file,
        cancelToken: token,
        onProgress: progress ?? (_) {},
      );
    }

    test('rejects same-length corruption and false size before API', () async {
      await fetch([
        ResponseBody.fromBytes([4, 3, 2, 1], 200),
        ResponseBody.fromBytes(
          bytes,
          200,
          headers: {
            'content-length': ['5'],
          },
        ),
        valid(),
      ]);
      expect(requests.map((r) => r.path), [...mirrors, api]);
      expect(requests.last.headers['Accept'], 'application/octet-stream');
      expect(await file.readAsBytes(), bytes);
    });

    test(
      'oversized response retries once and accepts verified mirror',
      () async {
        await fetch([
          ResponseBody.fromBytes([...bytes, 0], 200),
          valid(),
        ]);
        expect(requests.map((r) => r.path), mirrors);
        expect(await file.readAsBytes(), bytes);
      },
    );

    test('no digest uses only official routes, including fallback', () async {
      digest = null;
      await fetch([ResponseBody.fromBytes([], 503), valid()]);
      expect(requests.map((r) => r.path), [api, browser]);
      expect(await file.readAsBytes(), bytes);
    });

    test(
      'untrusted URLs and malformed digest fail before requesting',
      () async {
        for (final url in [
          '$browser?token=secret',
          browser.replaceFirst('github.com', 'github.com.evil.invalid'),
          browser.replaceFirst(repo, 'other/repo'),
          browser.replaceFirst('https:', 'http:'),
        ]) {
          await expectLater(fetch([], url: url), throwsFormatException);
        }
        await expectLater(fetch([], apiUrl: '$api#bad'), throwsFormatException);
        digest = 'sha256:bad';
        await expectLater(
          fetch([]),
          throwsA(isA<UpdateVerificationException>()),
        );
        expect(requests, isEmpty);
        expect(await file.exists(), isFalse);
      },
    );

    test('cancellation stops retries and removes partial output', () async {
      await expectLater(
        fetch([valid()], progress: (_) => token.cancel()),
        throwsA(isA<DioException>()),
      );
      expect(requests, hasLength(1));
      expect(await file.exists(), isFalse);
    });

    test('no unverified file survives failed routes', () async {
      await expectLater(
        fetch(
          List.generate(4, (_) => ResponseBody.fromBytes([0, 0, 0, 0], 200)),
        ),
        throwsA(isA<UpdateVerificationException>()),
      );
      expect(requests.map((r) => r.path), [...mirrors, api, browser]);
      expect(await file.exists(), isFalse);
    });
  });

  Future<void> download(
    ResponseBody body, {
    CancelToken? token,
    void Function(double?)? progress,
    int size = 0,
  }) async {
    final dio = Dio()..httpClientAdapter = _ResponseAdapter((_) => body);
    try {
      await downloadAppUpdate(
        dio: dio,
        url: 'https://updates.invalid/package.zip',
        destination: file,
        cancelToken: token ?? CancelToken(),
        onProgress: progress ?? (_) {},
        expectedSize: size,
      );
    } finally {
      dio.close(force: true);
    }
  }

  test('writes complete package and reports progress', () async {
    final progress = <double?>[];
    await download(
      ResponseBody.fromBytes(
        [1, 2, 3, 4],
        200,
        headers: {
          'content-length': ['4'],
        },
      ),
      progress: progress.add,
    );
    expect(await file.readAsBytes(), [1, 2, 3, 4]);
    expect(progress.last, 1);
  });

  test('unknown package length uses indeterminate progress', () async {
    final progress = <double?>[];
    await download(ResponseBody.fromBytes([1, 2], 200), progress: progress.add);
    expect(progress, isNotEmpty);
    expect(progress.every((value) => value == null), isTrue);
    expect(await file.length(), 2);
  });

  test(
    'a truncated package is removed before installation can be offered',
    () async {
      await expectLater(
        download(ResponseBody.fromBytes([1, 2], 200), size: 4),
        throwsA(isA<HttpException>()),
      );
      expect(await file.exists(), isFalse);
    },
  );

  test(
    'cancelling mid-stream closes and deletes the partial package',
    () async {
      final token = CancelToken();
      final body = ResponseBody(
        Stream.fromIterable([
          Uint8List.fromList([1, 2]),
          Uint8List.fromList([3, 4]),
        ]),
        200,
      );
      await expectLater(
        download(body, token: token, size: 4, progress: (_) => token.cancel()),
        throwsA(isA<DioException>()),
      );
      expect(await file.exists(), isFalse);
    },
  );

  test('stream failures close the file and allow a successful retry', () async {
    Stream<Uint8List> broken() async* {
      yield Uint8List.fromList([1, 2]);
      throw const HttpException('connection interrupted');
    }

    await expectLater(download(ResponseBody(broken(), 200)), throwsA(anything));
    expect(await file.exists(), isFalse);
    await download(ResponseBody.fromBytes([3, 4], 200), size: 2);
    expect(await file.readAsBytes(), [3, 4]);
  });

  test('a dismissed dialog never begins writing a package', () async {
    final token = CancelToken()..cancel();
    await expectLater(
      download(ResponseBody.fromBytes([1], 200), token: token),
      throwsA(isA<DioException>()),
    );
    expect(await file.exists(), isFalse);
  });

  test(
    'early disk errors are handled while network chunks are still pending',
    () async {
      file = File('${directory.path}/missing/package.zip');
      Stream<Uint8List> delayed() async* {
        yield Uint8List.fromList([1]);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        yield Uint8List.fromList([2]);
      }

      await expectLater(
        download(ResponseBody(delayed(), 200)),
        throwsA(isA<FileSystemException>()),
      );
      expect(await file.exists(), isFalse);
    },
  );
}
