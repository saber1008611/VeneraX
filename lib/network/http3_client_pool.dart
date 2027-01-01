// 持久化 rhttp 连接池（兼容 HTTP/1.1 keep-alive、HTTP/2 多路复用与 HTTP/3 QUIC）。
//
// rhttp 的 `Rhttp.request` 一旦没有传入 client，就会为每一次请求新建一个
// reqwest Client —— 每次都要重新做 TCP+TLS（或 QUIC）握手，且无法复用 HTTP/2。
// 实测 Hitomi 首页与 wnacg 等站都因此付出大量冷握手开销。
//
// 这里按值相等的 key 缓存持久化 RhttpClient，并在空闲超时后自动回收。
import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:rhttp/rhttp.dart' as rhttp;

typedef Http3ClientPool = RhttpClientPool;

/// Clients reused across requests sharing the same transport configuration.
/// Idle eviction does not cancel streams already in use.
class RhttpClientPool {
  RhttpClientPool._();

  /// 空闲这么久之后释放连接，避免长期占着一条已经失效的链路。
  static const idleTimeout = Duration(minutes: 2);

  /// 缓存的是创建中的 Future，这样并发的请求只会创建一个 client。
  static final Map<Object, Future<rhttp.RhttpClient>> _clients = {};

  static final Map<Object, Timer> _timers = {};

  @visibleForTesting
  static int get size => _clients.length;

  @visibleForTesting
  static bool containsKey(Object key) => _clients.containsKey(key);

  @visibleForTesting
  static void clear() {
    final keys = _clients.keys.toList();
    for (final key in keys) {
      discard(key);
    }
  }

  /// 取得（必要时新建）与 [key]（省略时为 [settings]）对应的持久 client。
  static Future<rhttp.RhttpClient> acquire(
    rhttp.ClientSettings settings, {
    Object? key,
  }) async {
    final poolKey = key ?? settings;
    _scheduleRelease(poolKey);
    final existing = _clients[poolKey];
    if (existing != null) {
      return existing;
    }
    final created = rhttp.RhttpClient.create(settings: settings);
    _clients[poolKey] = created;
    try {
      return await created;
    } catch (_) {
      if (identical(_clients[poolKey], created)) {
        _clients.remove(poolKey);
      }
      rethrow;
    }
  }

  /// 请求结束后调用，重置空闲计时。
  static void touch(Object key) => _scheduleRelease(key);

  /// 丢弃这条连接（例如握手失败、或切换网络后连接已死），下次重新握手。
  static void discard(Object key) {
    _timers.remove(key)?.cancel();
    final client = _clients.remove(key);
    if (client == null) {
      return;
    }
    // 创建中的 client 也要等它建好再释放，否则会漏掉一个连接。
    client.then(
      (value) => value.dispose(),
      onError: (Object _) {},
    );
  }

  static void _scheduleRelease(Object key) {
    _timers.remove(key)?.cancel();
    _timers[key] = Timer(idleTimeout, () => discard(key));
  }
}
