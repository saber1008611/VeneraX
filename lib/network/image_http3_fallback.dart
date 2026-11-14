// Ported from Venera-Plus (GPL-3.0) — lib/network/image_http3_fallback.dart.
//
// Some image hosts are blocked by resetting the TCP/TLS handshake for their
// SNI, while the same host answers normally over HTTP/3 (QUIC/UDP). Retrying
// such a request over HTTP/3 is the only way to load the image without a proxy.
import 'package:dio/dio.dart';
import 'package:rhttp/rhttp.dart' as rhttp;

/// How many HTTP/3 attempts a request gets before it is reported as failed.
///
/// With a pooled client (see [Http3ClientPool]) the first attempt uses an
/// already established connection, so the extra attempts only cover a
/// connection that died since it was opened.
const imageHttp3Attempts = 4;

/// Only connection-stage TLS EOF/reset errors qualify, not status/body errors.
bool isImageTlsConnectionInterruption(Object error) {
  if (error is! rhttp.RhttpConnectionException) return false;
  final message = error.message.toLowerCase();
  if (message.contains('certificate') ||
      message.contains('unknownissuer') ||
      message.contains('dns error') ||
      message.contains('dns lookup') ||
      message.contains('failed to lookup address') ||
      message.contains('name resolution')) {
    return false;
  }
  return message.contains('tls handshake eof') ||
      message.contains('connection reset') ||
      message.contains('connectionreset') ||
      message.contains('forcibly closed by the remote host') ||
      (message.contains('handshake') &&
          (message.contains('unexpected eof') ||
              message.contains('unexpectedeof') ||
              message.contains('unexpected end of file') ||
              message.contains('terminated')));
}

/// Whether a failed request should be retried over HTTP/3.
///
/// This is the gate the fallback actually needs, and it is deliberately wider
/// than [isImageTlsConnectionInterruption].
///
/// ## Why a plain timeout must qualify
///
/// Some ISPs do not reset these hosts' TCP handshake — they silently drop the
/// SYN, so the client sees nothing at all until the connect timeout expires.
/// Measured on the reporting machine against `www.wnacg.site`:
///
/// | protocol | result |
/// |---|---|
/// | HTTP/2 over TCP | 2/2 attempts timed out at ~8 s |
/// | HTTP/3 over QUIC | **4/4 succeeded** in 1.0–11.3 s |
///
/// `zerobyw33.com` behaved the same way (2/2 timeout vs 4/4 success), and
/// `comic18j-neo.com` returned a body over QUIC on 4/4 attempts while TCP
/// succeeded only once.
///
/// Because the failure surfaced as `RhttpTimeoutException`, the old gate
/// (`isImageTlsConnectionInterruption`, which matches only TLS EOF/reset
/// strings) returned false and the working HTTP/3 path was never tried. That is
/// exactly why a browser — which speaks HTTP/3 — opened these sites while the
/// app reported "Request timed out".
///
/// Deliberately excluded: certificate problems, DNS failures, cancellations and
/// any error that carries an HTTP status, so a genuine 4xx/5xx still surfaces
/// unchanged instead of being silently retried on another protocol.
bool shouldFallbackToHttp3(Object error) {
  if (isImageTlsConnectionInterruption(error)) return true;
  if (error is DioException) {
    // A timeout that already produced a response is a server-side stall, not a
    // blocked handshake; retrying it over QUIC would not help.
    if (error.response != null) return false;
    return error.type == DioExceptionType.connectionTimeout;
  }
  // A bare connect timeout with no response: this is how a silently dropped SYN
  // surfaces, and it is precisely the case HTTP/3 fixes.
  if (error is rhttp.RhttpTimeoutException) return true;
  return false;
}

Duration imageHttp3HeaderTimeout(
  RequestOptions options,
  rhttp.ClientSettings settings,
) {
  var timeout = const Duration(seconds: 5);
  for (final configured in [
    options.connectTimeout,
    options.receiveTimeout,
    settings.timeoutSettings?.connectTimeout,
  ]) {
    if (configured != null &&
        configured > Duration.zero &&
        configured < timeout) {
      timeout = configured;
    }
  }
  return timeout;
}

/// Retain both failures without adding signed URLs or credentials to diagnostics.
class ImageHttp3FallbackFailure implements Exception {
  const ImageHttp3FallbackFailure({
    required this.originalError,
    required this.fallbackError,
  });

  final Object originalError;
  final Object fallbackError;

  @override
  String toString() =>
      'Image request failed over TCP/TLS and HTTP/3 '
      '(TCP/TLS: ${originalError.runtimeType}, '
      'HTTP/3: ${fallbackError.runtimeType})';
}
