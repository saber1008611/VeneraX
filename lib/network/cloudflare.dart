import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart' hide Cookie;
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/consts.dart';
import 'package:venera/foundation/log.dart';
import 'package:venera/pages/webview.dart';
import 'package:venera/utils/io.dart';

import 'bakamh.dart';
import 'cookie_jar.dart';

class CloudflareException implements DioException {
  final String url;

  final Map<String, String> headers;

  CloudflareException(this.url, [this.headers = const {}]);

  @override
  String toString() {
    return "CloudflareException: $url";
  }

  static CloudflareException? fromString(String message) {
    var match = RegExp(r"CloudflareException: (.+)").firstMatch(message);
    if (match == null) return null;
    var url = match.group(1)!;
    return CloudflareException(url, _cloudflareRequestHeaders[url] ?? const {});
  }

  @override
  DioException copyWith({
    RequestOptions? requestOptions,
    Response<dynamic>? response,
    DioExceptionType? type,
    Object? error,
    StackTrace? stackTrace,
    String? message,
  }) {
    return this;
  }

  @override
  Object? get error => this;

  @override
  String? get message => toString();

  @override
  RequestOptions get requestOptions => RequestOptions();

  @override
  Response? get response => null;

  @override
  StackTrace get stackTrace => StackTrace.empty;

  @override
  DioExceptionType get type => DioExceptionType.badResponse;

  @override
  DioExceptionReadableStringBuilder? stringBuilder;
}

class CloudflareInterceptor extends Interceptor {
  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    var cookieHeader = _readHeaderIgnoreCase(options.headers, 'cookie');
    if (_containsCloudflareCookie(
          _parseCookieHeader(cookieHeader ?? '').keys,
        ) ||
        _isCloudflareVerifiedHost(options.uri.host)) {
      _applyBrowserHeaders(options);
    }
    handler.next(options);
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) async {
    if (err.response?.statusCode == 403) {
      handler.next(_check(err.response!) ?? err);
    } else {
      handler.next(err);
    }
  }

  @override
  void onResponse(Response response, ResponseInterceptorHandler handler) {
    if (response.statusCode == 403) {
      var err = _check(response);
      if (err != null) {
        handler.reject(err);
        return;
      }
    }
    handler.next(response);
  }

  CloudflareException? _check(Response response) {
    if (response.headers['cf-mitigated']?.firstOrNull == "challenge") {
      var uri = response.requestOptions.uri;
      var url = uri.toString();
      _cloudflareRequestHeaders[url] = _headersForBrowser(
        response.requestOptions.headers,
      );
      SingleInstanceCookieJar.instance?.deleteByName(uri, 'cf_clearance');
      _unmarkCloudflareVerifiedHost(uri.host);
      return CloudflareException(url, _cloudflareRequestHeaders[url]!);
    }
    return null;
  }
}

const _cloudflareVerifiedHostsKey = 'cloudflareVerifiedHosts';

final _cloudflareRequestHeaders = <String, Map<String, String>>{};

bool _isCloudflareCookieName(String cookieName) {
  var name = cookieName.trim().toLowerCase();
  // Only cf_clearance is the actual clearance cookie. __cf_bm / _cfuvid can
  // already be present while the JS challenge is still running, and treating
  // them as success closes the webview before clearance is issued.
  return name == 'cf_clearance';
}

bool _containsCloudflareCookie(Iterable<String> cookieNames) {
  return cookieNames.any(_isCloudflareCookieName);
}

Map<String, String> _parseCookieHeader(String cookieHeader) {
  var cookies = <String, String>{};
  if (cookieHeader.trim().isEmpty) {
    return cookies;
  }
  for (var segment in cookieHeader.split(';')) {
    var part = segment.trim();
    if (part.isEmpty) {
      continue;
    }
    var idx = part.indexOf('=');
    if (idx <= 0) {
      continue;
    }
    var name = part.substring(0, idx).trim();
    var value = part.substring(idx + 1).trim();
    if (name.isNotEmpty) {
      cookies[name] = value;
    }
  }
  return cookies;
}

