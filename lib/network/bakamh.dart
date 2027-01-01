import 'dart:typed_data';

import 'package:flutter_inappwebview/flutter_inappwebview.dart' hide Cookie;

import 'browser_session.dart';

/// Backward-compatible wrapper around [BrowserSession] for existing `bakamh.js`
/// revisions and unit tests.
class BakaSession {
  static const origin = 'https://miwumiwu.cv';
  static const loginPrefix = 'wordpress_logged_in_';
  static const logoutPrefixes = [loginPrefix, 'wordpress_sec_'];
  static const syncCookieNames = ['cf_clearance'];
  static const _legacyUaKey = 'bakaUserAgent';

  static Uri? site(String url) => BrowserSession.normalizeOrigin(url);

  static bool isLogin(String name) =>
      BrowserSession.matchesAnyPrefix(name, const [loginPrefix]);

  static DateTime? expiry(int? value) => BrowserSession.normalizeExpiry(value);

  static Future<bool> sync(
    InAppWebViewController view,
    Uri site, {
    required bool login,
    required bool Function() active,
  }) => BrowserSession.syncCookies(
    view,
    site,
    loginCookiePrefixes: const [loginPrefix],
    syncCookieNames: syncCookieNames,
    requireLogin: login,
    legacyUaKey: _legacyUaKey,
    active: active,
  );

  static Future<void> logout(Uri site) =>
      BrowserSession.logout(site, cookiePrefixes: logoutPrefixes);

  static Uint8List? cover(String url) => BrowserSession.cover(url);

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
    if (!supports(request)) return null;
    return BrowserSession.fetchDocument(
      request,
      selectors: const [
        '#loop-content',
        '.wp-pagenavi',
        '.mkjp-mh',
        '.mkjp-md__tags',
        '.mkjp-summary__text',
        'ul.version-chap',
        '.reading-content',
        '#single-pager',
        '.mkjp-ea-lock',
        '.mkjp-tool-warning',
        '.content-blocked.login-required',
      ],
      emptySelector: '.search-no-results',
      waitImagesSelector: '.mkjp-sr__cover img, .mkjp-mh__cover img',
      captureImagesSelector: '.mkjp-sr__cover img, .mkjp-mh__cover img',
      captureUrlPrefix: '$origin/wp-content/uploads/',
    );
  }
}
