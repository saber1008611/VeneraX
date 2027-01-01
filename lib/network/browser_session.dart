import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_inappwebview/flutter_inappwebview.dart' hide Cookie;
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/pages/webview.dart';

import 'cookie_jar.dart';

/// Generic browser-backed session and headless document extractor for sources
/// whose sites check browser fingerprints on every GET or manage auth solely
/// via WebView cookies.
class BrowserSession {
  BrowserSession._();

  static const _uaMapKey = 'browserUaByHost';
  static const _legacyBakaUaKey = 'bakaUserAgent';
  static const _maxCovers = 64;

  /// Accepts only canonical `https://host/` origins (no userInfo, non-443 port,
  /// query, fragment, or path).
  static Uri? normalizeOrigin(String url) {
    final u = Uri.tryParse(url.trim());
    if (u == null ||
        u.scheme != 'https' ||
        u.host.isEmpty ||
        u.userInfo.isNotEmpty ||
        u.port != 443 ||
        u.hasQuery ||
        u.hasFragment ||
        u.path.replaceAll('/', '').isNotEmpty) {
      return null;
    }
    return Uri.parse('${u.origin}/');
  }

  /// Normalizes cookie expiry timestamps across Windows WebView2 (CDP seconds)
  /// and Android WebView (milliseconds).
  static DateTime? normalizeExpiry(int? value) {
    if (value == null || value <= 0) return null;
    return DateTime.fromMillisecondsSinceEpoch(
      value < 100000000000 ? value * 1000 : value,
    );
  }

  /// Strictly matches a prefix followed by at least one more character so a
  /// bare prefix like `wordpress_logged_in_` never counts as authenticated.
  static bool matchesAnyPrefix(String name, List<String> prefixes) {
    for (final prefix in prefixes) {
      if (prefix.isNotEmpty &&
          name.startsWith(prefix) &&
          name.length > prefix.length) {
        return true;
      }
    }
    return false;
  }

  static CookieManager get _browser =>
      CookieManager.instance(webViewEnvironment: AppWebview.webViewEnvironment);

  static String? userAgentForHost(String host) {
    final map = appdata.implicitData[_uaMapKey];
    if (map is Map) {
      final ua = map[host];
      if (ua is String && ua.isNotEmpty) return ua;
    }
    if (host == 'miwumiwu.cv') {
      final legacy = appdata.implicitData[_legacyBakaUaKey];
      if (legacy is String && legacy.isNotEmpty) return legacy;
    }
    return null;
  }

  static void _saveUserAgent(String host, String ua, {String? legacyUaKey}) {
    final existing = appdata.implicitData[_uaMapKey];
    final map = existing is Map
        ? Map<String, dynamic>.from(existing)
        : <String, dynamic>{};
    map[host] = ua;
    appdata.implicitData[_uaMapKey] = map;
    if (legacyUaKey != null && legacyUaKey.isNotEmpty) {
      appdata.implicitData[legacyUaKey] = ua;
    }
    appdata.writeImplicitData();
  }

  static Future<bool> syncCookies(
    InAppWebViewController view,
    Uri site, {
    required List<String> loginCookiePrefixes,
    List<String> syncCookieNames = const ['cf_clearance'],
    required bool requireLogin,
    bool syncUserAgent = true,
    String? legacyUaKey,
    required bool Function() active,
  }) async {
    final jar = SingleInstanceCookieJar.instance;
    final current = await view.getUrl();
    if (!active() ||
        jar == null ||
        current == null ||
        current.scheme != 'https' ||
        current.origin != site.origin) {
      return false;
    }
    final cookies = await _browser.getCookies(
      url: WebUri(site.toString()),
      webViewController: view,
    );
    final accepted = <Cookie>[];
    final exactNames = syncCookieNames.toSet();
    for (final c in cookies) {
      final isExact = exactNames.contains(c.name);
      final isLogin = matchesAnyPrefix(c.name, loginCookiePrefixes);
      if (!isExact && !(requireLogin && isLogin)) continue;
      final expires = normalizeExpiry(c.expiresDate);
      if (c.value == null ||
          c.value.toString().isEmpty ||
          (expires != null && !expires.isAfter(DateTime.now()))) {
        continue;
      }
      accepted.add(
        Cookie(c.name, c.value.toString())
          ..domain = site.host
          ..path = '/'
          ..secure = true
          ..httpOnly = true
          ..expires = expires,
      );
    }
    final satisfied = requireLogin
        ? accepted.any((c) => matchesAnyPrefix(c.name, loginCookiePrefixes))
        : accepted.any((c) => exactNames.contains(c.name));
    if (!satisfied) {
      return false;
    }
    final ua = syncUserAgent ? await view.getUA() : null;
    if (!active()) return false;
    for (final c in accepted) {
      jar.deleteByName(site, c.name);
    }
    jar.saveFromResponse(site, accepted);
    if (ua != null && ua.isNotEmpty) {
      _saveUserAgent(site.host, ua, legacyUaKey: legacyUaKey);
    }
    return true;
  }

