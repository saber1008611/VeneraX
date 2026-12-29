import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:desktop_webview_window/desktop_webview_window.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:url_launcher/url_launcher_string.dart';
import 'package:venera/components/components.dart';
import 'package:venera/foundation/app.dart';
import 'package:venera/foundation/appdata.dart';
import 'package:venera/network/proxy.dart';
import 'package:venera/utils/ext.dart';
import 'package:venera/utils/translations.dart';
import 'dart:io' as io;

export 'package:flutter_inappwebview/flutter_inappwebview.dart'
    show WebUri, URLRequest;

extension WebviewExtension on InAppWebViewController {
  Future<List<io.Cookie>?> getCookies(String url) async {
    if (url.contains("https://")) {
      url.replaceAll("https://", "");
    }
    if (url[url.length - 1] == '/') {
      url = url.substring(0, url.length - 1);
    }
    CookieManager cookieManager = CookieManager.instance(
      webViewEnvironment: AppWebview.webViewEnvironment,
    );
    final cookies = await cookieManager.getCookies(
      url: WebUri(url),
      webViewController: this,
    );
    var res = <io.Cookie>[];
    for (var cookie in cookies) {
      var c = io.Cookie(cookie.name, cookie.value);
      c.domain = cookie.domain;
      res.add(c);
    }
    return res;
  }

  Future<String?> getUA() async {
    var res = await evaluateJavascript(source: "navigator.userAgent");
    if (res is String) {
      if (res[0] == "'" || res[0] == "\"") {
        res = res.substring(1, res.length - 1);
      }
    }
    return res is String ? res : null;
  }
}

class AppWebview extends StatefulWidget {
  const AppWebview({
    required this.initialUrl,
    this.initialHeaders,
    this.onTitleChange,
    this.onNavigation,
    this.singlePage = false,
    this.onStarted,
    this.onLoadStart,
    this.onLoadStop,
    this.initialScripts = const [],
    this.userAgent,
    super.key,
  });

  final String initialUrl;

  final Map<String, String>? initialHeaders;

  final void Function(String title, InAppWebViewController controller)?
  onTitleChange;

  final bool Function(String url, InAppWebViewController controller)?
  onNavigation;

  final void Function(InAppWebViewController controller)? onStarted;

  /// Called with the target url before the page starts loading, so a login flow
  /// can watch for its redirect callback.
  final void Function(String url, InAppWebViewController controller)?
  onLoadStart;

  final void Function(InAppWebViewController controller)? onLoadStop;

  /// Injected at document start on every page, used by the cloud drive login
  /// flows to capture the OAuth callback into `window`.
  final List<String> initialScripts;

  /// Overrides the browser user agent, needed by drives that only issue tokens
  /// to their desktop web client.
  final String? userAgent;

  final bool singlePage;

  static WebViewEnvironment? webViewEnvironment;

  static Future<bool> prepareEnvironment() async {
    var proxy = appdata.settings['proxy'].toString();
    final customProxy = proxy != "system" && proxy != "direct";
    if (App.isOhos || App.isAndroid || customProxy) {
      var proxyAvailable = await WebViewFeature.isFeatureSupported(
        WebViewFeature.PROXY_OVERRIDE,
      );
      if (proxyAvailable) {
        ProxyController proxyController = ProxyController.instance();
        await proxyController.clearProxyOverride();
        if (customProxy) {
          if (!proxy.contains("://")) {
            proxy = "http://$proxy";
          }
          await proxyController.setProxyOverride(
            settings: ProxySettings(proxyRules: [ProxyRule(url: proxy)]),
          );
        } else if (proxy == "direct") {
          await proxyController.setProxyOverride(
            settings: ProxySettings(directs: ['*']),
          );
        }
      }
    }
    if (!App.isWindows) {
      return true;
    }
    webViewEnvironment ??= await WebViewEnvironment.create(
      settings: WebViewEnvironmentSettings(
        userDataFolder: "${App.dataPath}\\webview",
        // WebView2 otherwise inherits the Windows proxy even in direct mode.
        additionalBrowserArguments: proxy == "direct"
            ? "--no-proxy-server"
            : null,
      ),
    );
    return true;
  }

