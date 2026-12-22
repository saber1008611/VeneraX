import 'dart:async';

import 'package:crypto/crypto.dart';
import 'package:venera/foundation/download_cbz.dart';
import 'package:venera/utils/io.dart';
import 'webdav.dart';

/// A deliberately small client. Never follow redirects, overwrite an object,
/// retry a write, or try to roll back on the server after an ambiguous result.
class DownloadWebDav {
  DownloadWebDav(this.endpoint);
  final WebDavEndpoint endpoint;
  HttpClient? _active;
  static const _timeout = Duration(seconds: 60);
  void abort() => _active?.close(force: true);

  static bool validSegment(String s) =>
      safeDownloadName(s) && !RegExp(r'%[0-9a-fA-F]{2}').hasMatch(s);

  Future<void> create({
    required File file,
    required String digest,
    required String directory,
    String? book,
    required String name,
    required bool verify,
    required bool Function() allowed,
    void Function(double value, bool verifying)? progress,
  }) async {
    final base = Uri.parse(endpoint.url);
    final parts = directory.split('/').where((s) => s.isNotEmpty).toList();
    if (!['https', 'http'].contains(base.scheme) ||
        base.host.isEmpty ||
        base.userInfo.isNotEmpty ||
        base.hasQuery ||
        base.hasFragment ||
        directory.isEmpty ||
        ![
          ...base.pathSegments.where((s) => s.isNotEmpty),
          ...parts,
          if (book != null) book,
          name,
        ].every(validSegment) ||
        !(name.endsWith('.cbz') || name.endsWith('.pdf'))) {
      throw const FormatException('Invalid WebDAV destination');
    }
    void check() {
      if (!allowed()) throw const UploadError('Upload stopped');
    }

    check();
    final size = await file.length();
    if (size <= 0 || await cbzDigest(file) != digest) {
      throw const UploadError('Local CBZ changed');
    }
    final client = HttpClient()
      ..connectionTimeout = _timeout
      ..autoUncompress = false;
    _active = client;
    Future<HttpClientRequest> open(String method, Uri uri) async {
      check();
      final req = await client.openUrl(method, uri).timeout(_timeout);
      req.followRedirects = false;
      req.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      endpoint.authHeaders.forEach(req.headers.set);
      check();
      return req;
    }

    Future<int> status(HttpClientRequest req) async {
      final response = await req.close().timeout(_timeout);
      final code = response.statusCode;
      await response.drain<void>().timeout(_timeout);
      return code;
    }

    try {
      if (book != null) {
        parts.add(book);
        final uri = Uri.parse('${endpoint.fileUrl(parts.join('/'))}/');
        final exists = await status(await open('HEAD', uri));
        if (exists == 404) {
          final mk = await open('MKCOL', uri);
          mk.headers.set(HttpHeaders.ifNoneMatchHeader, '*');
          mk.contentLength = 0;
          final code = await status(mk);
          if (code != 201) throw UploadError('MKCOL $code');
        } else if (exists != 200 && exists != 204) {
          throw UploadError('HEAD $exists');
        }
      }
      final dest = Uri.parse(endpoint.fileUrl([...parts, name].join('/')));
      final prior = await status(await open('HEAD', dest));
      if (prior == 200 || prior == 204) {
        throw const UploadError('Remote file already exists');
      }
      if (prior != 404) throw UploadError('HEAD $prior');
      final request = await open('PUT', dest);
      request.headers.set(HttpHeaders.ifNoneMatchHeader, '*');
      request.headers.contentType = ContentType(
        'application',
        name.endsWith('.pdf') ? 'pdf' : 'vnd.comicbook+zip',
      );
      request.contentLength = size;
      var sent = 0;
      await request
          .addStream(
            readFileChunked(file, expectedLength: size).map((bytes) {
              check();
              sent += bytes.length;
              progress?.call(sent / size, false);
              return bytes;
            }),
          )
          .timeout(const Duration(hours: 2));
      final code = await status(request);
      if (code != 201) throw UploadError('PUT $code');
      check();
      if (!verify) return;
      final response = await (await open(
        'GET',
        dest,
      )).close().timeout(_timeout);
      if (response.statusCode != 200) {
        throw UploadError('GET ${response.statusCode}');
      }
      var received = 0;
      final actual = await sha256
          .bind(
            response.timeout(_timeout).map((chunk) {
              check();
              received += chunk.length;
              if (received > size) {
                throw const UploadError('Verification failed');
              }
              progress?.call(received / size, true);
              return chunk;
            }),
          )
          .first;
      check();
      if (received != size || actual.toString() != digest) {
        throw const UploadError('Verification failed');
      }
    } catch (_) {
      check();
      rethrow;
    } finally {
      client.close(force: true);
      _active = null;
    }
  }
}

class UploadError implements Exception {
  const UploadError(this.message);
  final String message;
  @override
  String toString() => message;
}
