import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:rhttp/rhttp.dart' as rhttp;
// rhttp has no public loader override for platforms built from source.
// ignore: implementation_imports
import 'package:rhttp/src/rust/frb_generated.dart' show RustLib;
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/network/http3_client_pool.dart';
import 'package:venera/network/image_http3_fallback.dart';
import 'package:venera/network/proxy.dart';

Future<void>? _rhttpInitFuture;
bool _rhttpInitialized = false;

Future<void> nativeInitRhttp() {
  if (_rhttpInitialized) return Future.value();
  return _rhttpInitFuture ??= _initRhttp();
}

Future<void> _initRhttp() async {
  try {
    if (App.isOhos) {
      await RustLib.init(externalLibrary: ExternalLibrary.open('librhttp.so'));
    } else {
      await rhttp.Rhttp.init();
    }
    _rhttpInitialized = true;
  } catch (e, s) {
    Error.throwWithStackTrace(RhttpInitializationException(e), s);
  } finally {
    if (!_rhttpInitialized) _rhttpInitFuture = null;
  }
}

class RhttpInitializationException implements Exception {
  const RhttpInitializationException(this.cause);

  final Object cause;

  @override
  String toString() =>
      'Failed to initialize rhttp/RustLib. HTTP requests cannot use rhttp. '
      'Cause: $cause';
}

HttpClientAdapter createAppHttpClientAdapter({
  bool enableProxy = true,
  Duration? timeout,
}) => createRHttpAdapter(enableProxy: enableProxy, timeout: timeout);

HttpClientAdapter createRHttpAdapter({
  bool enableProxy = true,
  Duration? timeout,
}) => RHttpAdapter(enableProxy: enableProxy, timeout: timeout);

HttpClientAdapter createIOAdapter({bool enableProxy = true}) =>
    _IOProxyAdapter(enableProxy: enableProxy);

/// A `dart:io` client wired to the app's network settings.
///
/// Paths that deliberately bypass [AppDio] (ranged file downloads, scripts
/// asking for `http_client: dart:io`) must still go through this: `dart:io`
/// trusts only Flutter's built-in root list, never the system store, so a
/// MITM proxy's own root — which the rhttp path accepts — otherwise fails
/// on those paths alone.
HttpClient createIOHttpClient({String? proxy}) {
  final client = HttpClient();
  client.findProxy = (uri) => proxy == null ? 'DIRECT' : 'PROXY $proxy';
  final ignoreBadCertificate = appdata.settings['ignoreBadCertificate'] == true;
  if (ignoreBadCertificate) {
    client.badCertificateCallback = (_, __, ___) => true;
  }
  final overrides = proxy == null
      ? resolveDnsOverrides(
          proxy: proxy,
          enabled: appdata.settings['enableDnsOverrides'] == true,
          config: appdata.settings['dnsOverrides'],
        )
      : const <String, List<String>>{};
  if (overrides.isNotEmpty) {
    client.connectionFactory = (uri, proxyHost, proxyPort) =>
        _connectDioHttp(uri, overrides, ignoreBadCertificate);
  }
  return client;
}

final Map<String, int> _dioDnsNext = {};

/// Connects a `dart:io` HttpClient through the same explicit host overrides as
/// rhttp. DNS poisoning bypasses the OS resolver but does not affect a pinned
/// IP; SNI and certificate verification still use the original URI hostname.
Future<ConnectionTask<Socket>> _connectDioHttp(
  Uri uri,
  Map<String, List<String>> overrides,
  bool ignoreBadCertificate,
) async {
  final configured = overrides[uri.host];
  if (configured == null || configured.isEmpty) {
    final task = await Socket.startConnect(
      uri.host,
      uri.port,
    ).timeout(const Duration(seconds: 6));
    return _secureDioTask(uri, task, ignoreBadCertificate);
  }

  final start = _dioDnsNext[uri.host] ?? 0;
  _dioDnsNext[uri.host] = start + 1;
  Object? lastError;
  StackTrace? lastStack;
  for (var offset = 0; offset < configured.length; offset++) {
    final address = configured[(start + offset) % configured.length];
    try {
      final task = await Socket.startConnect(
        address,
        uri.port,
      ).timeout(const Duration(seconds: 6));
      return await _secureDioTask(uri, task, ignoreBadCertificate);
    } catch (e, st) {
      lastError = e;
      lastStack = st;
    }
  }
  Error.throwWithStackTrace(
    lastError ?? SocketException('No address for ${uri.host}'),
    lastStack ?? StackTrace.current,
  );
}