  @override
  State<AppWebview> createState() => _AppWebviewState();
}

class _AppWebviewState extends State<AppWebview> {
  InAppWebViewController? controller;

  String title = "Webview";

  double _progress = 0;

  late var future = AppWebview.prepareEnvironment();

  @override
  Widget build(BuildContext context) {
    final actions = [
      Tooltip(
        message: "More",
        child: IconButton(
          icon: const Icon(Icons.more_horiz),
          onPressed: () {
            showMenuX(context, Offset(context.width, context.padding.top), [
              MenuEntry(
                icon: Icons.open_in_browser,
                text: "Open in browser".tl,
                onClick: () async =>
                    launchUrlString((await controller?.getUrl())!.toString()),
              ),
              MenuEntry(
                icon: Icons.copy,
                text: "Copy link".tl,
                onClick: () async => Clipboard.setData(
                  ClipboardData(text: (await controller?.getUrl())!.toString()),
                ),
              ),
              MenuEntry(
                icon: Icons.refresh,
                text: "Reload".tl,
                onClick: () => controller?.reload(),
              ),
            ]);
          },
        ),
      ),
    ];

    Widget body = FutureBuilder(
      future: future,
      builder: (context, e) {
        if (e.error != null) {
          return Center(child: Text("Error: ${e.error}"));
        }
        if (!e.hasData) {
          return const SizedBox();
        }
        return createWebviewWithEnvironment(AppWebview.webViewEnvironment);
      },
    );

    body = Stack(
      children: [
        Positioned.fill(child: body),
        if (_progress < 1.0)
          const Positioned.fill(
            child: Center(child: CircularProgressIndicator()),
          ),
      ],
    );

    return Scaffold(
      appBar: Appbar(
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: actions,
      ),
      body: body,
    );
  }

  Widget createWebviewWithEnvironment(WebViewEnvironment? e) {
    return InAppWebView(
      webViewEnvironment: e,
      initialSettings: InAppWebViewSettings(
        isInspectable: kDebugMode,
        userAgent: widget.userAgent,
      ),
      initialUserScripts: UnmodifiableListView([
        for (final script in widget.initialScripts)
          UserScript(
            source: script,
            injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
          ),
      ]),
      initialUrlRequest: URLRequest(
        url: WebUri(widget.initialUrl),
        headers: widget.initialHeaders,
      ),
      onLoadStart: (c, url) {
        widget.onLoadStart?.call(url?.toString() ?? "", c);
      },
      onTitleChanged: (c, t) {
        if (mounted) {
          setState(() {
            title = t ?? "Webview";
          });
        }
        widget.onTitleChange?.call(title, controller!);
      },
      shouldOverrideUrlLoading: (c, r) async {
        var res =
            widget.onNavigation?.call(r.request.url?.toString() ?? "", c) ??
            false;
        if (res) {
          return NavigationActionPolicy.CANCEL;
        } else {
          return NavigationActionPolicy.ALLOW;
        }
      },
      onWebViewCreated: (c) {
        controller = c;
        widget.onStarted?.call(c);
      },
      onLoadStop: (c, r) {
        widget.onLoadStop?.call(c);
      },
      onProgressChanged: (c, p) {
        if (mounted) {
          setState(() {
            _progress = p / 100;
          });
        }
      },
    );
  }
}

class DesktopWebview {
  static Future<bool> isAvailable() => WebviewWindow.isWebviewAvailable();

  final String initialUrl;

  final void Function(String title, DesktopWebview controller)? onTitleChange;

  final void Function(String url, DesktopWebview webview)? onNavigation;

