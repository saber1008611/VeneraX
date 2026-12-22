// QUIC 连接复用。
//
// rhttp 的 `Rhttp.request` 一旦没有传入 client，就会为**每一次请求**新建一个
// reqwest Client —— 也就是每次都要重新做 QUIC 握手（Rust 侧
// `api/http.rs::make_http_request_helper` 里 `RequestClient::new(settings)`）。
// 实测这条线路对 wnacg 的 QUIC 握手丢包极严重：每次都新建 client 时 10 次里
// 只成功 0~3 次；复用同一个 client 后 8/8、12/12 全部成功、单次 0.4~1s。
//
// 所以所有 HTTP/3 回退请求都必须走这里缓存的 client。
import 'dart:async';

import 'package:rhttp/rhttp.dart' as rhttp;

typedef Http3ClientPool = RhttpClientPool;

/// Clients for QUIC fallback and repeated byte ranges. Idle eviction does
/// not cancel streams already in use.
class RhttpClientPool {
  RhttpClientPool._();

  /// 空闲这么久之后释放连接，避免长期占着一条已经失效的链路。
  static const idleTimeout = Duration(minutes: 2);

  /// 缓存的是创建中的 Future，这样并发的请求只会创建一个 client。
  static final Map<rhttp.ClientSettings, Future<rhttp.RhttpClient>> _clients = {};

  static final Map<rhttp.ClientSettings, Timer> _timers = {};

  /// 取得（必要时新建）与 [settings] 对应的持久 client。
  static Future<rhttp.RhttpClient> acquire(
    rhttp.ClientSettings settings,
  ) async {
    _scheduleRelease(settings);
    final existing = _clients[settings];
    if (existing != null) {
      return existing;
    }
    final created = rhttp.RhttpClient.create(settings: settings);
    _clients[settings] = created;
    try {
      return await created;
    } catch (_) {
      if (identical(_clients[settings], created)) {
        _clients.remove(settings);
      }
      rethrow;
    }
  }

  /// 请求结束后调用，重置空闲计时。
  static void touch(rhttp.ClientSettings settings) => _scheduleRelease(settings);

  /// 丢弃这条连接（例如握手失败、或切换网络后连接已死），下次重新握手。
  static void discard(rhttp.ClientSettings settings) {
    _timers.remove(settings)?.cancel();
    final client = _clients.remove(settings);
    if (client == null) {
      return;
    }
    // 创建中的 client 也要等它建好再释放，否则会漏掉一个连接。
    client.then(
      (value) => value.dispose(),
      onError: (Object _) {},
    );
  }

  static void _scheduleRelease(rhttp.ClientSettings settings) {
    _timers.remove(settings)?.cancel();
    _timers[settings] = Timer(idleTimeout, () => discard(settings));
  }
}
