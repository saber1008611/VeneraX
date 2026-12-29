import 'package:flutter_test/flutter_test.dart';
import 'package:venera/network/app_dio_io.dart';

void main() {
  test('direct connections include Pica built-in DNS fallback', () {
    final overrides = resolveDnsOverrides(
      proxy: null,
      enabled: false,
      config: null,
    );
    expect(overrides['storage1.picacomic.com'], [
      '104.20.42.9',
      '172.66.173.71',
    ]);
  });

  test('user override replaces only the matching built-in host', () {
    final overrides = resolveDnsOverrides(
      proxy: null,
      enabled: true,
      config: {
        'storage1.picacomic.com': '203.0.113.7',
        'example.test': ['203.0.113.8', '203.0.113.9'],
      },
    );
    expect(overrides['storage1.picacomic.com'], ['203.0.113.7']);
    expect(overrides['example.test'], ['203.0.113.8', '203.0.113.9']);
    expect(builtInDnsOverrides['storage1.picacomic.com'], [
      '104.20.42.9',
      '172.66.173.71',
    ]);
  });

  test('proxied connections do not use built-in direct addresses', () {
    final proxied = resolveDnsOverrides(
      proxy: '127.0.0.1:7897',
      enabled: false,
      config: null,
    );
    expect(proxied, isEmpty);

    final withCustom = resolveDnsOverrides(
      proxy: '127.0.0.1:7897',
      enabled: true,
      config: {'storage1.picacomic.com': '203.0.113.7'},
    );
    expect(withCustom, {
      'storage1.picacomic.com': ['203.0.113.7'],
    });
  });

  test('blank or malformed settings rows are ignored', () {
    final overrides = resolveDnsOverrides(
      proxy: null,
      enabled: true,
      config: {
        '': '',
        '   ': '203.0.113.7',
        'example.test': '  ',
        'list.test': ['203.0.113.8', '', null, 42],
      },
    );
    expect(overrides['storage1.picacomic.com'], [
      '104.20.42.9',
      '172.66.173.71',
    ]);
    expect(overrides['list.test'], ['203.0.113.8']);
    expect(overrides.keys, isNot(contains('')));
    expect(overrides.keys, isNot(contains('   ')));
    expect(overrides.keys, isNot(contains('example.test')));
  });
}