Future<ConnectionTask<Socket>> _secureDioTask(
  Uri uri,
  ConnectionTask<Socket> task,
  bool ignoreBadCertificate,
) async {
  if (uri.scheme != 'https') return task;
  try {
    final raw = await task.socket.timeout(const Duration(seconds: 6));
    final socket = await SecureSocket.secure(
      raw,
      host: uri.host,
      onBadCertificate: ignoreBadCertificate ? (_) => true : null,
    ).timeout(const Duration(seconds: 8));
    return ConnectionTask.fromSocket(Future.value(socket), task.cancel);
  } catch (_) {
    task.cancel();
    rethrow;
  }
}

final Map<String, IOHttpClientAdapter> _sharedIOImageAdapters = {};

/// One connection-pooling `dart:io` adapter for image requests which explicitly
/// opt in with `http_client: dart:io`.
///
/// The old path built an adapter and an HttpClient for every image, paying a
/// fresh DNS/TCP/TLS setup per page. Keep the pool key tied to the settings
/// that shape the sockets so switching proxy/DNS never reuses stale routing.
IOHttpClientAdapter sharedIOImageAdapter({String? proxy}) {
  final enabled = appdata.settings['enableDnsOverrides'] == true;
  final key = jsonEncode([
    proxy,
    proxy == null
        ? resolveDnsOverrides(
            proxy: proxy,
            enabled: enabled,
            config: appdata.settings['dnsOverrides'],
          )
        : const <String, List<String>>{},
    appdata.settings['ignoreBadCertificate'] == true,
  ]);
  return _sharedIOImageAdapters.putIfAbsent(
    key,
    () => IOHttpClientAdapter(
      createHttpClient: () => createIOHttpClient(proxy: proxy),
    ),
  );
}

/// Built-in fallback for official image hosts which are affected by polluted
/// system DNS on some networks. These are only used for direct connections;
/// explicit user overrides below take precedence. TLS still verifies the
/// original hostname, so a stale or intercepted address cannot become a MITM.
const builtInDnsOverrides = <String, List<String>>{
  'storage1.picacomic.com': ['104.20.42.9', '172.66.173.71'],
};

/// Returns the effective static DNS table for a connection.
///
/// Built-in Pica addresses are always available on direct connections, even
/// when the user has not configured DNS overrides. An enabled user mapping
/// replaces the built-in entry for the same host.
Map<String, List<String>> resolveDnsOverrides({
  required String? proxy,
  required bool enabled,
  required Object? config,
}) {
  final result = <String, List<String>>{
    if (proxy == null)
      for (final entry in builtInDnsOverrides.entries)
        entry.key: List<String>.of(entry.value),
  };
  final custom = buildRhttpDnsOverrides(enabled: enabled, config: config);
  result.addAll(custom);
  return result;
}

Map<String, List<String>> buildRhttpDnsOverrides({
  required bool enabled,
  required Object? config,
}) {
  if (!enabled || config is! Map) return {};

  final result = <String, List<String>>{};
  for (final entry in config.entries) {
    final host = entry.key;
    if (host is! String || host.trim().isEmpty) continue;

    final value = entry.value;
    final addresses = <String>[];
    if (value is String) {
      final address = value.trim();
      if (address.isNotEmpty) addresses.add(address);
    } else if (value is Iterable) {
      for (final item in value) {
        if (item is! String) continue;
        final address = item.trim();
        if (address.isNotEmpty) addresses.add(address);
      }
    }

    if (addresses.isNotEmpty) {
      result[host.trim()] = addresses;
    }
  }
  return result;
}

