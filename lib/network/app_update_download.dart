import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';

/// Updates are public. Keep the app's proxy, cookies and source credentials
/// out of both the release request and the accelerated package requests.
Dio createUpdateClient() {
  final dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 6),
      receiveTimeout: const Duration(seconds: 12),
    ),
  );
  dio.httpClientAdapter = IOHttpClientAdapter(
    createHttpClient: () => HttpClient()..findProxy = (_) => 'DIRECT',
  );
  return dio;
}

class UpdateVerificationException implements Exception {
  const UpdateVerificationException();
}

/// Only the official release response supplies the SHA-256 and size.
/// Never send a signed redirect, private query parameter or token to a relay.
Future<void> downloadReleaseAsset({
  required Dio dio,
  required String repository,
  required String browserUrl,
  required String apiUrl,
  required String? digest,
  required int expectedSize,
  required File destination,
  required CancelToken cancelToken,
  required void Function(double?) onProgress,
}) async {
  final hash = digest?.trim().toLowerCase() ?? '';
  if (hash.isNotEmpty && !RegExp(r'^sha256:[0-9a-f]{64}$').hasMatch(hash)) {
    throw const UpdateVerificationException();
  }
  final url = Uri.parse(browserUrl);
  final api = Uri.parse(apiUrl);
  bool official(Uri uri, String host, String prefix) =>
      uri.scheme == 'https' &&
      uri.host == host &&
      uri.port == 443 &&
      uri.userInfo.isEmpty &&
      !uri.hasQuery &&
      !uri.hasFragment &&
      uri.path.startsWith(prefix);
  if (!official(url, 'github.com', '/$repository/releases/download/') ||
      !official(api, 'api.github.com', '/repos/$repository/releases/assets/')) {
    throw const FormatException('Invalid release URL');
  }
  final routes = [
    if (hash.isNotEmpty && expectedSize > 0) ...[
      'https://down.mxw.xx.kg/$browserUrl',
      'https://xsadwsd.kdns.fr/$browserUrl',
    ],
    apiUrl,
    browserUrl,
  ];
  for (final route in routes) {
    if (cancelToken.isCancelled) throw cancelToken.cancelError!;
    try {
      await downloadAppUpdate(
        dio: dio,
        url: route,
        destination: destination,
        cancelToken: cancelToken,
        onProgress: onProgress,
        headers: const {'Accept': 'application/octet-stream'},
        expectedSize: expectedSize,
      );
      if (hash.isNotEmpty) {
        final actual = await sha256.bind(destination.openRead()).first;
        if ('sha256:$actual' != hash) throw const UpdateVerificationException();
      }
      if (cancelToken.isCancelled) throw cancelToken.cancelError!;
      return;
    } catch (error) {
      if (await destination.exists()) await destination.delete();
      if (cancelToken.isCancelled) throw cancelToken.cancelError!;
      if (error is FileSystemException || route == routes.last) rethrow;
      onProgress(null);
    }
  }
}

/// Streams an update to disk, closing and removing incomplete files on failure.
Future<void> downloadAppUpdate({
  required Dio dio,
  required String url,
  required File destination,
  required CancelToken cancelToken,
  required void Function(double?) onProgress,
  Map<String, String> headers = const {},
  int expectedSize = 0,
}) async {
  try {
    if (cancelToken.isCancelled) throw cancelToken.cancelError!;
    final response = await dio.get<ResponseBody>(
      url,
      cancelToken: cancelToken,
      options: Options(responseType: ResponseType.stream, headers: headers),
    );
    if (cancelToken.isCancelled) throw cancelToken.cancelError!;
    final body = response.data!;
    final reported = int.tryParse(body.headers['content-length']?.first ?? '');
    final total = expectedSize > 0 ? expectedSize : (reported ?? 0);
    if (response.statusCode != 200 || (reported != null && reported != total)) {
      await body.stream.listen(null).cancel();
      throw const HttpException('Unexpected update response or size');
    }
    var received = 0;
    final sink = destination.openWrite();
    // Observe early disk failures; close() below still propagates the error.
    sink.done.ignore();
    try {
      await for (final chunk in body.stream.timeout(
        const Duration(seconds: 12),
      )) {
        if (cancelToken.isCancelled) throw cancelToken.cancelError!;
        received += chunk.length;
        if (total > 0 && received > total) {
          throw const HttpException('Oversized update package');
        }
        sink.add(chunk);
        onProgress(total > 0 ? received / total : null);
      }
      if (cancelToken.isCancelled) throw cancelToken.cancelError!;
      if (total > 0 && received != total) {
        throw const HttpException('Incomplete update package');
      }
    } finally {
      await sink.close();
    }
    if (cancelToken.isCancelled) throw cancelToken.cancelError!;
  } catch (_) {
    if (await destination.exists()) await destination.delete();
    rethrow;
  }
}