  final void Function(DesktopWebview controller)? onStarted;

  final void Function()? onClose;

  final String? userDataFolderWindows;

  /// Injected into every document right after it is created; the cloud drive
  /// login flows use it to capture their OAuth callback.
  final List<String> initialScripts;

  DesktopWebview({
    required this.initialUrl,
    this.onTitleChange,
    this.onNavigation,
    this.onStarted,
    this.onClose,
    this.userDataFolderWindows,
    this.initialScripts = const [],
  });

  Webview? _webview;

  String? _ua;

  String? title;

  void onMessage(String message) {
    var json = jsonDecode(message);
    if (json is Map) {
      if (json["id"] == "document_created") {
        title = json["data"]["title"];
        _ua = json["data"]["ua"];
        _injectInitialScripts();
        onTitleChange?.call(title!, this);
      }
    }
  }

  String? get userAgent => _ua;

  /// Runs [initialScripts] once per document. The desktop webview cannot inject
  /// at document start, so this is the closest equivalent: it happens as soon
  /// as the document exists.
  void _injectInitialScripts() {
    for (final script in initialScripts) {
      _webview?.evaluateJavaScript(script);
    }
  }

  Timer? timer;

  void _runTimer() {
    timer ??= Timer.periodic(const Duration(seconds: 2), (t) async {
      const js = '''
        function collect() {
          if(document.readyState === 'loading') {
            return '';
          }
          let data = {
            id: "document_created",
            data: {
              title: document.title,
              url: location.href,
              ua: navigator.userAgent
            }
          };
          return data;
        }
        collect();
      ''';
      if (_webview != null) {
        onMessage(await evaluateJavascript(js) ?? '');
      }
    });
  }

  Future<void> open() async {
    _webview = await WebviewWindow.create(
      configuration: CreateConfiguration(
        useWindowPositionAndSize: true,
        userDataFolderWindows:
            userDataFolderWindows ?? "${App.dataPath}\\webview",
        title: "webview",
        proxy: await getProxy(),
      ),
    );
    _webview!.addOnWebMessageReceivedCallback(onMessage);
    _webview!.setOnNavigation((s) {
      s = s.substring(1, s.length - 1);
      return onNavigation?.call(s, this);
    });
    _webview!.launch(initialUrl, triggerOnUrlRequestEvent: false);
    _runTimer();
    _webview!.onClose.then((value) {
      _webview = null;
      timer?.cancel();
      timer = null;
      onClose?.call();
    });
    Future.delayed(const Duration(milliseconds: 200), () {
      onStarted?.call(this);
    });
  }

  Future<String?> evaluateJavascript(String source) {
    return _webview!.evaluateJavaScript(source);
  }

  Future<Map<String, String>> getCookies(String url) async {
    var allCookies = await _webview!.getAllCookies();
    var res = <String, String>{};
    for (var c in allCookies) {
      if (_cookieMatch(url, c.domain)) {
        res[_removeCode0(c.name)] = _removeCode0(c.value);
      }
    }
    return res;
  }

  String _removeCode0(String s) {
    var codeUints = List<int>.from(s.codeUnits);
    codeUints.removeWhere((e) => e == 0);
    return String.fromCharCodes(codeUints);
  }

  bool _cookieMatch(String url, String domain) {
    domain = _removeCode0(domain);
    var host = Uri.parse(url).host;
    var acceptedHost = _getAcceptedDomains(host);
    return acceptedHost.contains(domain.removeAllBlank);
  }

  List<String> _getAcceptedDomains(String host) {
    var acceptedDomains = <String>[host];
    var hostParts = host.split(".");
    for (var i = 0; i < hostParts.length - 1; i++) {
      acceptedDomains.add(".${hostParts.sublist(i).join(".")}");
    }
    return acceptedDomains;
  }

  Future<void> close() async {
    _webview?.close();
    _webview = null;
  }
}