  static Future<void> logout(
    Uri site, {
    required List<String> cookiePrefixes,
  }) async {
    final jar = SingleInstanceCookieJar.instance;
    for (final c in jar?.loadForRequest(site) ?? <Cookie>[]) {
      if (matchesAnyPrefix(c.name, cookiePrefixes)) {
        jar!.deleteByName(site, c.name);
      }
    }
    await AppWebview.prepareEnvironment();
    final url = WebUri(site.toString());
    final manager = _browser;
    for (final c in await manager.getCookies(url: url)) {
      if (matchesAnyPrefix(c.name, cookiePrefixes)) {
        await manager.deleteCookie(
          url: url,
          name: c.name,
          domain: c.domain,
          path: c.path ?? '/',
        );
      }
    }
  }

  static final _pending = <Uri, Future<String?>>{};
  static final _queues = <String, Future<void>>{};
  static final _covers = <String, Uint8List>{};

  static Uint8List? cover(String url) => _covers[url];

  static String _buildExtractor({
    required String origin,
    required List<String> selectors,
    String? emptySelector,
    String? waitImagesSelector,
    String? captureImagesSelector,
    String? captureUrlPrefix,
    required List<String> stripSelectors,
  }) {
    final config = jsonEncode({
      'origin': origin,
      'selectors': selectors,
      'emptySelector': emptySelector,
      'waitImagesSelector': waitImagesSelector,
      'captureImagesSelector': captureImagesSelector,
      'captureUrlPrefix': captureUrlPrefix,
      'stripSelectors': stripSelectors,
    });
    return '''
(() => {
  const cfg = $config;
  if (location.origin !== cfg.origin || document.readyState === 'loading') return null;
  const query = cfg.selectors.join(', ');
  const roots = query ? document.querySelectorAll(query) : [];
  const hasEmpty = cfg.emptySelector && document.body && document.body.matches(cfg.emptySelector);
  if (!roots.length && !hasEmpty) return null;
  if (document.readyState !== 'complete' && cfg.waitImagesSelector &&
      Array.from(document.querySelectorAll(cfg.waitImagesSelector)).some(img => !img.complete)) {
    return null;
  }
  const strip = cfg.stripSelectors.join(', ');
  const html = Array.from(roots, node => {
    const part = node.cloneNode(true);
    if (strip) part.querySelectorAll(strip).forEach(e => e.remove());
    return part.outerHTML;
  }).join('\\n');
  const covers = {};
  if (cfg.captureImagesSelector) {
    const prefix = cfg.captureUrlPrefix || (location.origin + '/');
    for (const img of document.querySelectorAll(cfg.captureImagesSelector)) {
      if (!img.complete || !img.naturalWidth || !img.src || !img.src.startsWith(prefix)) continue;
      try {
        const canvas = document.createElement('canvas');
        canvas.width = Math.min(480, img.naturalWidth);
        canvas.height = Math.min(800, Math.round(canvas.width * img.naturalHeight / img.naturalWidth));
        canvas.getContext('2d').drawImage(img, 0, 0, canvas.width, canvas.height);
        covers[img.src] = canvas.toDataURL('image/jpeg', 0.93).split(',')[1];
      } catch (_) {}
    }
  }
  return {html, covers};
})()
''';
  }

