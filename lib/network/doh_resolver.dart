import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;

class _DohEntry {
  _DohEntry(this.addresses, this.expiresAt);
  final List<String> addresses;
  final DateTime expiresAt;
}

/// Lightweight direct DNS-over-HTTPS resolver for bypassing poisoned system DNS
/// while keeping TLS SNI and certificate verification anchored to the original
/// hostname.
class DohResolver {
  DohResolver._();

  static const _ttl = Duration(minutes: 10);
  static const _maxEntries = 256;
  static const _endpoints = <String>[
    'https://223.5.5.5/resolve',
    'https://1.1.1.1/dns-query',
  ];

  static final Map<String, _DohEntry> _cache = {};
  static final Map<String, Future<List<String>>> _pending = {};

  @visibleForTesting
  static void clearCache() {
    _cache.clear();
    _pending.clear();
  }

  /// Returns true only for globally routable IPv4 literals (rejecting private,
  /// loopback, link-local, CGNAT, multicast, reserved, and Clash fake-IP
  /// ranges such as 198.18.0.0/15).
  static bool isUsablePublicIpv4(String value) {
    final trimmed = value.trim();
    final parts = trimmed.split('.');
    if (parts.length != 4) return false;
    final octets = <int>[];
    for (final part in parts) {
      if (!RegExp(r'^[0-9]{1,3}$').hasMatch(part)) return false;
      final n = int.tryParse(part);
      if (n == null || n < 0 || n > 255) return false;
      if (part.length > 1 && part.startsWith('0')) return false;
      octets.add(n);
    }
    final a = octets[0];
    final b = octets[1];
    if (a == 0) return false; // 0.0.0.0/8
    if (a == 10) return false; // 10.0.0.0/8
    if (a == 100 && b >= 64 && b <= 127) return false; // 100.64.0.0/10
    if (a == 127) return false; // 127.0.0.0/8
    if (a == 169 && b == 254) return false; // 169.254.0.0/16
    if (a == 172 && b >= 16 && b <= 31) return false; // 172.16.0.0/12
    final c = octets[2];
    if (a == 192 && b == 0 && (c == 0 || c == 2)) return false;
    if (a == 192 && b == 88 && c == 99) return false;
    if (a == 198 && b == 51 && c == 100) return false;
    if (a == 203 && b == 0 && c == 113) return false;
    if (a == 192 && b == 168) return false; // 192.168.0.0/16
    if (a == 198 && (b == 18 || b == 19)) return false; // 198.18.0.0/15 fake-IP
    if (a >= 224) return false; // 224.0.0.0/4 multicast + 240.0.0.0/4 reserved
    return true;
  }

  /// Resolves [host] to public IPv4 addresses via direct DoH. Returns an empty
  /// list on failure or when [host] is already an IP literal.
  static Future<List<String>> resolve(
    String host, {
    Duration timeout = const Duration(seconds: 4),
  }) async {
    final normalized = host.trim().toLowerCase();
    if (normalized.isEmpty || InternetAddress.tryParse(normalized) != null) {
      return const [];
    }
    final cached = _cache[normalized];
    if (cached != null) {
      if (DateTime.now().isBefore(cached.expiresAt)) {
        return List<String>.of(cached.addresses);
      }
      _cache.remove(normalized);
    }
    final existing = _pending[normalized];
    if (existing != null) {
      return existing;
    }
    final task = _queryAll(normalized, timeout);
    _pending[normalized] = task;
    try {
      final result = await task;
      if (result.isNotEmpty) {
        if (_cache.length >= _maxEntries) {
          _cache.remove(_cache.keys.first);
        }
        _cache[normalized] = _DohEntry(
          List<String>.unmodifiable(result),
          DateTime.now().add(_ttl),
        );
      }
      return result;
    } finally {
      if (identical(_pending[normalized], task)) {
        _pending.remove(normalized);
      }
    }
  }

  static Future<List<String>> _queryAll(String host, Duration timeout) async {
    for (final endpoint in _endpoints) {
      final addrs = await _queryOne(endpoint, host, timeout);
      if (addrs.isNotEmpty) {
        return addrs;
      }
    }
    return const [];
  }

  static Future<List<String>> _queryOne(
    String endpoint,
    String host,
    Duration timeout,
  ) async {
    final client = HttpClient();
    client.findProxy = (_) => 'DIRECT';
    client.connectionTimeout = timeout;
    try {
      final uri = Uri.parse(
        '$endpoint?name=${Uri.encodeQueryComponent(host)}&type=A',
      );
      final req = await client.getUrl(uri).timeout(timeout);
      req.headers.set(HttpHeaders.acceptHeader, 'application/dns-json');
      final res = await req.close().timeout(timeout);
      if (res.statusCode != 200) {
        await res.drain<void>();
        return const [];
      }
      final body = await res
          .transform(utf8.decoder)
          .join()
          .timeout(timeout);
      final decoded = jsonDecode(body);
      if (decoded is! Map) return const [];
      final answers = decoded['Answer'];
      if (answers is! List) return const [];
      final result = <String>[];
      for (final item in answers) {
        if (item is! Map) continue;
        if (item['type'] != 1) continue;
        final data = item['data'];
        if (data is String && isUsablePublicIpv4(data) && !result.contains(data)) {
          result.add(data);
        }
      }
      return result;
    } catch (_) {
      return const [];
    } finally {
      client.close(force: true);
    }
  }
}
