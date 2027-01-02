import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rhttp/rhttp.dart' as rhttp;
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/foundation/comic_source/comic_source.dart';
import 'package:venera/foundation/js_engine.dart';
import 'package:venera/network/app_dio_io.dart';
import 'package:venera/network/browser_session.dart';
import 'package:venera/network/doh_resolver.dart';
import 'package:venera/network/http3_client_pool.dart';
import 'package:venera/pages/explore_page.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    SourceDnsRegistry.clear();
    DohResolver.clearCache();
    RhttpClientPool.clear();
  });

  group('DohResolver', () {
    test('rejects private, reserved, loopback, and Clash fake-IP ranges', () {
      for (final bad in [
        '',
        'not-an-ip',
        '0.0.0.1',
        '10.0.0.1',
        '100.64.0.1',
        '127.0.0.1',
        '169.254.1.1',
        '172.16.0.1',
        '172.31.255.255',
        '192.168.1.1',
        '198.18.0.5',
        '192.0.2.1',
        '198.51.100.1',
        '203.0.113.1',
        '+1.1.1.1',
        '198.19.255.254',
        '224.0.0.1',
        '240.0.0.1',
        '01.2.3.4',
        '256.1.1.1',
      ]) {
        expect(DohResolver.isUsablePublicIpv4(bad), isFalse, reason: bad);
      }
      for (final good in [
        '1.1.1.1',
        '23.237.164.106',
        '104.20.42.9',
        '172.66.173.71',
        '198.17.255.1',
        '198.20.0.1',
      ]) {
        expect(DohResolver.isUsablePublicIpv4(good), isTrue, reason: good);
      }
    });
  });

  group('SourceDnsRegistry', () {
    test('source and request fallbacks only retain public IPv4', () async {
      const bad = ['127.0.0.1', '198.18.0.2', '192.168.1.1', '203.0.113.1'];
      SourceDnsRegistry.register('unsafe', {'private.example': bad});
      addTearDown(() => SourceDnsRegistry.register('unsafe', {}));
      final options = {
        'dnsFallback': {
          'TeSt.example': [...bad, '93.184.216.34'],
        },
        'dohFallback': true,
      };
      expect(await resolveRequestDns('test.example', 'proxy', options), isNull);
      expect(await resolveRequestDns('test.example', null, options), {
        'test.example': ['93.184.216.34'],
      });
      final result = resolveDnsOverrides(
        proxy: null,
        enabled: false,
        config: null,
        extraOverrides: {'private2.example': bad},
      );
      expect(result.containsKey('private.example'), isFalse);
      expect(result.containsKey('private2.example'), isFalse);
    });

    test('respects priority order and ignores source fallbacks when proxied', () {
      SourceDnsRegistry.register('demo', {
        'storage1.picacomic.com': ['93.184.216.10'],
        'mirror.example.org': ['93.184.216.20'],
      });
      SourceDnsRegistry.registerDohHosts('demo', ['doh.example.org']);

      expect(SourceDnsRegistry.shouldUseDoh('DOH.EXAMPLE.ORG'), isTrue);
      expect(SourceDnsRegistry.shouldUseDoh('other.example.org'), isFalse);

      // Direct, no user override: source overrides built-in; extra overrides source.
      final direct = resolveDnsOverrides(
        proxy: null,
        enabled: false,
        config: null,
        extraOverrides: {
          'mirror.example.org': ['93.184.216.30'],
          'req.example.org': ['93.184.216.40'],
        },
      );
      expect(direct['storage1.picacomic.com'], ['93.184.216.10']);
      expect(direct['mirror.example.org'], ['93.184.216.30']);
      expect(direct['req.example.org'], ['93.184.216.40']);

      // Direct with user override: user wins over everything.
      final withUser = resolveDnsOverrides(
        proxy: null,
        enabled: true,
        config: {'mirror.example.org': '93.184.216.99'},
        extraOverrides: {
          'mirror.example.org': ['93.184.216.30'],
        },
      );
      expect(withUser['mirror.example.org'], ['93.184.216.99']);

      // Proxied: neither built-in, source, nor extra overrides apply.
      final proxied = resolveDnsOverrides(
        proxy: '127.0.0.1:7897',
        enabled: false,
        config: null,
        extraOverrides: {
          'req.example.org': ['93.184.216.40'],
        },
      );
      expect(proxied, isEmpty);

      SourceDnsRegistry.unregister('demo');
      expect(SourceDnsRegistry.shouldUseDoh('doh.example.org'), isFalse);
      final afterUnregister = resolveDnsOverrides(
        proxy: null,
        enabled: false,
        config: null,
      );
      expect(afterUnregister['storage1.picacomic.com'], [
        '104.20.42.9',
        '172.66.173.71',
      ]);
      expect(afterUnregister.containsKey('mirror.example.org'), isFalse);
    });
  });

  group('BrowserSession', () {
    test(
      'normalizes canonical https origins and matches strict cookie prefixes',
      () {
        expect(
          BrowserSession.normalizeOrigin('https://example.org'),
          Uri.parse('https://example.org/'),
        );
        expect(
          BrowserSession.normalizeOrigin('https://example.org/'),
          Uri.parse('https://example.org/'),
        );
        for (final bad in [
          'http://example.org/',
          'https://example.org:8443/',
          'https://user@example.org/',
          'https://example.org/path',
          'https://example.org/?a=1',
          'https://example.org/#frag',
        ]) {
          expect(BrowserSession.normalizeOrigin(bad), isNull, reason: bad);
        }

        expect(
          BrowserSession.matchesAnyPrefix('session_abc', ['session_']),
          isTrue,
        );
        expect(
          BrowserSession.matchesAnyPrefix('session_', ['session_']),
          isFalse,
        );
        expect(
          BrowserSession.matchesAnyPrefix('cf_clearance', ['session_']),
          isFalse,
        );
        expect(
          BrowserSession.normalizeExpiry(1950123456),
          BrowserSession.normalizeExpiry(1950123456000),
        );
      },
    );
  });

  group('Declarative filter rules', () {
    SearchOptions makeOpt(
      String label, {
      String? role,
      bool? exclusive,
      List<String>? compatibleWith,
    }) => SearchOptions(
      LinkedHashMap<String, String>.from({'': '默认', 'a': 'A'}),
      label,
      'select',
      '',
      role: role,
      exclusive: exclusive,
      compatibleWith: compatibleWith,
    );

    test(
      'isFilterCompatibleWithRank honors compatibleWith and exclusive flags',
      () {
        final sort = makeOpt('排序', role: 'sort');
        final cat = makeOpt('分类');
        final region = makeOpt('地区');

        final allowAllExceptSort = makeOpt(
          '热门榜',
          role: 'ranking',
          compatibleWith: ['*', '!排序'],
        );
        expect(
          isFilterCompatibleWithRank(
            allowAllExceptSort,
            cat,
            isSubgroup: false,
            periodRank: false,
            sourceKey: 'custom',
          ),
          isTrue,
        );
        expect(
          isFilterCompatibleWithRank(
            allowAllExceptSort,
            sort,
            isSubgroup: false,
            periodRank: false,
            sourceKey: 'custom',
          ),
          isFalse,
        );

        final onlyCat = makeOpt('榜单', role: 'ranking', compatibleWith: ['分类']);
        expect(
          isFilterCompatibleWithRank(
            onlyCat,
            cat,
            isSubgroup: false,
            periodRank: false,
            sourceKey: 'custom',
          ),
          isTrue,
        );
        expect(
          isFilterCompatibleWithRank(
            onlyCat,
            region,
            isSubgroup: false,
            periodRank: false,
            sourceKey: 'custom',
          ),
          isFalse,
        );

        final nonExclusive = makeOpt('榜单', role: 'ranking', exclusive: false);
        expect(
          isFilterCompatibleWithRank(
            nonExclusive,
            sort,
            isSubgroup: false,
            periodRank: false,
            sourceKey: 'custom',
          ),
          isTrue,
        );

        final strictExclusive = makeOpt('榜单', role: 'ranking', exclusive: true);
        expect(
          isFilterCompatibleWithRank(
            strictExclusive,
            cat,
            isSubgroup: false,
            periodRank: false,
            sourceKey: 'custom',
          ),
          isFalse,
        );
        expect(
          isFilterCompatibleWithRank(
            strictExclusive,
            cat,
            isSubgroup: true,
            periodRank: false,
            sourceKey: 'custom',
          ),
          isTrue,
        );
      },
    );

    test(
      'parser reads declarative option, DNS, and WebView session fields',
      () async {
        final temp = await Directory.systemTemp.createTemp('source-caps-');
        final prev = debugDefaultTargetPlatformOverride;
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        App.versionForTest = '4.43.4';
        App.dataPath = temp.path;
        App.cachePath = (await Directory('${temp.path}/cache').create()).path;
        await appdata.init();
        await JsEngine().init();
        try {
          expect(
            JsEngine().runCode(r'''
          (() => {
            const saved = Network.sendRequest, calls = [];
            try {
              Network.sendRequest = (...args) => calls.push(args);
              const flags = {preferHttp3: true, dohFallback: true};
              Network.get('https://example.org/', {}, flags);
              Network.delete('https://example.org/', {}, flags);
              const config = new ImageLoadingConfig(flags);
              return calls.length === 2 &&
                calls.every(c => c[3] === null && c[4] === flags) &&
                config.dohFallback && config.preferHttp3;
            } finally { Network.sendRequest = saved; }
          })()
        '''),
            isTrue,
          );
          const js = r'''
class CapDemo extends ComicSource {
  name = "CapDemo"
  key = "cap_demo"
  version = "1.0.0"
  minAppVersion = "1.0.0"
  dnsFallback = { "cap.example.org": ["93.184.216.55"] }
  dohHosts = ["cap-doh.example.org"]
  account = {
    loginWithWebview: {
      url: "https://cap.example.org/",
      loginCookiePrefixes: ["cap_auth_"],
      logoutCookiePrefixes: ["cap_auth_", "cap_sec_"],
      syncCookieNames: ["cf_clearance"],
      urlSettingKey: "base_url",
      syncUserAgent: true,
      hidePasswordForm: true,
      checkStatus: () => false
    },
    logout: () => {}
  }
  explore = [{
    title: "CapDemo",
    type: "multiPageComicList",
    optionList: [
      {
        label: "排行",
        role: "ranking",
        displayLabel: "热榜",
        keepOpen: true,
        exclusive: false,
        compatibleWith: ["*", "!排序"],
        instantApply: true,
        keepDefaultInShortcuts: true,
        options: ["-全部", "day-日榜"],
        default: ""
      },
      {
        label: "主题",
        type: "multi-select",
        maxSelect: 3,
        keepOpen: true,
        options: [{ value: "a", label: "A" }, { value: "b", label: "B" }],
        default: []
      }
    ],
    load: async () => ({ comics: [], maxPage: 1 })
  }]
  categoryComics = {
    optionList: [{
      label: "分类",
      keepOpen: true,
      options: ["all-全部", "a-A"]
    }],
    load: async () => ({ comics: [], maxPage: 1 })
  }
  search = {
    load: async () => ({ comics: [], maxPage: 1 })
  }
  comic = {
    loadInfo: async () => ({}),
    loadEp: async () => ({ images: [] })
  }
}
''';
          final source = await ComicSourceParser().parse(
            js,
            '${temp.path}/cap_demo.js',
          );
          expect(SourceDnsRegistry.mergedOverrides['cap.example.org'], [
            '93.184.216.55',
          ]);
          expect(SourceDnsRegistry.shouldUseDoh('cap-doh.example.org'), isTrue);

          expect(source.account!.webviewLoginCookiePrefixes, ['cap_auth_']);
          expect(source.account!.webviewLogoutCookiePrefixes, [
            'cap_auth_',
            'cap_sec_',
          ]);
          expect(source.account!.webviewSyncCookieNames, ['cf_clearance']);
          expect(source.account!.webviewUrlSettingKey, 'base_url');
          expect(source.account!.webviewSyncUserAgent, isTrue);
          expect(source.account!.webviewHidePasswordForm, isTrue);

          final rankOpt = source.explorePages.first.filterOptions!.first;
          expect(rankOpt.role, 'ranking');
          expect(rankOpt.displayLabel, '热榜');
          expect(rankOpt.keepOpen, isTrue);
          expect(rankOpt.exclusive, isFalse);
          expect(rankOpt.compatibleWith, ['*', '!排序']);
          expect(rankOpt.instantApply, isTrue);
          expect(rankOpt.keepDefaultInShortcuts, isTrue);

          final multiOpt = source.explorePages.first.filterOptions![1];
          expect(multiOpt.maxSelect, 3);
          expect(multiOpt.keepOpen, isTrue);

          expect(source.categoryComicsData!.options!.first.keepOpen, isTrue);

          ComicSourceManager().remove('cap_demo');
          expect(
            SourceDnsRegistry.mergedOverrides.containsKey('cap.example.org'),
            isFalse,
          );
          expect(
            SourceDnsRegistry.shouldUseDoh('cap-doh.example.org'),
            isFalse,
          );
        } finally {
          debugDefaultTargetPlatformOverride = prev;
        }
      },
    );
  });

  group('RhttpClientPool', () {
    test(
      'value-based pool keys deduplicate entries and discard cleanly',
      () async {
        await nativeInitRhttp();
        const keyA = (
          'direct',
          true,
          true,
          '{}',
          null,
          rhttp.HttpVersionPref.all,
        );
        const keyB = (
          'direct',
          true,
          true,
          '{}',
          null,
          rhttp.HttpVersionPref.all,
        );
        final settings = buildRhttpClientSettings(
          proxy: null,
          enableDnsOverrides: false,
          dnsOverrides: null,
          sni: true,
          verifyCertificates: true,
        );
        final c1 = await RhttpClientPool.acquire(settings, key: keyA);
        final c2 = await RhttpClientPool.acquire(settings, key: keyB);
        expect(identical(c1, c2), isTrue);
        expect(RhttpClientPool.size, 1);
        expect(RhttpClientPool.containsKey(keyA), isTrue);
        RhttpClientPool.discard(keyB);
        expect(RhttpClientPool.size, 0);
      },
    );

    test('mTLS settings keep the client certificate on rhttp', () {
      final settings = buildRhttpClientSettings(
        proxy: null,
        enableDnsOverrides: false,
        dnsOverrides: null,
        sni: true,
        verifyCertificates: true,
        clientCertificate: 'test-certificate-pem',
        clientKey: 'test-private-key-pem',
      );
      final identity = settings.tlsSettings?.clientCertificate;
      expect(identity?.certificate, 'test-certificate-pem');
      expect(identity?.privateKey, 'test-private-key-pem');
      expect(settings.tlsSettings?.verifyCertificates, isTrue);

      final withoutIdentity = buildRhttpClientSettings(
        proxy: null,
        enableDnsOverrides: false,
        dnsOverrides: null,
        sni: true,
        verifyCertificates: true,
      );
      expect(withoutIdentity.tlsSettings?.clientCertificate, isNull);
    });
  });
}
