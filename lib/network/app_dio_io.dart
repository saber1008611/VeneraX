import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:rhttp/rhttp.dart' as rhttp;
// rhttp has no public loader override for platforms built from source.
// ignore: implementation_imports
import 'package:rhttp/src/rust/frb_generated.dart' show RustLib;
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/network/doh_resolver.dart';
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
HttpClient createIOHttpClient({
  String? proxy,
  Map<String, List<String>>? extraOverrides,
  String? clientCertificate,
  String? clientKey,
}) {
  final hasIdentity = clientCertificate != null && clientKey != null;
  final tlsContext = hasIdentity
      ? (SecurityContext(withTrustedRoots: true)
          ..useCertificateChainBytes(utf8.encode(clientCertificate))
          ..usePrivateKeyBytes(utf8.encode(clientKey)))
      : null;
  final HttpClient client;
  if (hasIdentity) {
    client = HttpClient(context: tlsContext);
  } else {
    client = HttpClient();
  }
  client.maxConnectionsPerHost = 12;
  client.idleTimeout = const Duration(seconds: 30);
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
          extraOverrides: extraOverrides,
        )
      : const <String, List<String>>{};
  if (overrides.isNotEmpty) {
    client.connectionFactory = (uri, proxyHost, proxyPort) =>
        _connectDioHttp(uri, overrides, ignoreBadCertificate, tlsContext);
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
  SecurityContext? tlsContext,
) async {
  final configured = overrides[uri.host];
  if (configured == null || configured.isEmpty) {
    final task = await Socket.startConnect(
      uri.host,
      uri.port,
    ).timeout(const Duration(seconds: 6));
    return _secureDioTask(uri, task, ignoreBadCertificate, tlsContext);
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
      return await _secureDioTask(uri, task, ignoreBadCertificate, tlsContext);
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
  SecurityContext? tlsContext,
) async {
  if (uri.scheme != 'https') return task;
  try {
    final raw = await task.socket.timeout(const Duration(seconds: 6));
    final socket = await SecureSocket.secure(
      raw,
      host: uri.host,
      context: tlsContext,
      onBadCertificate: ignoreBadCertificate ? (_) => true : null,
    ).timeout(const Duration(seconds: 8));
    return ConnectionTask.fromSocket(Future.value(socket), task.cancel);
  } catch (_) {
    task.cancel();
    rethrow;
  }
}

final Map<String, IOHttpClientAdapter> _sharedIOImageAdapters = {};

/// One connection-pooling `dart:io` adapter shared by image and JS requests
/// which explicitly opt in with `http_client: dart:io`.
///
/// The old path built an adapter and an HttpClient for every request, paying a
/// fresh DNS/TCP/TLS setup each time. Keep the pool key tied to the settings
/// that shape the sockets so switching proxy/DNS never reuses stale routing.
IOHttpClientAdapter sharedIOImageAdapter({
  String? proxy,
  Map<String, List<String>>? extraOverrides,
  String? clientCertificate,
  String? clientKey,
}) => sharedIOHttpAdapter(
  proxy: proxy,
  extraOverrides: extraOverrides,
  clientCertificate: clientCertificate,
  clientKey: clientKey,
);

IOHttpClientAdapter sharedIOHttpAdapter({
  String? proxy,
  Map<String, List<String>>? extraOverrides,
  String? clientCertificate,
  String? clientKey,
}) {
  final enabled = appdata.settings['enableDnsOverrides'] == true;
  final effectiveOverrides = proxy == null
      ? resolveDnsOverrides(
          proxy: proxy,
          enabled: enabled,
          config: appdata.settings['dnsOverrides'],
          extraOverrides: extraOverrides,
        )
      : const <String, List<String>>{};
  final identityFingerprint = clientCertificate == null || clientKey == null
      ? null
      : crypto.sha256
            .convert(utf8.encode('$clientCertificate\n$clientKey'))
            .toString();
  final key = jsonEncode([
    proxy,
    effectiveOverrides,
    appdata.settings['ignoreBadCertificate'] == true,
    identityFingerprint,
  ]);
  return _sharedIOImageAdapters.putIfAbsent(
    key,
    () => IOHttpClientAdapter(
      createHttpClient: () => createIOHttpClient(
        proxy: proxy,
        extraOverrides: extraOverrides,
        clientCertificate: clientCertificate,
        clientKey: clientKey,
      ),
    ),
  );
}

/// Source-declared static DNS fallbacks and optional DoH host lists.
///
/// Lower priority than explicit user DNS overrides, and never applied when a
/// proxy is active.
class SourceDnsRegistry {
  SourceDnsRegistry._();

  static final Map<String, Map<String, List<String>>> _overrides = {};
  static final Map<String, Set<String>> _dohHosts = {};

  static void register(String sourceKey, Map<String, List<String>> overrides) {
    final normalized = <String, List<String>>{};
    overrides.forEach((host, addrs) {
      final h = host.trim().toLowerCase();
      final valid = addrs
          .map((a) => a.trim())
          .where(DohResolver.isUsablePublicIpv4)
          .toList();
      if (h.isNotEmpty && valid.isNotEmpty) {
        normalized[h] = valid;
      }
    });
    if (normalized.isEmpty) {
      _overrides.remove(sourceKey);
    } else {
      _overrides[sourceKey] = normalized;
    }
  }

  static void registerDohHosts(String sourceKey, Iterable<String> hosts) {
    final normalized = hosts
        .map((h) => h.trim().toLowerCase())
        .where((h) => h.isNotEmpty)
        .toSet();
    if (normalized.isEmpty) {
      _dohHosts.remove(sourceKey);
    } else {
      _dohHosts[sourceKey] = normalized;
    }
  }

  static void unregister(String sourceKey) {
    _overrides.remove(sourceKey);
    _dohHosts.remove(sourceKey);
  }

  static void clear() {
    _overrides.clear();
    _dohHosts.clear();
  }

  static Map<String, List<String>> get mergedOverrides {
    final result = <String, List<String>>{};
    for (final map in _overrides.values) {
      for (final entry in map.entries) {
        result[entry.key] = List<String>.of(entry.value);
      }
    }
    return result;
  }

  static bool shouldUseDoh(String host) {
    final normalized = host.trim().toLowerCase();
    for (final hosts in _dohHosts.values) {
      if (hosts.contains(normalized)) return true;
    }
    return false;
  }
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
/// Priority (lowest -> highest) on direct connections:
/// 1. [builtInDnsOverrides]
/// 2. [SourceDnsRegistry.mergedOverrides]
/// 3. [extraOverrides] (per-request `extra['dnsFallback']` or DoH lookup)
/// 4. Explicit user overrides in settings
///
/// When [proxy] is non-null, only explicit user overrides are returned.
Map<String, List<String>> resolveDnsOverrides({
  required String? proxy,
  required bool enabled,
  required Object? config,
  Map<String, List<String>>? extraOverrides,
}) {
  final result = <String, List<String>>{};
  if (proxy == null) {
    for (final entry in builtInDnsOverrides.entries) {
      result[entry.key] = List<String>.of(entry.value);
    }
    result.addAll(SourceDnsRegistry.mergedOverrides);
    if (extraOverrides != null) {
      extraOverrides.forEach((host, addrs) {
        final h = host.trim().toLowerCase();
        final valid = addrs
            .map((a) => a.trim())
            .where(DohResolver.isUsablePublicIpv4)
            .toList();
        if (h.isNotEmpty && valid.isNotEmpty) {
          result[h] = valid;
        }
      });
    }
  }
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
      result[host.trim().toLowerCase()] = addresses;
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
  String? clientCertificate,
  String? clientKey,
  Duration? timeout,
  Map<String, List<String>>? extraDnsOverrides,
  rhttp.HttpVersionPref httpVersionPref = rhttp.HttpVersionPref.all,
}) {
  final hasIdentity = clientCertificate != null && clientKey != null;
  return rhttp.ClientSettings(
    proxySettings: proxy == null
        ? const rhttp.ProxySettings.noProxy()
        : rhttp.ProxySettings.proxy(proxy),
    redirectSettings: const rhttp.RedirectSettings.limited(5),
    httpVersionPref: httpVersionPref,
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
        extraOverrides: extraDnsOverrides,
      ),
    ),
    tlsSettings: rhttp.TlsSettings(
      sni: sni,
      verifyCertificates: verifyCertificates,
      clientCertificate: hasIdentity
          ? rhttp.ClientCertificate(
              certificate: clientCertificate,
              privateKey: clientKey,
            )
          : null,
    ),
  );
}