String? _readHeaderIgnoreCase(Map<String, dynamic> headers, String name) {
  for (var entry in headers.entries) {
    if (entry.key.toLowerCase() == name.toLowerCase()) {
      return entry.value?.toString();
    }
  }
  return null;
}

Map<String, String> _headersForBrowser(Map<String, dynamic> headers) {
  const skippedHeaders = {
    'accept-encoding',
    'connection',
    'content-length',
    'cookie',
    'host',
  };
  var result = <String, String>{};
  headers.forEach((key, value) {
    var normalizedKey = key.toLowerCase();
    if (value == null || skippedHeaders.contains(normalizedKey)) {
      return;
    }
    var normalizedValue = value.toString().trim();
    if (normalizedValue.isNotEmpty) {
      result[key] = normalizedValue;
    }
  });
  return result;
}

bool _headersNeedInAppWebview(Map<String, String> headers) {
  const browserControlledHeaders = {
    'accept',
    'accept-language',
    'upgrade-insecure-requests',
    'user-agent',
  };
  return headers.keys.any(
    (key) => !browserControlledHeaders.contains(key.toLowerCase()),
  );
}

bool _isCloudflareChallengePage(String head, String body) {
  var content = "$head\n$body".toLowerCase();
  return content.contains('#challenge-success-text') ||
      content.contains("#challenge-error-text") ||
      content.contains("#challenge-form") ||
      content.contains("window._cf_chl_opt") ||
      content.contains("__cf_chl_opt") ||
      content.contains("cf-browser-verification") ||
      content.contains("cf-challenge-running") ||
      content.contains("cf-challenge") ||
      content.contains("cf_captcha_kind") ||
      content.contains("cf_chl_") ||
      content.contains("verify you are human") ||
      content.contains("checking your browser before accessing") ||
      content.contains("checking if the site connection is secure") ||
      content.contains("please wait while we verify") ||
      content.contains("<title>just a moment") ||
      content.contains("just a moment...");
}

String _normalizeDesktopWebviewValue(String? raw, String fallback) {
  if (raw == null || raw.isEmpty) {
    return fallback;
  }
  var value = raw.trim();
  try {
    var decoded = jsonDecode(value);
    if (decoded is String) {
      value = decoded;
    } else if (decoded != null) {
      value = decoded.toString();
    }
  } catch (_) {
    if ((value.startsWith('"') && value.endsWith('"')) ||
        (value.startsWith("'") && value.endsWith("'"))) {
      value = value.substring(1, value.length - 1);
    }
  }
  value = value.trim();
  if (value.isEmpty) {
    return fallback;
  }
  return value;
}

bool _sameSiteHost(String a, String b) {
  var left = a.toLowerCase();
  var right = b.toLowerCase();
  String site(String host) {
    var parts = host.split('.');
    if (parts.length <= 2) {
      return host;
    }
    return parts.sublist(parts.length - 2).join('.');
  }

  return left == right ||
      left.endsWith('.$right') ||
      right.endsWith('.$left') ||
      site(left) == site(right);
}

void _applyBrowserHeaders(RequestOptions options) {
  final ua = options.uri.host == Uri.parse(BakaSession.origin).host
      ? appdata.implicitData['bakaUserAgent'] : null;
  _setHeader(options, 'User-Agent', ua ?? appdata.implicitData['ua'] ?? webUA);
  _putHeaderIfAbsent(
    options,
    'Accept',
    'text/html,application/xhtml+xml,application/xml;q=0.9,'
        'image/avif,image/webp,image/apng,*/*;q=0.8',
  );
  _putHeaderIfAbsent(options, 'Accept-Language', 'zh-CN,zh;q=0.9,en;q=0.8');
  if (options.method.toUpperCase() == 'GET') {
    _putHeaderIfAbsent(options, 'Upgrade-Insecure-Requests', '1');
  }
}

void _setHeader(RequestOptions options, String name, Object value) {
  var keys = options.headers.keys
      .where((key) => key.toLowerCase() == name.toLowerCase())
      .toList();
  for (var key in keys) {
    options.headers.remove(key);
  }
  options.headers[name] = value;
}

