/// Short-lived cache of resolved endpoints, scoped per network: a censored or
/// geo-dependent answer from one Wi-Fi/operator must never be reused on another.
/// Failures are never cached, and concurrent lookups of one name share one request.
class ResolveCache {
  ResolveCache({this.ttl = const Duration(minutes: 10), this.capacity = 512});
  final Duration ttl;
  final int capacity;
  final _entries = <String, ({String address, DateTime at})>{};
  final _pending = <String, Future<String>>{};

  Future<String> resolve(String scope, String host, Future<String> Function(String host) lookup,
      {DateTime? now}) {
    final key = '$scope|${host.toLowerCase()}';
    final clock = now ?? DateTime.now();
    final hit = _entries[key];
    if (hit != null) {
      final age = clock.difference(hit.at);
      if (!age.isNegative && age < ttl) return Future.value(hit.address);
      _entries.remove(key);
    }
    final running = _pending[key];
    if (running != null) return running;
    final future = lookup(host).then((address) {
      _entries[key] = (address: address, at: clock);
      while (_entries.length > capacity) { _entries.remove(_entries.keys.first); }
      return address;
    });
    _pending[key] = future;
    return future.whenComplete(() { _pending.remove(key); });
  }

  void clear() { _entries.clear(); _pending.clear(); }
}