/// Shared policy for source requests, thumbnails and reader images.
Future<Map<String, List<String>>?> resolveRequestDns(
  String? requestHost,
  String? proxy,
  Map extra,
) async {
  if (proxy != null) return null;
  final host = requestHost?.toLowerCase() ?? '';
  final raw = extra['dnsFallback'];
  final explicit = raw is Map
      ? buildRhttpDnsOverrides(enabled: true, config: raw)
      : <String, List<String>>{};
  final valid = <String, List<String>>{};
  for (final entry in explicit.entries) {
    final ips = entry.value.where(DohResolver.isUsablePublicIpv4).toList();
    if (ips.isNotEmpty) valid[entry.key.toLowerCase()] = ips;
  }
  if (host.isNotEmpty &&
      !valid.containsKey(host) &&
      (extra['dohFallback'] == true || SourceDnsRegistry.shouldUseDoh(host))) {
    final user = buildRhttpDnsOverrides(
      enabled: appdata.settings['enableDnsOverrides'] == true,
      config: appdata.settings['dnsOverrides'],
    );
    if (!user.containsKey(host)) {
      final addresses = await DohResolver.resolve(host);
      if (addresses.isNotEmpty) valid[host] = addresses;
    }
  }
  return valid.isEmpty ? null : valid;
}