rhttp.ClientSettings buildRhttpClientSettings({
  required String? proxy,
  required bool enableDnsOverrides,
  required Object? dnsOverrides,
  required bool sni,
  required bool verifyCertificates,
  Duration? timeout,
}) {
  return rhttp.ClientSettings(
    proxySettings: proxy == null
        ? const rhttp.ProxySettings.noProxy()
        : rhttp.ProxySettings.proxy(proxy),
    redirectSettings: const rhttp.RedirectSettings.limited(5),
    // `connectTimeout` only bounds connection establishment; `timeout` bounds
    // the whole request. Without the latter, a connected-but-stalled socket
    // (e.g. an iOS LAN socket left half-open after a network-state change) hangs
    // forever. Callers needing a hard ceiling (WebDAV sync) pass one in; null
    // keeps the previous unbounded behavior for long streaming image reads.
    timeoutSettings: rhttp.TimeoutSettings(
      timeout: timeout,
      connectTimeout: const Duration(seconds: 15),
      keepAliveTimeout: const Duration(seconds: 60),
      keepAlivePing: const Duration(seconds: 30),
    ),
    throwOnStatusCode: false,
    dnsSettings: rhttp.DnsSettings.static(
      overrides: resolveDnsOverrides(
        proxy: proxy,
        enabled: enableDnsOverrides,
        config: dnsOverrides,
      ),
    ),
    tlsSettings: rhttp.TlsSettings(
      sni: sni,
      verifyCertificates: verifyCertificates,
    ),
  );
}

class RHttpAdapter implements HttpClientAdapter {
  RHttpAdapter({this.enableProxy = true, this.timeout});

  final bool enableProxy;

  /// Optional overall request timeout. Null (the default for the app-wide
  /// adapter) leaves requests bounded only by the connect timeout, preserving
  /// the existing behavior for long streaming image reads.
  final Duration? timeout;

  // rhttp settings use identity equality. Keep one stable key per adapter
  // (one RemoteRangeReader per archive), never a global account/session key.
  (String?, bool, bool, String)? _rangeConfig;
  rhttp.ClientSettings? _rangeSettings;

  Future<rhttp.ClientSettings> get settings => _settingsFor(false);

  Future<rhttp.ClientSettings> _settingsFor(bool range) async {
    final proxy = enableProxy ? await getProxy() : null;
    final sni = appdata.settings['sni'] != false;
    final verify = appdata.settings['ignoreBadCertificate'] != true;
    final dns = appdata.settings['dnsOverrides'];
    final enabled = appdata.settings['enableDnsOverrides'] == true;
    if (range) {
      final key = (
        proxy,
        sni,
        verify,
        jsonEncode(
          resolveDnsOverrides(proxy: proxy, enabled: enabled, config: dns),
        ),
      );
      if (key == _rangeConfig) return _rangeSettings!;
      _rangeConfig = key;
    }
    final result = buildRhttpClientSettings(
      proxy: proxy,
      enableDnsOverrides: enabled,
      dnsOverrides: dns,
      sni: sni,
      verifyCertificates: verify,
      timeout: timeout,
    );
    if (range) _rangeSettings = result;
    return result;
  }

