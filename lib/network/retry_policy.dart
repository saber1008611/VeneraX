import 'dart:math';

import 'package:dio/dio.dart';

/// Decides whether a failed request is worth repeating, and how long to wait.
///
/// ## Why this exists
///
/// Comic sites are almost all fronted by Cloudflare, and on the affected ISP a
/// fraction of the TCP/TLS handshakes to those edges are reset before the
/// response body starts. Measured on the reporting machine against
/// `comic18j-neo.com` with no proxy: **3 of 10** requests succeeded, the
/// successes returned in 1.1–1.9 s, and every failure hung until the 15 s
/// connect timeout. One attempt therefore fails ~70 % of the time and burns
/// 15 s doing it.
///
/// Retrying turns that into `1 - 0.7^4 ≈ 76 %` at four attempts (and ~97 % at
/// eight). Because a reset usually comes back as a connection error rather
/// than a timeout, the retries themselves are fast, so the user sees a short
/// pause instead of an error dialog.
///
/// ## Scope
///
/// Only *transient* failures are retried:
/// * no response at all — connectionTimeout / connectionError / sendTimeout /
///   receiveTimeout / unknown transport errors (reset, terminated handshake);
/// * HTTP 429 and 5xx.
///
/// Never retried: 4xx (the request itself is wrong), cancelled requests,
/// requests the caller flagged with `extra["retryDisabled"]`, and non-idempotent
/// methods unless the caller opted in via `extra["retryPost"]`.
class RetryPolicy {
  const RetryPolicy({
    this.maxAttempts = 4,
    this.baseDelay = const Duration(milliseconds: 200),
    this.maxDelay = const Duration(milliseconds: 1500),
  });

  /// Total attempts including the first one.
  final int maxAttempts;

  /// Delay before the first retry; doubled for each subsequent attempt.
  final Duration baseDelay;
  final Duration maxDelay;

  /// Disabled per-request with `extra["retryDisabled"] = true`.
  static const String disabledKey = "retryDisabled";

  /// Attempt counter kept in `extra` so nested re-issues share it.
  static const String attemptKey = "retryAttempt";

  /// Set on sources whose POST endpoints are safe to repeat (e.g. a search
  /// POST that only reads). Defaults to off.
  static const String postKey = "retryPost";

  static const Set<String> _idempotent = {"GET", "HEAD", "OPTIONS"};

  bool shouldRetryError(DioException err, RequestOptions options) {
    if (!_withinBudget(options)) return false;
    if (!_methodAllowed(options)) return false;
    if (!isTransient(err)) return false;
    return true;
  }

  bool shouldRetryResponse(int? status, RequestOptions options) {
    if (!_withinBudget(options)) return false;
    if (!_methodAllowed(options)) return false;
    return isRetryableStatus(status);
  }

  bool _withinBudget(RequestOptions options) {
    if (options.extra[disabledKey] == true) return false;
    if (options.cancelToken?.isCancelled ?? false) return false;
    final used = (options.extra[attemptKey] as int?) ?? 0;
    return used < maxAttempts - 1;
  }

  bool _methodAllowed(RequestOptions options) {
    final method = options.method.toUpperCase();
    if (_idempotent.contains(method)) return true;
    return options.extra[postKey] == true;
  }

  /// Transport-level failures that carry no response.
  static bool isTransient(DioException err) {
    switch (err.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.connectionError:
      case DioExceptionType.unknown:
        return true;
      case DioExceptionType.badResponse:
        return isRetryableStatus(err.response?.statusCode);
      case DioExceptionType.badCertificate:
      case DioExceptionType.cancel:
        return false;
      // A timeout raised while converting the payload is not a transport
      // failure — repeating the request would produce the same bad data.
      case DioExceptionType.transformTimeout:
        return false;
    }
  }

  static bool isRetryableStatus(int? status) {
    if (status == null) return false;
    return status == 429 || (status >= 500 && status <= 599);
  }

  /// Exponential backoff with jitter, so a burst of parallel image requests
  /// does not retry in lockstep and re-trip the same edge into resetting again.
  Duration delayFor(int attempt, {Random? random}) {
    final rng = random ?? Random();
    final exp = baseDelay * pow(2, max(0, attempt - 1)).toInt();
    final capped = exp > maxDelay ? maxDelay : exp;
    return capped + Duration(milliseconds: 10 + rng.nextInt(90));
  }

  /// Short human-readable reason for the log line.
  static String describe(DioException err) {
    final text = err.error?.toString() ?? err.message ?? err.type.name;
    return text.length <= 120 ? text : "${text.substring(0, 120)}…";
  }
}
