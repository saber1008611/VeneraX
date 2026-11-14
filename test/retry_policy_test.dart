import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera/network/retry_policy.dart';

/// Regression tests for the transient-failure retry policy.
///
/// Background: on the reporting ISP, ~70 % of TCP/TLS handshakes to the
/// Cloudflare edges that front the comic sites are reset before any response
/// arrives. Without a retry the user gets an error dialog after a 15 s timeout;
/// with it the request usually succeeds on attempt 2–3.
void main() {
  RequestOptions options({
    String method = "GET",
    Map<String, dynamic>? extra,
    CancelToken? cancelToken,
  }) {
    return RequestOptions(
      path: "https://example.com/list",
      method: method,
      extra: extra,
      cancelToken: cancelToken,
    );
  }

  DioException err(DioExceptionType type, {RequestOptions? options}) {
    return DioException(
      requestOptions: options ?? RequestOptions(path: "/"),
      type: type,
    );
  }

  group("transport failures are transient", () {
    const policy = RetryPolicy();

    test("connection reset / terminated handshake retries", () {
      final o = options();
      for (final type in [
        DioExceptionType.connectionTimeout,
        DioExceptionType.connectionError,
        DioExceptionType.sendTimeout,
        DioExceptionType.receiveTimeout,
        DioExceptionType.unknown,
      ]) {
        expect(
          policy.shouldRetryError(err(type, options: o), o),
          isTrue,
          reason: "$type should be retried",
        );
      }
    });

    test("cancelled request is never retried", () {
      final token = CancelToken();
      token.cancel("user left the page");
      final o = options(cancelToken: token);
      expect(
        policy.shouldRetryError(err(DioExceptionType.cancel, options: o), o),
        isFalse,
      );
      // Even a transient type must not revive a cancelled request.
      expect(
        policy.shouldRetryError(
          err(DioExceptionType.connectionError, options: o),
          o,
        ),
        isFalse,
      );
    });

    test("bad certificate is not retried", () {
      final o = options();
      expect(
        policy.shouldRetryError(
          err(DioExceptionType.badCertificate, options: o),
          o,
        ),
        isFalse,
      );
    });
  });

  group("HTTP status codes", () {
    const policy = RetryPolicy();

    test("429 and 5xx retry; 4xx and 2xx do not", () {
      final o = options();
      expect(policy.shouldRetryResponse(429, o), isTrue);
      for (final s in [500, 502, 503, 504, 520, 522, 599]) {
        expect(policy.shouldRetryResponse(s, o), isTrue, reason: "$s");
      }
      for (final s in [200, 201, 301, 400, 401, 403, 404, 410]) {
        expect(policy.shouldRetryResponse(s, o), isFalse, reason: "$s");
      }
      expect(policy.shouldRetryResponse(null, o), isFalse);
    });
  });

  group("attempt budget", () {
    test("stops after maxAttempts", () {
      const policy = RetryPolicy(maxAttempts: 4);
      for (var used = 0; used < 3; used++) {
        final o = options(extra: {RetryPolicy.attemptKey: used});
        expect(
          policy.shouldRetryError(
            err(DioExceptionType.connectionError, options: o),
            o,
          ),
          isTrue,
          reason: "attempt index $used still has budget",
        );
      }
      final spent = options(extra: {RetryPolicy.attemptKey: 3});
      expect(
        policy.shouldRetryError(
          err(DioExceptionType.connectionError, options: spent),
          spent,
        ),
        isFalse,
        reason: "4th attempt is the last, no further retries",
      );
    });

    test("retryDisabled opts a request out entirely", () {
      const policy = RetryPolicy();
      final o = options(extra: {RetryPolicy.disabledKey: true});
      expect(
        policy.shouldRetryError(
          err(DioExceptionType.connectionError, options: o),
          o,
        ),
        isFalse,
      );
    });
  });

  group("method safety", () {
    const policy = RetryPolicy();

    test("GET/HEAD/OPTIONS retry, POST only when opted in", () {
      for (final m in ["GET", "HEAD", "OPTIONS"]) {
        final o = options(method: m);
        expect(
          policy.shouldRetryError(
            err(DioExceptionType.connectionError, options: o),
            o,
          ),
          isTrue,
          reason: m,
        );
      }

      final post = options(method: "POST");
      expect(
        policy.shouldRetryError(
          err(DioExceptionType.connectionError, options: post),
          post,
        ),
        isFalse,
        reason: "a POST may already have mutated server state",
      );

      final optedIn = options(
        method: "POST",
        extra: {RetryPolicy.postKey: true},
      );
      expect(
        policy.shouldRetryError(
          err(DioExceptionType.connectionError, options: optedIn),
          optedIn,
        ),
        isTrue,
      );
    });
  });

  group("backoff", () {
    test("grows exponentially and is capped", () {
      const policy = RetryPolicy(
        baseDelay: Duration(milliseconds: 200),
        maxDelay: Duration(milliseconds: 1500),
      );
      final d1 = policy.delayFor(1);
      final d2 = policy.delayFor(2);
      final d10 = policy.delayFor(10);

      // Jitter adds 10–99 ms on top of the base.
      expect(d1.inMilliseconds, inInclusiveRange(210, 299));
      expect(d2.inMilliseconds, inInclusiveRange(410, 499));
      // Capped at maxDelay + jitter, never unbounded.
      expect(d10.inMilliseconds, lessThanOrEqualTo(1600));
    });
  });
}
