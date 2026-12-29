import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_inappwebview/flutter_inappwebview.dart' hide Cookie;
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/pages/webview.dart';

import 'cookie_jar.dart';

/// Keep the site's browser session separate from unrelated WebView logins.
class BakaSession {
  static const origin = 'https://miwumiwu.cv';
  static const _login = 'wordpress_logged_in_';
  static const _clearance = 'cf_clearance';

  static Uri? site(String url) {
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

  static bool isLogin(String name) =>
      name.startsWith(_login) && name.length > _login.length;

  static DateTime? expiry(int? value) {
    if (value == null || value <= 0) return null;
    // The vendored WebView2 plugin returns CDP seconds, Android returns ms.
    return DateTime.fromMillisecondsSinceEpoch(
      value < 100000000000 ? value * 1000 : value,
    );
  }

  static CookieManager get _browser =>
      CookieManager.instance(webViewEnvironment: AppWebview.webViewEnvironment);

  static Future<bool> sync(
    InAppWebViewController view,
    Uri site, {
    required bool login,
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
    for (final c in cookies) {
      if (c.name != _clearance && !(login && isLogin(c.name))) continue;
      final expires = expiry(c.expiresDate);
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
    if (!accepted.any((c) => login ? isLogin(c.name) : c.name == _clearance)) {
      return false;
    }
    final ua = await view.getUA();
    if (!active()) return false;
    for (final c in accepted) {
      jar.deleteByName(site, c.name);
    }
    jar.saveFromResponse(site, accepted);
    if (ua != null && ua.isNotEmpty) {
      appdata.implicitData['bakaUserAgent'] = ua;
      appdata.writeImplicitData();
    }
    return true;
  }

  static Future<void> logout(Uri site) async {
    final jar = SingleInstanceCookieJar.instance;
    for (final c in jar?.loadForRequest(site) ?? <Cookie>[]) {
      if (isLogin(c.name)) jar!.deleteByName(site, c.name);
    }
    await AppWebview.prepareEnvironment();
    final url = WebUri(site.toString());
    final manager = _browser;
    for (final c in await manager.getCookies(url: url)) {
      if (isLogin(c.name) || c.name.startsWith('wordpress_sec_')) {
        await manager.deleteCookie(
          url: url,
          name: c.name,
          domain: c.domain,
          path: c.path ?? '/',
        );
      }
    }
  }

  // Use the same browser profile as login. Passing its cookies to another
  // HTTP client is insufficient on sites that check the browser on each GET.
  static final _pending = <Uri, Future<String?>>{};
  static Future<void> _queue = Future.value();
  static final _covers = <String, Uint8List>{};

  static Uint8List? cover(String url) => _covers[url];

  static bool supports(Uri uri) {
    if (uri.scheme != 'https' ||
        uri.origin != origin ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment) {
      return false;
    }
    if (RegExp(r'^/(?:page/\d+/)?$').hasMatch(uri.path)) {
      return uri.queryParameters['post_type'] == 'wp-manga' &&
          uri.queryParameters.containsKey('s') &&
          uri.queryParameters.keys.every(
            const {
              's',
              'post_type',
              'genre[]',
              'op',
              'author',
              'status[]',
              'tags',
              'tag_op',
              'm_orderby',
            }.contains,
          );
    }
    return RegExp(r'^/manhwa/\d+/(?:[^/]+/)?$').hasMatch(uri.path) &&
        (!uri.hasQuery || uri.query == 'style=list');
  }

  static Future<String?> document(Uri request) async {
    if (!App.isInitialized ||
        App.isBackgroundTask ||
        !(App.isWindows || App.isAndroid) ||
        !supports(request)) {
      return null;
    }
    return _pending.putIfAbsent(request, () {
      final page = _queue.then((_) => _visit(request));
      _queue = page.then<void>((_) {
        _pending.remove(request);
      });
      return page;
    });
  }

  // Return just the manga markup used by the source. Do not expose account
  // forms, scripts or browser storage to the script engine.
  static const _extract = r'''
(() => {
  if (location.origin !== 'https://miwumiwu.cv' ||
      document.readyState === 'loading') return null;
  const roots = document.querySelectorAll(
    '#loop-content, .wp-pagenavi, .mkjp-mh, .mkjp-md__tags, .mkjp-summary__text, ' +
    'ul.version-chap, .reading-content, #single-pager, .mkjp-ea-lock, ' +
    '.mkjp-tool-warning, .content-blocked.login-required'
  );
  if (!roots.length && !document.body.matches('.search-no-results')) return null;
  if (document.readyState !== 'complete' && Array.from(document.querySelectorAll(
      '.mkjp-sr__cover img, .mkjp-mh__cover img')).some(img => !img.complete)) return null;
  const html = Array.from(roots, node => {
    const part = node.cloneNode(true);
    part.querySelectorAll('script,style,iframe,form,input,textarea').forEach(e => e.remove());
    return part.outerHTML;
  }).join('\n');
  const covers = {};
  for (const img of document.querySelectorAll('.mkjp-sr__cover img, .mkjp-mh__cover img')) {
    if (!img.complete || !img.naturalWidth ||
        !img.src.startsWith(location.origin + '/wp-content/uploads/')) continue;
    try {
      const canvas = document.createElement('canvas');
      canvas.width = Math.min(480, img.naturalWidth);
      canvas.height = Math.min(800, Math.round(canvas.width * img.naturalHeight / img.naturalWidth));
      canvas.getContext('2d').drawImage(img, 0, 0, canvas.width, canvas.height);
      covers[img.src] = canvas.toDataURL('image/jpeg', 0.93).split(',')[1];
    } catch (_) {}
  }
  return {html, covers};
})()
''';

  static Future<String?> _visit(Uri request) async {
    final result = Completer<String?>();
    HeadlessInAppWebView? browser;
    Timer? timer;
    bool reading = false;
    // A reader page can keep loading dozens of images long after the chapter
    // markup is available. Read the DOM without waiting for every image.
    Future<void> readPage(InAppWebViewController view) async {
      if (reading || result.isCompleted) return;
      reading = true;
      try {
        final url = await view.getUrl();
        if (result.isCompleted ||
            url == null ||
            url.scheme != 'https' ||
            url.origin != origin ||
            url.path != request.path) {
          return;
        }
        final content = await view.evaluateJavascript(source: _extract);
        if (result.isCompleted ||
            content is! Map ||
            content['html'] is! String) {
          return;
        }
        for (final entry in (content['covers'] as Map).entries) {
          if (entry.value is! String || entry.value.length > 600000) continue;
          _covers[entry.key] = base64Decode(entry.value);
          if (_covers.length > 48) _covers.remove(_covers.keys.first);
        }
        result.complete(content['html']);
      } catch (_) {
        // A redirect can invalidate the JS context before the next tick.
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
      return await result.future.timeout(
        const Duration(seconds: 20),
        onTimeout: () => null,
      );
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
