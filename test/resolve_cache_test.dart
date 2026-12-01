import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/resolve_cache.dart';

void main() {
  final t0 = DateTime.utc(2026, 11, 30);
  test('a fresh answer is reused for the same network and host', () async {
    final cache = ResolveCache();
    var lookups = 0;
    Future<String> lookup(String host) async { lookups++; return '203.0.113.1'; }
    expect(await cache.resolve('wifi-a', 'Node.Example', lookup, now: t0), '203.0.113.1');
    expect(await cache.resolve('wifi-a', 'node.example', lookup, now: t0.add(const Duration(minutes: 5))), '203.0.113.1');
    expect(lookups, 1);
  });
  test('answers never cross networks', () async {
    final cache = ResolveCache();
    var lookups = 0;
    Future<String> lookup(String host) async { lookups++; return '203.0.113.$lookups'; }
    expect(await cache.resolve('wifi-a', 'node.example', lookup, now: t0), '203.0.113.1');
    expect(await cache.resolve('mobile', 'node.example', lookup, now: t0), '203.0.113.2');
  });
  test('an expired answer is looked up again', () async {
    final cache = ResolveCache(ttl: const Duration(minutes: 10));
    var lookups = 0;
    Future<String> lookup(String host) async { lookups++; return '203.0.113.$lookups'; }
    await cache.resolve('wifi', 'node.example', lookup, now: t0);
    expect(await cache.resolve('wifi', 'node.example', lookup, now: t0.add(const Duration(minutes: 11))), '203.0.113.2');
  });
  test('failures are not cached', () async {
    final cache = ResolveCache();
    var lookups = 0;
    Future<String> lookup(String host) async {
      lookups++;
      if (lookups == 1) throw StateError('dns down');
      return '203.0.113.9';
    }
    await expectLater(cache.resolve('wifi', 'node.example', lookup, now: t0), throwsStateError);
    expect(await cache.resolve('wifi', 'node.example', lookup, now: t0), '203.0.113.9');
  });
  test('concurrent lookups share one request', () async {
    final cache = ResolveCache();
    final gate = Completer<String>();
    var lookups = 0;
    Future<String> lookup(String host) { lookups++; return gate.future; }
    final first = cache.resolve('wifi', 'node.example', lookup, now: t0);
    final second = cache.resolve('wifi', 'node.example', lookup, now: t0);
    gate.complete('203.0.113.5');
    expect(await Future.wait([first, second]), ['203.0.113.5', '203.0.113.5']);
    expect(lookups, 1);
  });
  test('capacity is bounded', () async {
    final cache = ResolveCache(capacity: 3);
    var lookups = 0;
    Future<String> lookup(String host) async { lookups++; return '203.0.113.$lookups'; }
    for (var i = 0; i < 5; i++) { await cache.resolve('wifi', 'h$i.example', lookup, now: t0); }
    await cache.resolve('wifi', 'h0.example', lookup, now: t0); // evicted, looked up again
    expect(lookups, 6);
  });
}