  @override
  void close({bool force = false}) {
    final settings = _rangeSettings;
    if (settings != null) RhttpClientPool.discard(settings);
    _rangeSettings = null;
    _rangeConfig = null;
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    await nativeInitRhttp();

    if (options.headers['User-Agent'] == null &&
        options.headers['user-agent'] == null) {
      options.headers['User-Agent'] = 'venera/v${App.version}';
    }

    // A caller may override the Host header to reach a virtual host whose own
    // name is blocked (see e.g. the zerobyw image host). HTTP/2 replaces Host
    // with :authority, which silently sends the request to the wrong virtual
    // host, so such requests must stay on HTTP/1.1.
    final overridesHost = options.headers.keys.any(
      (key) => key.toLowerCase() == 'host',
    );
    final range =
        options.extra['reuseArchiveConnection'] == true &&
        options.method == 'GET' &&
        requestStream == null &&
        !overridesHost;
    var configured = range ? await _settingsFor(true) : await settings;
    if (overridesHost &&
        configured.httpVersionPref != rhttp.HttpVersionPref.http1_1) {
      configured = configured.copyWith(
        httpVersionPref: rhttp.HttpVersionPref.http1_1,
      );
    }

    // dio only reports the cancellation to its own caller; without forwarding
    // it the Rust side keeps streaming the body to completion. Harmless for a
    // small response, wasteful for a cancelled multi-hundred-MB download.
    var cancelToken = rhttp.CancelToken();
    var cancelled = false;
    if (cancelFuture != null) {
      cancelFuture.whenComplete(() {
        cancelled = true;
        cancelToken.cancel();
      });
    }

    late rhttp.HttpResponse res;
    try {
      // HTTP/3 fallback is on by default.
      //
      // It used to be opt-in per source (`allowHttp3Fallback`), which meant only
      // one of the nine bundled sources ever enabled it — and that one did not
      // enable it for covers or page images. Meanwhile the fallback is the only
      // working path on ISPs that silently drop TCP to these hosts: measured
      // here, www.wnacg.site and zerobyw33.com time out 2/2 over TCP but answer
      // 4/4 over QUIC, and a browser (which speaks HTTP/3) opens them fine.
      //
      // Opting *out* is still possible via `disableHttp3Fallback`, because a
      // source that knows its host only speaks HTTP/2 should not pay for a QUIC
      // attempt that cannot succeed.
      final fallbackDisabled = options.extra['disableHttp3Fallback'] == true;
      if (fallbackDisabled) {
        res = await _request(options, requestStream, cancelToken, configured);
      } else {
        try {
          res = await _request(options, requestStream, cancelToken, configured);
        } catch (originalError) {
          // A blocked handshake surfaces either as a TLS reset or — when the SYN
          // is silently dropped — as a plain connect timeout. Both must retry
          // over QUIC; a real 4xx/5xx or a certificate problem must not.
          //
          // HEAD qualifies too: `cache.dart` revalidates a stale cached GET by
          // re-issuing it as HEAD. Leaving HEAD out meant a host reachable only
          // over QUIC failed that revalidation, and the revalidation error was
          // what the caller saw instead of the cached response.
          final eligible =
              !cancelled &&
              const {"GET", "HEAD"}.contains(options.method.toUpperCase()) &&
              options.uri.scheme == 'https' &&
              options.data == null &&
              requestStream == null &&
              configured.httpVersionPref == rhttp.HttpVersionPref.all &&
              configured.proxySettings == const rhttp.ProxySettings.noProxy() &&
              shouldFallbackToHttp3(originalError);
          if (!eligible) rethrow;
          final fallbackToken = rhttp.CancelToken();
          if (cancelled) fallbackToken.cancel();
          final timeout = imageHttp3HeaderTimeout(options, configured);
          final http3Settings = configured.copyWith(
            httpVersionPref: rhttp.HttpVersionPref.http3,
          );
          // A UDP path to the same host is often lossy: a dropped packet breaks
          // the QUIC stream, which rhttp reports as a body decoding error. A
          // request built by `Rhttp.request` also has no client to reuse, so it
          // pays for a fresh QUIC handshake every time — and the handshake is
          // what fails most often. Going through Http3ClientPool keeps one
          // connection alive, so retries only cover genuinely dead connections.
          Object? fallbackError;
          for (var attempt = 0; attempt < imageHttp3Attempts; attempt++) {
            if (cancelled) break;
            final token = attempt == 0 ? fallbackToken : rhttp.CancelToken();
            try {
              final client = await Http3ClientPool.acquire(http3Settings);
              res = await _requestWith(client, options, null, token).timeout(
                timeout,
                onTimeout: () {
                  token.cancel();
                  throw DioException.connectionTimeout(
                    requestOptions: options,
                    timeout: timeout,
                  );
                },
              );
              Http3ClientPool.touch(http3Settings);
              fallbackError = null;
              break;
            } catch (error) {
              fallbackError = error;
              Http3ClientPool.discard(http3Settings);
              if (cancelled) break;
              await Future.delayed(Duration(milliseconds: 150 * (attempt + 1)));
            }
          }
          if (fallbackError != null) {
            throw ImageHttp3FallbackFailure(
              originalError: originalError,
              fallbackError: fallbackError,
            );
          }
        }
      }
    } catch (_) {
      rethrow;
    }
    if (res is! rhttp.HttpStreamResponse) {
      throw Exception('Invalid response type: ${res.runtimeType}');
    }

    final headers = <String, List<String>>{};
    for (final entry in res.headers) {
      final key = entry.$1.toLowerCase();
      headers[key] ??= [];
      headers[key]!.add(entry.$2);
    }
    return ResponseBody(
      res.body,
      res.statusCode,
      statusMessage: _getStatusMessage(res.statusCode),
      isRedirect: false,
      headers: headers,
    );
  }