void _putHeaderIfAbsent(RequestOptions options, String name, Object value) {
  var exists = options.headers.keys.any(
    (key) => key.toLowerCase() == name.toLowerCase(),
  );
  if (!exists) {
    options.headers[name] = value;
  }
}

bool _isCloudflareVerifiedHost(String host) {
  var data = appdata.implicitData[_cloudflareVerifiedHostsKey];
  return data is List && data.contains(host);
}

void _markCloudflareVerifiedHost(String host) {
  var data = appdata.implicitData[_cloudflareVerifiedHostsKey];
  var hosts = data is List ? data.whereType<String>().toSet() : <String>{};
  if (hosts.add(host)) {
    appdata.implicitData[_cloudflareVerifiedHostsKey] = hosts.toList();
    appdata.writeImplicitData();
  }
}

void _unmarkCloudflareVerifiedHost(String host) {
  var data = appdata.implicitData[_cloudflareVerifiedHostsKey];
  if (data is! List) {
    return;
  }
  var hosts = data.whereType<String>().toSet();
  if (hosts.remove(host)) {
    appdata.implicitData[_cloudflareVerifiedHostsKey] = hosts.toList();
    appdata.writeImplicitData();
  }
}

String _cloudflareProfilePath(Uri uri) {
  var host = uri.host.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');
  return "${App.dataPath}\\cloudflare_webview\\$host";
}

void _resetCloudflareProfile(Uri uri) {
  if (!App.isWindows) {
    return;
  }
  try {
    var dir = Directory(_cloudflareProfilePath(uri));
    if (dir.existsSync()) {
      dir.deleteSync(recursive: true);
    }
  } catch (e) {
    Log.warning(
      "Cloudflare",
      "Failed to reset Cloudflare webview profile (${e.runtimeType})",
    );
  }
}

