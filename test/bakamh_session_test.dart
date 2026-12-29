import 'package:flutter_test/flutter_test.dart';
import 'package:venera/network/bakamh.dart';

void main() {
  test('only manga documents on the configured origin use the browser', () {
    bool supports(String url) => BakaSession.supports(Uri.parse(url));
    const site = BakaSession.origin;
    for (final path in [
      '/?s=&post_type=wp-manga&genre%5B%5D=all-ages-manhwa&status%5B%5D=end',
      '/page/2/?s=test&post_type=wp-manga&m_orderby=latest',
      '/manhwa/15672/',
      '/manhwa/15672/c-1/?style=list',
    ]) {
      expect(supports('$site$path'), isTrue, reason: path);
    }
    for (final url in [
      '$site/wp-admin/',
      '$site/?s=&post_type=wp-manga&redirect_to=elsewhere',
      '$site/manhwa/15672/?action=logout',
      'http://miwumiwu.cv/manhwa/15672/',
      'https://miwumiwu.cv.example.org/manhwa/15672/',
      'https://user@miwumiwu.cv/manhwa/15672/',
      'https://miwumiwu.cv:8000/manhwa/15672/',
    ]) {
      expect(supports(url), isFalse, reason: url);
    }
  });

  test('a challenge or a WordPress cookie test alone cannot signal login', () {
    expect(BakaSession.isLogin('cf_clearance'), isFalse);
    expect(BakaSession.isLogin('wordpress_test_cookie'), isFalse);
    expect(BakaSession.isLogin('wordpress_logged_in_'), isFalse);
    expect(BakaSession.isLogin('wordpress_logged_in_abc'), isTrue);
  });

  test('Windows seconds and Android milliseconds represent the same expiry', () {
    expect(BakaSession.expiry(1950123456), BakaSession.expiry(1950123456000));
    expect(BakaSession.expiry(-1), isNull);
    expect(BakaSession.expiry(null), isNull);
  });
}
