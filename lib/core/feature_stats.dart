import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'models.dart';

/// Per-network success/failure counts for server *properties* (SNI, port,
/// security, transport, /24, domain, source), not for single profiles.
/// A confirmed failure of one profile therefore lowers every other profile that
/// shares the property on the same network, and a success raises them. Counts
/// decay: properties of a network's filtering last for days, properties of
/// single machines only for hours. Local only; nothing is uploaded.
class FeatureStats {
  FeatureStats([Object? stored]) {
    if (stored is! Map) return;
    for (final network in stored.entries) {
      final rows = network.value;
      if (rows is! Map) continue;
      if (network.key is! String || (network.key as String).isEmpty ||
          (network.key as String).length > 256) continue;
      final parsed = <String, List<double>>{};
      for (final row in rows.entries) {
        final value = row.value;
        if (row.key is! String || (row.key as String).isEmpty ||
            (row.key as String).length > 256 || value is! List ||
            value.length != 3 || value.any((n) => n is! num || !n.isFinite)) continue;
        final numbers = [for (final n in value) (n as num).toDouble()];
        // Counts and timestamps are persisted model inputs. Reject malformed or
        // hostile values rather than allowing NaN/negative evidence into ranking.
        if (numbers[0] < 0 || numbers[1] < 0 || numbers[2] < 0 ||
            numbers[0] > 100000 || numbers[1] > 100000) continue;
        // Upgrade legacy plaintext feature keys in-place. Keep the feature
        // class (sni/dom/port/etc.) for weighting, but never persist its value.
        final featureKey = _storageKey(row.key as String);
        parsed[featureKey] = numbers;
      }
      if (parsed.isNotEmpty) _networks[network.key as String] = parsed;
    }
    _prune();
  }

  /// Persist only a one-way fingerprint of feature values. Prefixes remain
  /// visible for weighting/decay, while SNI, domains, IP prefixes and sources
  /// are not recoverable from the local learning file.
  static String _storageKey(String feature) {
    final separator = feature.indexOf(':');
    if (separator <= 0) {
      return sha256.convert(utf8.encode(feature)).toString();
    }
    final kind = feature.substring(0, separator);
    final value = feature.substring(separator + 1);
    // Already migrated/hashed values remain stable across app restarts.
    const hex = '0123456789abcdef';
    if (value.length == 64 && value.split('').every(hex.contains)) return feature;
    return '${kind}:${sha256.convert(utf8.encode(value))}';
  }

  static const maxNetworks = 8, maxFeaturesPerNetwork = 300;
  static const stableHalfLifeHours = 168.0, volatileHalfLifeHours = 12.0;
  final _networks = <String, Map<String, List<double>>>{};
  /// Properties read from the profile link. Never throws.
  static List<String> featuresOf(VpnServer server) {
    final features = <String>['proto:${server.protocol}', 'port:${server.port}', 'src:${server.source}'];
    // General transport evidence applies to WG/AWG, Shadowsocks and VLESS,
    // not only the VLESS-specific `type` query parameter below.
    features.add('transport:${server.transport.toLowerCase()}');
    var query = const <String, String>{};
    if (server.protocol == 'vless') {
      try { query = Uri.parse(server.profile.split('#').first).queryParameters; } catch (_) { /* Odd link: use what we have. */ }
      features.add('sec:${(query['security'] ?? 'none').toLowerCase()}');
      features.add('net:${(query['type'] ?? 'tcp').toLowerCase()}');
      final sni = (query['sni'] ?? query['serverName'] ?? '').toLowerCase();
      if (sni.isNotEmpty) features.add('sni:$sni');
      final flow = (query['flow'] ?? '').toLowerCase();
      if (flow.isNotEmpty) features.add('flow:$flow');
    }
    final host = server.host.toLowerCase();
    final ip = InternetAddress.tryParse(host);
    if (ip != null) {
      if (ip.type == InternetAddressType.IPv4) {
        final b = ip.rawAddress;
        features.add('net24:${b[0]}.${b[1]}.${b[2]}');
      }
    } else {
      final labels = host.split('.');
      if (labels.length >= 2) features.add('dom:${labels.sublist(labels.length - 2).join('.')}');
    }
    return features;
  }