void passCloudflare(CloudflareException e, void Function() onFinished) async {
  var url = e.url;
  var uri = Uri.parse(url);
  var requestHeaders = e.headers;
  var completed = false;
  var verificationSucceeded = false;
  Timer? pollTimer;
  SingleInstanceCookieJar.instance?.deleteByName(uri, 'cf_clearance');
  _resetCloudflareProfile(uri);

  void finish() {
    if (completed) {
      return;
    }
    completed = true;
    pollTimer?.cancel();
    pollTimer = null;
    if (verificationSucceeded) {
      _cloudflareRequestHeaders.remove(url);
      onFinished();
    }
  }

  bool saveCookies(Uri targetUri, Map<String, String> cookies) {
    if (cookies.isEmpty) {
      Log.info("Cloudflare", "Saved 0 cookies, cloudflareCookie=false");
      return false;
    }
    var domain = targetUri.host;
    var splits = domain.split('.');
    if (splits.length > 1) {
      domain = ".${splits[splits.length - 2]}.${splits[splits.length - 1]}";
    }
    var hasCloudflareCookie = cookies.entries.any(
      (entry) => entry.value.isNotEmpty && _isCloudflareCookieName(entry.key),
    );
    Log.info(
      "Cloudflare",
      "saveCookies host=${targetUri.host} count=${cookies.length} "
          "jarNull=${SingleInstanceCookieJar.instance == null}",
    );
    if (!hasCloudflareCookie) return false;
    SingleInstanceCookieJar.instance?.deleteByName(targetUri, 'cf_clearance');
    SingleInstanceCookieJar.instance?.saveFromResponse(
      targetUri,
      List<Cookie>.generate(cookies.length, (index) {
        var cookie = Cookie(
          cookies.keys.elementAt(index),
          cookies.values.elementAt(index),
        );
        cookie.domain = domain;
        return cookie;
      }),
    );
    Log.info(
      "Cloudflare",
      "Saved ${cookies.length} cookies, "
          "cloudflareCookie=$hasCloudflareCookie",
    );
    if (hasCloudflareCookie) {
      _markCloudflareVerifiedHost(targetUri.host);
    }
    return hasCloudflareCookie;
  }

  // Desktop WebView can read cookies more reliably, but it cannot replay
  // request headers like Referer that some image/CDN challenges require.
  var useDesktopWebview = false;
  if (App.isDesktop && !_headersNeedInAppWebview(requestHeaders)) {
    try {
      useDesktopWebview = await DesktopWebview.isAvailable();
    } catch (e) {
      Log.warning(
        "Cloudflare",
        "Desktop webview is unavailable, fallback to AppWebview (${e.runtimeType})",
      );
    }
  }

  if (useDesktopWebview) {
    var desktopPolling = false;
    var webview = DesktopWebview(
      initialUrl: url,
      userDataFolderWindows: _cloudflareProfilePath(uri),
      onTitleChange: (title, controller) async {
        if (completed) {
          return;
        }
        var currentUrl = _normalizeDesktopWebviewValue(
          await controller.evaluateJavascript("location.href"),
          url,
        );
        var currentUri = Uri.tryParse(currentUrl) ?? uri;
        if (!_sameSiteHost(currentUri.host, uri.host)) return;
        var head = _normalizeDesktopWebviewValue(
          await controller.evaluateJavascript(
            "(document.head && document.head.innerHTML) || ''",
          ),
          '',
        );
        var body = _normalizeDesktopWebviewValue(
          await controller.evaluateJavascript(
            "(document.body && document.body.innerHTML) || ''",
          ),
          '',
        );
        Log.info("Cloudflare", "Checking browser challenge markers");
        var isChallenging = _isCloudflareChallengePage(head, body);
        if (!isChallenging) {
          Log.info("Cloudflare", "No Cloudflare challenge markers found");
          var ua = controller.userAgent;
          if (ua != null) {
            appdata.implicitData['ua'] = ua;
            appdata.writeImplicitData();
          }
          var html = _normalizeDesktopWebviewValue(
            await controller.evaluateJavascript(
              "(document.documentElement && document.documentElement.outerHTML) || ''",
            ),
            '',
          );
          // Ordinary browser HTML alone is not proof of server clearance.
          final hasOrdinaryHtml =
              _sameSiteHost(currentUri.host, uri.host) &&
              html.trim().isNotEmpty &&
              !_isCloudflareChallengePage('', html);
          var cookiesMap = await controller.getCookies(currentUrl);
          try {
            var rawCookie = await controller.evaluateJavascript(
              "document.cookie",
            );
            cookiesMap.addAll(
              _parseCookieHeader(_normalizeDesktopWebviewValue(rawCookie, '')),
            );
          } catch (e) {
            Log.warning(
              "Cloudflare",
              "Read browser cookie failed (${e.runtimeType})",
            );
          }
          if (completed) return;
          var hasCloudflareCookie = saveCookies(currentUri, cookiesMap);
          if (hasCloudflareCookie) {
            _markCloudflareVerifiedHost(uri.host);
            _markCloudflareVerifiedHost(currentUri.host);
            verificationSucceeded = true;
            controller.close();
            finish();
          } else if (hasOrdinaryHtml && !desktopPolling) {
            // The page HTML can already be the real site while Cloudflare's
            // background JS challenge is still running. The cf_clearance
            // cookie is written a few seconds later; closing the webview at
            // this point loses it and every subsequent request fails with 403.
            desktopPolling = true;
            var attempts = 0;
            Log.info("Cloudflare", "Waiting for Cloudflare cookie");
            pollTimer = Timer.periodic(const Duration(seconds: 1), (
              timer,
            ) async {
              if (completed) {
                timer.cancel();
                return;
              }
              attempts++;
              try {
                final latestUri = Uri.tryParse(
                  _normalizeDesktopWebviewValue(
                    await controller.evaluateJavascript('location.href'),
                    '',
                  ),
                );
                if (completed ||
                    latestUri == null ||
                    !_sameSiteHost(latestUri.host, uri.host)) {
                  timer.cancel();
                  desktopPolling = false;
                  return;
                }
                var cookiesMap = await controller.getCookies(currentUrl);
                try {
                  var rawCookie = await controller.evaluateJavascript(
                    "document.cookie",
                  );
                  cookiesMap.addAll(
                    _parseCookieHeader(
                      _normalizeDesktopWebviewValue(rawCookie, ''),
                    ),
                  );
                } catch (e) {
                  Log.warning(
                    "Cloudflare",
                    "Read browser cookie failed (${e.runtimeType})",
                  );
                }
                if (completed) return;
                var hasCloudflareCookie = saveCookies(currentUri, cookiesMap);
                if (hasCloudflareCookie) {
                  timer.cancel();
                  _markCloudflareVerifiedHost(uri.host);
                  _markCloudflareVerifiedHost(currentUri.host);
                  verificationSucceeded = true;
                  controller.close();
                  finish();
                } else if (attempts >= 20) {
                  timer.cancel();
                  desktopPolling = false;
                  Log.info(
                    "Cloudflare",
                    "Clearance not confirmed; no automatic retry",
                  );
                }
              } catch (e) {
                Log.warning(
                  "Cloudflare",
                  "Polling Cloudflare cookie failed (${e.runtimeType})",
                );
              }
            });
          } else {
            Log.info("Cloudflare", "Waiting for Cloudflare cookie or HTML");
          }
        }
      },
      onClose: finish,
    );
    webview.open();
  } else {
    bool success = false;
    var mobilePolling = false;
    void check(InAppWebViewController controller) async {
      if (success || completed) {
        return;
      }
      var head =
          (await controller.evaluateJavascript(
            source: "document.head.innerHTML",
          ))?.toString() ??
          "";
      var body =
          (await controller.evaluateJavascript(
            source: "document.body.innerHTML",
          ))?.toString() ??
          "";
      Log.info("Cloudflare", "Checking browser challenge markers");
      var isChallenging = _isCloudflareChallengePage(head, body);
      if (!isChallenging) {
        Log.info("Cloudflare", "No Cloudflare challenge markers found");
        var ua = await controller.getUA();
        if (ua != null) {
          appdata.implicitData['ua'] = ua;
          appdata.writeImplicitData();
        }
        var currentUrl = (await controller.getUrl())?.toString() ?? url;
        var currentUri = Uri.tryParse(currentUrl) ?? uri;
        if (completed || !_sameSiteHost(currentUri.host, uri.host)) return;
        var htmlText =
            (await controller.evaluateJavascript(
              source:
                  "(document.documentElement && document.documentElement.outerHTML) || ''",
            ))?.toString() ??
            '';
        final hasOrdinaryHtml =
            _sameSiteHost(currentUri.host, uri.host) &&
            htmlText.trim().isNotEmpty &&
            !_isCloudflareChallengePage('', htmlText);
        var cookies = <Cookie>[];
        for (var cookieUrl in {url, currentUrl}) {
          cookies.addAll(
            cookiesFromPlatformCookies(
              await controller.getCookies(cookieUrl),
              fallbackDomain: currentUri.host,
            ),
          );
        }
        try {
          var rawCookie = await controller.evaluateJavascript(
            source: "document.cookie",
          );
          var jsCookies = _parseCookieHeader(rawCookie?.toString() ?? '');
          cookies.addAll(
            jsCookies.entries.map((e) {
              var cookie = Cookie(e.key, e.value);
              cookie.domain = currentUri.host;
              return cookie;
            }),
          );
        } catch (e) {
          Log.warning(
            "Cloudflare",
            "Read browser cookie failed (${e.runtimeType})",
          );
        }
        if (completed) return;
        var hasCloudflareCookie = cookies.any(
          (cookie) =>
              cookie.value.isNotEmpty && _isCloudflareCookieName(cookie.name),
        );
        Log.info(
          "Cloudflare",
          "mobile check count=${cookies.length} "
              "jarNull=${SingleInstanceCookieJar.instance == null}",
        );
        if (hasCloudflareCookie) {
          SingleInstanceCookieJar.instance?.deleteByName(
            currentUri,
            'cf_clearance',
          );
          SingleInstanceCookieJar.instance?.saveFromResponse(
            currentUri,
            cookies,
          );
        }
        Log.info(
          "Cloudflare",
          "Saved ${cookies.length} cookies, "
              "cloudflareCookie=$hasCloudflareCookie",
        );
        if (hasCloudflareCookie) {
          _markCloudflareVerifiedHost(uri.host);
          _markCloudflareVerifiedHost(currentUri.host);
          success = true;
          verificationSucceeded = true;
          App.rootPop();
        } else if (hasOrdinaryHtml && !mobilePolling) {
          mobilePolling = true;
          var attempts = 0;
          Log.info("Cloudflare", "Waiting for Cloudflare cookie");
          pollTimer = Timer.periodic(const Duration(seconds: 1), (timer) async {
            if (success || completed) {
              timer.cancel();
              return;
            }
            attempts++;
            try {
              var cookies = <Cookie>[];
              var latestUrl = (await controller.getUrl())?.toString() ?? url;
              final latestUri = Uri.tryParse(latestUrl);
              if (completed ||
                  latestUri == null ||
                  !_sameSiteHost(latestUri.host, uri.host)) {
                timer.cancel();
                mobilePolling = false;
                return;
              }
              for (var cookieUrl in {url, currentUrl, latestUrl}) {
                cookies.addAll(
                  cookiesFromPlatformCookies(
                    await controller.getCookies(cookieUrl),
                    fallbackDomain: currentUri.host,
                  ),
                );
              }
              try {
                var rawCookie = await controller.evaluateJavascript(
                  source: "document.cookie",
                );
                var jsCookies = _parseCookieHeader(rawCookie?.toString() ?? '');
                cookies.addAll(
                  jsCookies.entries.map((e) {
                    var cookie = Cookie(e.key, e.value);
                    cookie.domain = currentUri.host;
                    return cookie;
                  }),
                );
              } catch (e) {
                Log.warning(
                  "Cloudflare",
                  "Read browser cookie failed (${e.runtimeType})",
                );
              }
              if (completed) return;
              var hasCloudflareCookie = cookies.any(
                (cookie) =>
                    cookie.value.isNotEmpty &&
                    _isCloudflareCookieName(cookie.name),
              );
              if (hasCloudflareCookie) {
                SingleInstanceCookieJar.instance?.deleteByName(
                  currentUri,
                  'cf_clearance',
                );
                SingleInstanceCookieJar.instance?.saveFromResponse(
                  currentUri,
                  cookies,
                );
              }
              Log.info(
                "Cloudflare",
                "Saved ${cookies.length} cookies, "
                    "cloudflareCookie=$hasCloudflareCookie",
              );
              if (hasCloudflareCookie) {
                timer.cancel();
                _markCloudflareVerifiedHost(uri.host);
                _markCloudflareVerifiedHost(currentUri.host);
                success = true;
                verificationSucceeded = true;
                App.rootPop();
              } else if (attempts >= 20) {
                timer.cancel();
                mobilePolling = false;
                Log.info(
                  "Cloudflare",
                  "Clearance not confirmed; no automatic retry",
                );
              }
            } catch (e) {
              Log.warning(
                "Cloudflare",
                "Polling Cloudflare cookie failed (${e.runtimeType})",
              );
            }
          });
        } else {
          Log.info("Cloudflare", "Waiting for Cloudflare cookie or HTML");
        }
      }
    }

    await App.rootContext.to(
      () => AppWebview(
        initialUrl: url,
        initialHeaders: requestHeaders.isEmpty ? null : requestHeaders,
        singlePage: true,
        onTitleChange: (title, controller) async {
          // Keep the webview open until page load stops; title changes can fire
          // before Cloudflare has flushed cookies to the platform store.
        },
        onLoadStop: (controller) async {
          check(controller);
        },
        onStarted: (controller) async {
          var ua = await controller.getUA();
          if (ua != null) {
            appdata.implicitData['ua'] = ua;
            appdata.writeImplicitData();
          }
          // Session cookies are persisted only after real clearance is observed.
        },
      ),
    );
    finish();
  }
}