class RHttpAdapter implements HttpClientAdapter {
  RHttpAdapter({this.enableProxy = true, this.timeout});

  final bool enableProxy;

  /// Optional overall request timeout. Null (the default for the app-wide
  /// adapter) leaves requests bounded only by the connect timeout, preserving
  /// the existing behavior for long streaming image reads.
  final Duration? timeout;

  Future<rhttp.ClientSettings> get settings async =>
      (await _resolveClient(httpVersionPref: rhttp.HttpVersionPref.all)).$1;

  static Object _poolKey({
    required String? proxy,
    required bool sni,
    required bool verify,
    required String? identity,
    required Map<String, List<String>> overrides,
    required Duration? timeout,
    required rhttp.HttpVersionPref httpVersionPref,
  }) => (
    proxy,
    sni,
    verify,
    identity,
    jsonEncode(overrides),
    timeout?.inMilliseconds,
    httpVersionPref,
  );

  static String? _identityFingerprint(String? certificate, String? key) {
    if (certificate == null || key == null) return null;
    return crypto.sha256.convert(utf8.encode('$certificate\n$key')).toString();
  }

  Future<(rhttp.ClientSettings, Object, String?)> _resolveClient({
    required rhttp.HttpVersionPref httpVersionPref,
    Map<String, List<String>>? extraDnsOverrides,
    String? clientCertificate,
    String? clientKey,
  }) async {
    final proxy = enableProxy ? await getProxy() : null;
    final sni = appdata.settings['sni'] != false;
    final verify = appdata.settings['ignoreBadCertificate'] != true;
    final dns = appdata.settings['dnsOverrides'];
    final enabled = appdata.settings['enableDnsOverrides'] == true;
    final effectiveOverrides = resolveDnsOverrides(
      proxy: proxy,
      enabled: enabled,
      config: dns,
      extraOverrides: extraDnsOverrides,
    );
    final key = _poolKey(
      proxy: proxy,
      sni: sni,
      verify: verify,
      identity: _identityFingerprint(clientCertificate, clientKey),
      overrides: effectiveOverrides,
      timeout: timeout,
      httpVersionPref: httpVersionPref,
    );
    final clientSettings = buildRhttpClientSettings(
      proxy: proxy,
      enableDnsOverrides: enabled,
      dnsOverrides: dns,
      sni: sni,
      verifyCertificates: verify,
      clientCertificate: clientCertificate,
      clientKey: clientKey,
      timeout: timeout,
      extraDnsOverrides: extraDnsOverrides,
      httpVersionPref: httpVersionPref,
    );
    return (clientSettings, key, proxy);
  }