  /// How strongly a failed proxy check counts as evidence against the server's
  /// properties. A silent timeout fits a dead server as well as filtering, so it
  /// counts half; a reset, TLS error or refusal is an active failure and counts fully.
  static double failureEvidence(String? error) {
    const prefix = 'HTTPS через прокси:';
    if (error == null || !error.startsWith(prefix)) return 1.0;
    final kinds = error.substring(prefix.length).split('/').map((k) => k.trim()).where((k) => k.isNotEmpty).toList();
    return kinds.isNotEmpty && kinds.every((k) => k == 'TimeoutException') ? .5 : 1.0;
  }

  static bool _volatile(String feature) =>
      feature.startsWith('net24:') || feature.startsWith('dom:') || feature.startsWith('src:');

  static double _weight(String feature) {
    if (feature.startsWith('sni:')) return 1.0;
    if (feature.startsWith('dom:') || feature.startsWith('net24:')) return .8;
    if (feature.startsWith('sec:') || feature.startsWith('net:') || feature.startsWith('port:')) return .6;
    if (feature.startsWith('transport:')) return .6;
    if (feature.startsWith('flow:')) return .4;
    return .3; // proto, src
  }

  static double _decay(String feature, double updatedMs, DateTime now) {
    final hours = max(0.0, (now.millisecondsSinceEpoch - updatedMs) / 3600000);
    return pow(.5, hours / (_volatile(feature) ? volatileHalfLifeHours : stableHalfLifeHours)).toDouble();
  }

  /// Adds one outcome to every property of [server]. [weight] below 1 records weaker
  /// evidence, for example a silent timeout, which a dead server explains as well as filtering.
  void record(String network, VpnServer server, bool success, DateTime now, {double weight = 1.0}) {
    _add(network, featuresOf(server), success, now, weight);
  }

  /// TCP reachability says something about the address (its /24 or domain) but
  /// nothing about SNI, security or transport, so only those two properties learn from it.
  void recordEndpoint(String network, VpnServer server, bool reachable, DateTime now, {double weight = .5}) {
    _add(network, featuresOf(server).where((f) => f.startsWith('net24:') || f.startsWith('dom:')),
        reachable, now, weight);
  }

  void _add(String network, Iterable<String> features, bool success, DateTime now, double weight) {
    if (weight <= 0) return;
    final rows = _networks.putIfAbsent(network, () => {});
    for (final feature in features) {
      final key = _storageKey(feature);
      final row = rows[key] ?? [0.0, 0.0, now.millisecondsSinceEpoch.toDouble()];
      final decay = _decay(feature, row[2], now);
      row[0] *= decay;
      row[1] *= decay;
      row[2] = now.millisecondsSinceEpoch.toDouble();
      row[success ? 0 : 1] += weight;
      rows[key] = row;
    }
    _prune();
  }

  /// 0.5 with no evidence; above it for properties that worked on this network,
  /// below it for properties that failed. Evidence is shrunk toward 0.5, so a
  /// single result moves the score only a little. [favourReality] adds weak
  /// pseudo-evidence for `sec:reality` (used when SNI filtering was detected).
  double score(String network, VpnServer server, DateTime now, {bool favourReality = false}) {
    final rows = _networks[network];
    var weighted = 0.0, total = 0.0;
    for (final feature in featuresOf(server)) {
      var good = 0.0, bad = 0.0;
      final row = rows?[_storageKey(feature)];
      if (row != null) {
        final decay = _decay(feature, row[2], now);
        good = row[0] * decay;
        bad = row[1] * decay;
      }
      if (favourReality && feature == 'sec:reality') good += 2;
      final seen = good + bad;
      if (seen <= 0) continue;
      final weight = _weight(feature) * min(1.0, seen / 4);
      weighted += weight * ((good + 1) / (seen + 2) - .5);
      total += weight;
    }
    return .5 + weighted / (1 + total);
  }

