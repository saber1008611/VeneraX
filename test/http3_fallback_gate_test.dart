import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rhttp/rhttp.dart' as rhttp;
import 'package:venera/network/image_http3_fallback.dart';

/// Regression tests for the HTTP/3 fallback gate.
///
/// On the reporting ISP, TCP to these comic hosts is silently dropped: the
/// client sees no RST, only a connect timeout. Everything then depends on
/// recognising a *timeout* as "retry over QUIC". The measured difference:
///
/// | host | HTTP/2 (TCP) | HTTP/3 (QUIC) |
/// |---|---|---|
/// | www.wnacg.site | 2/2 timeout @8s | 4/4 OK, 1.0–11.3s |
/// | www.zerobyw33.com | 2/2 timeout @8s | 4/4 OK, 1.2–1.9s |
/// | www.cdngwc.net (jm) | timeout @7s | OK 200 @513ms |
/// | www.cdnutc.cc (jm) | timeout @7s | OK 200 @2.1s |
/// | www.cdngwc.club (jm) | timeout @7s | OK 200 @3.9s |
/// | www.cdnbtd.cc (jm) | timeout @7s | OK 200 @5.1s |
///
/// Before this gate accepted timeouts, the fallback never engaged and the app
/// reported "Request timed out" for sites a browser opens fine.
void main() {
  RequestOptions opts() => RequestOptions(path: "https://x.test/");

  rhttp.HttpRequest req(String url) => rhttp.HttpRequest(url: url);

  group("timeouts qualify", () {
    test("bare rhttp timeout retries over HTTP/3", () {
      expect(
        shouldFallbackToHttp3(
          rhttp.RhttpTimeoutException(req("https://www.cdngwc.net/setting")),
        ),
        isTrue,
      );
    });

    test("dio connectionTimeout without a response retries", () {
      expect(
        shouldFallbackToHttp3(
          DioException(
            requestOptions: opts(),
            type: DioExceptionType.connectionTimeout,
          ),
        ),
        isTrue,
      );
    });
  });

  group("TLS interruptions still qualify", () {
    test("handshake eof and connection reset retry", () {
      for (final msg in [
        "tls handshake eof",
        "connection reset by peer",
        "forcibly closed by the remote host",
      ]) {
        expect(
          shouldFallbackToHttp3(
            rhttp.RhttpConnectionException(req("https://x.test"), msg),
          ),
          isTrue,
          reason: msg,
        );
      }
    });
  });

  group("non-transient failures do not qualify", () {
    test("a timeout that already produced a response is not retried", () {
      // The server answered, then stalled: another protocol will not fix that.
      expect(
        shouldFallbackToHttp3(
          DioException(
            requestOptions: opts(),
            type: DioExceptionType.connectionTimeout,
            response: Response(requestOptions: opts(), statusCode: 200),
          ),
        ),
        isFalse,
      );
    });

    test("certificate problems are not retried", () {
      expect(
        shouldFallbackToHttp3(
          rhttp.RhttpConnectionException(
            req("https://x.test"),
            "invalid peer certificate: UnknownIssuer",
          ),
        ),
        isFalse,
      );
    });

    test("DNS failures are not retried", () {
      expect(
        shouldFallbackToHttp3(
          rhttp.RhttpConnectionException(
            req("https://x.test"),
            "dns error: failed to lookup address information",
          ),
        ),
        isFalse,
      );
    });

    test("unrelated errors are ignored", () {
      expect(shouldFallbackToHttp3(StateError("boom")), isFalse);
      expect(
        shouldFallbackToHttp3(
          DioException(
            requestOptions: opts(),
            type: DioExceptionType.badResponse,
            response: Response(requestOptions: opts(), statusCode: 404),
          ),
        ),
        isFalse,
      );
    });
  });
}