  @override
  void close({bool force = false}) {
    // Shared clients in RhttpClientPool are reclaimed on idle timeout so
    // closing one AppDio instance never disrupts concurrent requests.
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
    final httpVersionPref = overridesHost
        ? rhttp.HttpVersionPref.http1_1
        : rhttp.HttpVersionPref.all;

    final proxy = enableProxy ? await getProxy() : null;
    final effectiveExtraDns = await resolveRequestDns(
      options.uri.host,
      proxy,
      options.extra,
    );
    final rawCertificate = options.extra['clientCertificate'];
    final rawKey = options.extra['clientKey'];
    final clientCertificate =
        rawCertificate is String && rawCertificate.trim().isNotEmpty
        ? rawCertificate
        : null;
    final clientKey = rawKey is String && rawKey.trim().isNotEmpty
        ? rawKey
        : null;
    if ((clientCertificate == null) != (clientKey == null)) {
      throw ArgumentError(
        'clientCertificate and clientKey must be supplied together',
      );
    }
    final identity = _identityFingerprint(clientCertificate, clientKey);

    final (configured, poolKey, _) = await _resolveClient(
      httpVersionPref: httpVersionPref,
      extraDnsOverrides: effectiveExtraDns,
      clientCertificate: clientCertificate,
      clientKey: clientKey,
    );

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

    final isIdempotent =
        const {"GET", "HEAD"}.contains(options.method.toUpperCase()) &&
        requestStream == null;
    final fallbackDisabled = options.extra['disableHttp3Fallback'] == true;
    final preferHttp3 =
        !fallbackDisabled &&
        !overridesHost &&
        isIdempotent &&
        options.uri.scheme == 'https' &&
        options.data == null &&
        proxy == null &&
        options.extra['preferHttp3'] == true;

    rhttp.HttpResponse? res;
    if (preferHttp3) {
      final h3Key = _poolKey(
        proxy: proxy,
        sni: configured.tlsSettings?.sni ?? true,
        verify: configured.tlsSettings?.verifyCertificates ?? true,
        identity: identity,
        overrides: resolveDnsOverrides(
          proxy: proxy,
          enabled: appdata.settings['enableDnsOverrides'] == true,
          config: appdata.settings['dnsOverrides'],
          extraOverrides: effectiveExtraDns,
        ),
        timeout: timeout,
        httpVersionPref: rhttp.HttpVersionPref.http3,
      );
      final h3Settings = configured.copyWith(
        httpVersionPref: rhttp.HttpVersionPref.http3,
      );
      final h3Token = rhttp.CancelToken();
      if (cancelled) h3Token.cancel();
      final h3Timeout = imageHttp3HeaderTimeout(options, configured);
      try {
        final client = await RhttpClientPool.acquire(h3Settings, key: h3Key);
        res = await _requestWith(client, options, null, h3Token).timeout(
          h3Timeout,
          onTimeout: () {
            h3Token.cancel();
            throw DioException.connectionTimeout(
              requestOptions: options,
              timeout: h3Timeout,
            );
          },
        );
        RhttpClientPool.touch(h3Key);
      } catch (_) {
        RhttpClientPool.discard(h3Key);
        if (cancelled) rethrow;
        // Fall through to normal TCP/H2 pooled request below.
      }
    }

    if (res == null) {
      try {
        if (fallbackDisabled) {
          res = await _requestPooled(
            options,
            requestStream,
            cancelToken,
            configured,
            poolKey,
            retryOnDeadConnection: isIdempotent && !cancelled,
          );
        } else {
          try {
            res = await _requestPooled(
              options,
              requestStream,
              cancelToken,
              configured,
              poolKey,
              retryOnDeadConnection: isIdempotent && !cancelled,
            );
          } catch (originalError) {
            final eligible =
                !cancelled &&
                isIdempotent &&
                options.uri.scheme == 'https' &&
                options.data == null &&
                configured.httpVersionPref == rhttp.HttpVersionPref.all &&
                configured.proxySettings ==
                    const rhttp.ProxySettings.noProxy() &&
                shouldFallbackToHttp3(originalError);
            if (!eligible) rethrow;
            final fallbackToken = rhttp.CancelToken();
            if (cancelled) fallbackToken.cancel();
            final h3Timeout = imageHttp3HeaderTimeout(options, configured);
            final http3Settings = configured.copyWith(
              httpVersionPref: rhttp.HttpVersionPref.http3,
            );
            final h3Key = _poolKey(
              proxy: proxy,
              sni: configured.tlsSettings?.sni ?? true,
              verify: configured.tlsSettings?.verifyCertificates ?? true,
              identity: identity,
              overrides: resolveDnsOverrides(
                proxy: proxy,
                enabled: appdata.settings['enableDnsOverrides'] == true,
                config: appdata.settings['dnsOverrides'],
                extraOverrides: effectiveExtraDns,
              ),
              timeout: timeout,
              httpVersionPref: rhttp.HttpVersionPref.http3,
            );
            Object? fallbackError;
            for (var attempt = 0; attempt < imageHttp3Attempts; attempt++) {
              if (cancelled) break;
              final token = attempt == 0 ? fallbackToken : rhttp.CancelToken();
              try {
                final client = await Http3ClientPool.acquire(
                  http3Settings,
                  key: h3Key,
                );
                res = await _requestWith(client, options, null, token).timeout(
                  h3Timeout,
                  onTimeout: () {
                    token.cancel();
                    throw DioException.connectionTimeout(
                      requestOptions: options,
                      timeout: h3Timeout,
                    );
                  },
                );
                Http3ClientPool.touch(h3Key);
                fallbackError = null;
                break;
              } catch (error) {
                fallbackError = error;
                Http3ClientPool.discard(h3Key);
                if (cancelled) break;
                await Future.delayed(
                  Duration(milliseconds: 150 * (attempt + 1)),
                );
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

  Future<rhttp.HttpResponse> _requestPooled(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    rhttp.CancelToken? cancelToken,
    rhttp.ClientSettings settings,
    Object poolKey, {
    required bool retryOnDeadConnection,
  }) async {
    try {
      final client = await RhttpClientPool.acquire(settings, key: poolKey);
      final response = await _requestWith(
        client,
        options,
        requestStream,
        cancelToken,
      );
      RhttpClientPool.touch(poolKey);
      return response;
    } on rhttp.RhttpConnectionException {
      RhttpClientPool.discard(poolKey);
      if (!retryOnDeadConnection) rethrow;
      final freshClient = await RhttpClientPool.acquire(settings, key: poolKey);
      final response = await _requestWith(
        freshClient,
        options,
        requestStream,
        cancelToken,
      );
      RhttpClientPool.touch(poolKey);
      return response;
    }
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