  Future<rhttp.HttpResponse> _request(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    rhttp.CancelToken? cancelToken,
    rhttp.ClientSettings settings,
  ) async {
    if (identical(settings, _rangeSettings)) {
      final client = await RhttpClientPool.acquire(settings);
      return _requestWith(client, options, requestStream, cancelToken);
    }
    return rhttp.Rhttp.request(
      method: rhttp.HttpMethod(options.method),
      url: options.uri.toString(),
      settings: settings,
      expectBody: rhttp.HttpExpectBody.stream,
      cancelToken: cancelToken,
      body: requestStream == null ? null : rhttp.HttpBody.stream(requestStream),
      headers: _headers(options),
    );
  }

  /// Same as [_request] but reuses an existing [rhttp.RhttpClient], which is
  /// what keeps an established QUIC connection alive across requests.
  Future<rhttp.HttpResponse> _requestWith(
    rhttp.RhttpClient client,
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    rhttp.CancelToken? cancelToken,
  ) {
    return client.request(
      method: rhttp.HttpMethod(options.method),
      url: options.uri.toString(),
      expectBody: rhttp.HttpExpectBody.stream,
      cancelToken: cancelToken,
      body: requestStream == null ? null : rhttp.HttpBody.stream(requestStream),
      headers: _headers(options),
    );
  }

  rhttp.HttpHeaders _headers(RequestOptions options) {
    return rhttp.HttpHeaders.rawMap(
      Map.fromEntries(
        options.headers.entries.map(
          (e) => MapEntry(e.key, e.value.toString().trim()),
        ),
      ),
    );
  }

  static String _getStatusMessage(int statusCode) {
    return switch (statusCode) {
      200 => 'OK',
      201 => 'Created',
      202 => 'Accepted',
      204 => 'No Content',
      206 => 'Partial Content',
      301 => 'Moved Permanently',
      302 => 'Found',
      400 => 'Invalid Status Code 400: The Request is invalid.',
      401 => 'Invalid Status Code 401: The Request is unauthorized.',
      403 =>
        'Invalid Status Code 403: No permission to access the resource. Check your account or network.',
      404 => 'Invalid Status Code 404: Not found.',
      429 =>
        'Invalid Status Code 429: Too many requests. Please try again later.',
      _ => 'Invalid Status Code $statusCode',
    };
  }
}

class _IOProxyAdapter implements HttpClientAdapter {
  final bool enableProxy;

  _IOProxyAdapter({this.enableProxy = true});

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final proxy = enableProxy ? await getProxy() : null;
    final adapter = IOHttpClientAdapter(
      createHttpClient: () => createIOHttpClient(proxy: proxy),
    );
    return adapter.fetch(options, requestStream, cancelFuture);
  }
}