  /// Fetches safe, stripped DOM fragments from [request] inside a headless
  /// platform WebView. Only `https` URIs without userInfo/fragment are allowed.
  static Future<String?> fetchDocument(
    Uri request, {
    required List<String> selectors,
    String? emptySelector,
    String? waitImagesSelector,
    String? captureImagesSelector,
    String? captureUrlPrefix,
    List<String> stripSelectors = const [
      'script',
      'style',
      'iframe',
      'form',
      'input',
      'textarea',
    ],
    Duration timeout = const Duration(seconds: 20),
    bool allowCrossPath = false,
  }) async {
    if (!App.isInitialized ||
        App.isBackgroundTask ||
        !(App.isWindows || App.isAndroid) ||
        request.scheme != 'https' ||
        request.host.isEmpty ||
        request.userInfo.isNotEmpty ||
        request.hasFragment) {
      return null;
    }
    final sanitizedSelectors = selectors
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (sanitizedSelectors.isEmpty) {
      return null;
    }
    final origin = request.origin;
    final extractor = _buildExtractor(
      origin: origin,
      selectors: sanitizedSelectors,
      emptySelector: emptySelector,
      waitImagesSelector: waitImagesSelector,
      captureImagesSelector: captureImagesSelector,
      captureUrlPrefix: captureUrlPrefix,
      stripSelectors: stripSelectors,
    );
    return _pending.putIfAbsent(request, () {
      final prev = _queues[origin] ?? Future.value();
      final page = prev.then(
        (_) => _visit(
          request,
          extractor: extractor,
          timeout: timeout,
          allowCrossPath: allowCrossPath,
        ),
      );
      _queues[origin] = page.then<void>((_) {
        _pending.remove(request);
      });
      return page;
    });
  }

  static Future<String?> _visit(
    Uri request, {
    required String extractor,
    required Duration timeout,
    required bool allowCrossPath,
  }) async {
    final result = Completer<String?>();
    HeadlessInAppWebView? browser;
    Timer? timer;
    bool reading = false;
    final origin = request.origin;

    Future<void> readPage(InAppWebViewController view) async {
      if (reading || result.isCompleted) return;
      reading = true;
      try {
        final url = await view.getUrl();
        if (result.isCompleted ||
            url == null ||
            url.scheme != 'https' ||
            url.origin != origin ||
            (!allowCrossPath && url.path != request.path)) {
          return;
        }
        final content = await view.evaluateJavascript(source: extractor);
        if (result.isCompleted ||
            content is! Map ||
            content['html'] is! String) {
          return;
        }
        final covers = content['covers'];
        if (covers is Map) {
          for (final entry in covers.entries) {
            if (entry.key is! String ||
                entry.value is! String ||
                (entry.value as String).length > 600000) {
              continue;
            }
            _covers[entry.key as String] = base64Decode(entry.value as String);
            if (_covers.length > _maxCovers) {
              _covers.remove(_covers.keys.first);
            }
          }
        }
        result.complete(content['html'] as String);
      } catch (_) {
        // Redirects can invalidate the JS context before the next tick.
      } finally {
        reading = false;
      }
    }

    try {
      await AppWebview.prepareEnvironment();
      browser = HeadlessInAppWebView(
        webViewEnvironment: AppWebview.webViewEnvironment,
        initialUrlRequest: URLRequest(url: WebUri(request.toString())),
        onWebViewCreated: (view) {
          if (result.isCompleted) return;
          timer ??= Timer.periodic(
            const Duration(milliseconds: 450),
            (_) => readPage(view),
          );
        },
        onLoadStop: (view, url) => readPage(view),
      );
      await browser.run().timeout(const Duration(seconds: 6));
      return await result.future.timeout(timeout, onTimeout: () => null);
    } catch (_) {
      return null;
    } finally {
      timer?.cancel();
      if (!result.isCompleted) result.complete(null);
      try {
        await browser?.dispose();
      } catch (_) {
        // The platform may already have destroyed the webview.
      }
    }
  }
}