  void _prune() {
    for (final rows in _networks.values) {
      if (rows.length <= maxFeaturesPerNetwork) continue;
      // Single machines come and go every few hours; what a network filters is worth
      // keeping. Drop the oldest machine-level rows first, then the oldest of the rest.
      final oldest = rows.entries.toList()..sort((a, b) {
        final byKind = (_volatile(a.key) ? 0 : 1).compareTo(_volatile(b.key) ? 0 : 1);
        return byKind != 0 ? byKind : a.value[2].compareTo(b.value[2]);
      });
      for (final entry in oldest.take(rows.length - maxFeaturesPerNetwork)) { rows.remove(entry.key); }
    }
    if (_networks.length <= maxNetworks) return;
    double newest(Map<String, List<double>> rows) => rows.values.fold(0.0, (m, row) => max(m, row[2]));
    final stale = _networks.entries.toList()..sort((a, b) => newest(a.value).compareTo(newest(b.value)));
    for (final entry in stale.take(_networks.length - maxNetworks)) { _networks.remove(entry.key); }
  }

  Map<String, dynamic> toJson() => {
    for (final network in _networks.entries)
      network.key: {for (final row in network.value.entries) row.key: row.value},
  };
}
).hasMatch(value)) return feature;
    return '$kind:${sha256.convert(utf8.encode(value))}';
  }

  static const maxNetworks = 8, maxFeaturesPerNetwork = 300;
  static const stableHalfLifeHours = 168.0, volatileHalfLifeHours = 12.0;
  final _networks = <String, Map<String, List<double>>>{};

  /// Properties read from the profile link. Never throws.
  static List<String> featuresOf(VpnServer server) {
    final features = <String>['proto:${server.protocol}', 'port:${server.port}', 'src:${server.source}'];
    // General transport evidence applies to WG/AWG, Shadowsocks and VLESS,
    // not only the VLESS-specific `type` query parameter below.
    features.add('transport:${server.transport.toLowerCase()}');
    var query = const <String, String>{};
    if (server.protocol == 'vless') {
      try { query = Uri.parse(server.profile.split('#').first).queryParameters; } catch (_) { /* Odd link: use what we have. */ }
      features.add('sec:${(query['security'] ?? 'none').toLowerCase()}');
      features.add('net:${(query['type'] ?? 'tcp').toLowerCase()}');
      final sni = (query['sni'] ?? query['serverName'] ?? '').toLowerCase();
      if (sni.isNotEmpty) features.add('sni:$sni');
      final flow = (query['flow'] ?? '').toLowerCase();
      if (flow.isNotEmpty) features.add('flow:$flow');
    }
    final host = server.host.toLowerCase();
    final ip = InternetAddress.tryParse(host);
    if (ip != null) {
      if (ip.type == InternetAddressType.IPv4) {
        final b = ip.rawAddress;
        features.add('net24:${b[0]}.${b[1]}.${b[2]}');
      }
    } else {
      final labels = host.split('.');
      if (labels.length >= 2) features.add('dom:${labels.sublist(labels.length - 2).join('.')}');
    }
    return features;
  }

  /// How strongly a failed proxy check counts as evidence against the server's
  /// properties. A silent timeout fits a dead server as well as filtering, so it
  /// counts half; a reset, TLS error or refusal is an active failure and counts fully.
  static double failureEvidence(String? error) {
    const prefix = 'HTTPS через прокси:';
    if (error == null || !error.startsWith(prefix)) return 1.0;
    final kinds = error.substring(prefix.length).split('/').map((k) => k.trim()).where((k) => k.isNotEmpty).toList();
    return kinds.isNotEmpty && kinds.every((k) => k == 'TimeoutException') ? .5 : 1.0;
  }

  static bool _volatile(String feature) =>
      feature.startsWith('net24:') || feature.startsWith('dom:') || feature.startsWith('src:');

  static double _weight(String feature) {
    if (feature.startsWith('sni:')) return 1.0;
    if (feature.startsWith('dom:') || feature.startsWith('net24:')) return .8;
    if (feature.startsWith('sec:') || feature.startsWith('net:') || feature.startsWith('port:')) return .6;
    if (feature.startsWith('transport:')) return .6;
    if (feature.startsWith('flow:')) return .4;
    return .3; // proto, src
  }

  static double _decay(String feature, double updatedMs, DateTime now) {
    final hours = max(0.0, (now.millisecondsSinceEpoch - updatedMs) / 3600000);
    return pow(.5, hours / (_volatile(feature) ? volatileHalfLifeHours : stableHalfLifeHours)).toDouble();
  }

  /// Adds one outcome to every property of [server]. [weight] below 1 records weaker
  /// evidence, for example a silent timeout, which a dead server explains as well as filtering.
  void record(String network, VpnServer server, bool success, DateTime now, {double weight = 1.0}) {
    _add(network, featuresOf(server), success, now, weight);
  }

  /// TCP reachability says something about the address (its /24 or domain) but
  /// nothing about SNI, security or transport, so only those two properties learn from it.
  void recordEndpoint(String network, VpnServer server, bool reachable, DateTime now, {double weight = .5}) {
    _add(network, featuresOf(server).where((f) => f.startsWith('net24:') || f.startsWith('dom:')),
        reachable, now, weight);
  }

  void _add(String network, Iterable<String> features, bool success, DateTime now, double weight) {
    if (weight <= 0) return;
    final rows = _networks.putIfAbsent(network, () => {});
    for (final feature in features) {
      final row = rows[feature] ?? [0.0, 0.0, now.millisecondsSinceEpoch.toDouble()];
      final decay = _decay(feature, row[2], now);
      row[0] *= decay;
      row[1] *= decay;
      row[2] = now.millisecondsSinceEpoch.toDouble();
      row[success ? 0 : 1] += weight;
      rows[feature] = row;
    }
    _prune();
  }

  /// 0.5 with no evidence; above it for properties that worked on this network,
  /// below it for properties that failed. Evidence is shrunk toward 0.5, so a
  /// single result moves the score only a little. [favourReality] adds weak
  /// pseudo-evidence for `sec:reality` (used when SNI filtering was detected).
  double score(String network, VpnServer server, DateTime now, {bool favourReality = false}) {
    final rows = _networks[network];
    var weighted = 0.0, total = 0.0;
    for (final feature in featuresOf(server)) {
      var good = 0.0, bad = 0.0;
      final row = rows?[feature];
      if (row != null) {
        final decay = _decay(feature, row[2], now);
        good = row[0] * decay;
        bad = row[1] * decay;
      }
      if (favourReality && feature == 'sec:reality') good += 2;
      final seen = good + bad;
      if (seen <= 0) continue;
      final weight = _weight(feature) * min(1.0, seen / 4);
      weighted += weight * ((good + 1) / (seen + 2) - .5);
      total += weight;
    }
    return .5 + weighted / (1 + total);
  }

  void _prune() {
    for (final rows in _networks.values) {
      if (rows.length <= maxFeaturesPerNetwork) continue;
      // Single machines come and go every few hours; what a network filters is worth
      // keeping. Drop the oldest machine-level rows first, then the oldest of the rest.
      final oldest = rows.entries.toList()..sort((a, b) {
        final byKind = (_volatile(a.key) ? 0 : 1).compareTo(_volatile(b.key) ? 0 : 1);
        return byKind != 0 ? byKind : a.value[2].compareTo(b.value[2]);
      });
      for (final entry in oldest.take(rows.length - maxFeaturesPerNetwork)) { rows.remove(entry.key); }
    }
    if (_networks.length <= maxNetworks) return;
    double newest(Map<String, List<double>> rows) => rows.values.fold(0.0, (m, row) => max(m, row[2]));
    final stale = _networks.entries.toList()..sort((a, b) => newest(a.value).compareTo(newest(b.value)));
    for (final entry in stale.take(_networks.length - maxNetworks)) { _networks.remove(entry.key); }
  }

  Map<String, dynamic> toJson() => {
    for (final network in _networks.entries)
      network.key: {for (final row in network.value.entries) row.key: row.value},
  };
}
