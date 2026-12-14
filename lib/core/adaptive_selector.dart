import 'dart:convert';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'models.dart';
import 'network_context.dart';
import 'contextual_search.dart';
import 'feature_stats.dart';
import 'linear_model.dart';

/// Small on-device neural classifier: 18 inputs, 6 tanh units, sigmoid output.
/// Starts untrained; learns only from verified connections, not ICMP responses.
class AdaptiveSelector {
  /// Input is already ranked. Round-robin keeps one protocol from using all slots.
  static List<VpnServer> shortlist(List<VpnServer> ranked, {int limit = 6,
      Map<String, HealthResult>? health}) {
    if (health != null) {
      // TCP availability only ranks candidates; it cannot veto a real tunnel.
      final result = <VpnServer>[];
      int tier(VpnServer s) => health[s.id]?.state == Reachability.reachable ? 1
        : health[s.id]?.state == Reachability.unreachable ? -1 : 0;
      for (final value in [1, 0, -1]) {
        final group = ranked.where((s) => tier(s) == value).toList();
        result.addAll(shortlist(group, limit: limit - result.length));
        if (result.length >= limit) break;
      }
      return result;
    }
    final groups = <String, List<VpnServer>>{};
    for (final server in ranked) {
      groups.putIfAbsent(server.protocol, () => []).add(server);
    }
    final result = <VpnServer>[];
    for (var round = 0; result.length < limit; round++) {
      var added = false;
      for (final group in groups.values) {
        if (round < group.length && result.length < limit) {
          result.add(group[round]); added = true;
        }
      }
      if (!added) break;
    }
    return result;
  }
  AdaptiveSelector() {
    final random = Random(754);
    hidden = List.generate(6, (_) => List.generate(19, (_) => (random.nextDouble() - .5) * .2));
  }
  late List<List<double>> hidden;
  List<double> output = List.filled(7, 0);
  LinearModel model = LinearModel();
  final history = <String, List<int>>{};
  int samples = 0;
  final journal = <Map<String, dynamic>>[];
  /// Real system-VPN successes outlive the bounded 200-event diagnostics log.
  /// Keys are SHA-256 profile fingerprints, values carry no raw server secrets.
  final proven = <String, List<Map<String, dynamic>>>{};
  SourceReliability sourceReliability = SourceReliability();
  void record(VpnServer server, NetworkContext context, String outcome,
      {int? speed, int? verifiedLatencyMs, DateTime? now}) {
    final clock = (now ?? DateTime.now()).toUtc();
    journal.add({'time': clock.toIso8601String(),
      'profile': key(server, context.environmentKey), 'profileId': profileId(server), 'network': context.type,
      'protocol': server.protocol, 'outcome': outcome, 'bytesPerSecond': speed,
      'verifiedLatencyMs': verifiedLatencyMs});
    if (journal.length > 200) journal.removeAt(0);
    // Proxy-only and TCP preflight results never teach the system VPN policy.
    if (outcome == 'verified' || outcome == 'usable') {
      sourceReliability.observe(server, context, verifiedVpn:true, now:clock);
    } else if (outcome == 'unconfirmed' || outcome == 'slow_or_unstable') {
      sourceReliability.observe(server, context, verifiedVpn:false,
        attemptedButUnconfirmed:true, now:clock);
    }
    if (outcome == 'verified' || outcome == 'usable') {
      final id = profileId(server);
      final contexts = proven.putIfAbsent(id, () => []);
      contexts.removeWhere((e) => e['networkKey'] == key(server, context.environmentKey));
      contexts.insert(0, {
        'time': clock.toIso8601String(),
        'networkKey': key(server, context.environmentKey),
        'network': context.type,
        'verifiedLatencyMs': verifiedLatencyMs,
      });
      if (contexts.length > 3) contexts.removeRange(3, contexts.length);
      if (proven.length > 500) proven.remove(proven.keys.first);
    }
  }
  String key(VpnServer s, String network) => sha256.convert(utf8.encode('$network|${s.protocol}|${s.profile}')).toString();

  /// Network-independent hash: reuse knowledge when a server appears in a
  /// refreshed subscription or when mobile and Wi-Fi have different sessions.
  /// No keys, hosts, or credentials are written to the learning journal.
  String profileId(VpnServer s) => sha256.convert(utf8.encode(
      '${s.protocol}|${s.protocol == 'wireguard' ? s.profile.trim() : s.profile.split('#').first}')).toString();

  /// The history is evidence, not proof that a server works *now*.
  /// Only actual verified VPN connections count as previously working.
  bool workedBefore(VpnServer server, NetworkContext context, {DateTime? now}) {
    if (context.ambiguous) return false;
    final clock = (now ?? DateTime.now()).toUtc();
    final sameNetwork = key(server, context.environmentKey);
    final id = profileId(server);
    // A newer success on another network must not hide a recent failure here.
    // Only a subsequent confirmed VPN on this exact network clears the cooldown.
    for (final row in journal.reversed) {
      if (row['profile'] != sameNetwork) continue;
      final stamp = DateTime.tryParse(row['time']?.toString() ?? '');
      if (stamp == null) continue;
      final age = clock.difference(stamp.toUtc());
      if (age.isNegative || age >= const Duration(minutes: 10)) continue;
      if (row['outcome'] == 'verified' || row['outcome'] == 'usable') break;
      if (row['outcome'] == 'unconfirmed' || row['outcome'] == 'slow_or_unstable') return false;
    }
    for (final row in journal.reversed) {
      if (row['profile'] != sameNetwork && row['profileId'] != id) continue;
      final stamp = DateTime.tryParse(row['time']?.toString() ?? '');
      if (stamp == null) continue;
      final age = clock.difference(stamp.toUtc());
      if (age.isNegative || age >= const Duration(days: 7)) continue;
      if (row['profile'] == sameNetwork &&
          (row['outcome'] == 'unconfirmed' || row['outcome'] == 'slow_or_unstable') &&
          age < const Duration(minutes: 10)) { return false; }
      if (row['outcome'] == 'verified' || row['outcome'] == 'usable') { return true; }
    }
    // Recent TCP failures do not evict verified VPN results from long-lived
    // memory. A fresh negative on this network was handled above.
    for (final proof in proven[id] ?? const <Map<String, dynamic>>[]) {
      final stamp = DateTime.tryParse(proof['time']?.toString() ?? '');
      if (stamp == null) continue;
      final age = clock.difference(stamp.toUtc());
      if (!age.isNegative && age < const Duration(days: 7)) { return true; }
    }
    return false;
  }

  /// Smoothed, decaying success likelihood. A different network contributes
  /// weaker evidence; a TCP preflight and an interrupted probe contribute none.
  double experienceScore(VpnServer server, NetworkContext context, {DateTime? now}) {
    if (context.ambiguous) return .5;
    final clock = (now ?? DateTime.now()).toUtc();
    final sameNetwork = key(server, context.environmentKey);
    final id = profileId(server);
    var good = 0.0, bad = 0.0;
    for (final row in journal.reversed) {
      final exact = row['profile'] == sameNetwork;
      if (!exact && row['profileId'] != id) continue;
      final stamp = DateTime.tryParse(row['time']?.toString() ?? '');
      if (stamp == null) continue;
      final age = clock.difference(stamp.toUtc());
      if (age.isNegative || age >= const Duration(days: 7)) continue;
      final networkWeight = exact ? 1.0 : row['network'] == context.type ? .30 : .12;
      final ageWeight = 1 / (1 + age.inHours / 24.0);
      final weight = networkWeight * ageWeight;
      switch (row['outcome']) {
        case 'verified':
        case 'usable':
          good += weight;
        case 'proxy_verified':
          good += weight * .4; // HTTPS via proxy, not verified system TUN.
        case 'unconfirmed':
          bad += weight * .35; // A timeout is weak evidence under censorship.
        case 'slow_or_unstable':
          bad += weight * .65;
        default:
          break;
      }
    }
    if (good == 0) {
      // Diagnostics may have rolled over. Preserve a weaker memory of the
      // latest authenticated success without double-counting journal entries.
      for (final proof in proven[id] ?? const <Map<String, dynamic>>[]) {
        final stamp = DateTime.tryParse(proof['time']?.toString() ?? '');
        if (stamp == null) continue;
        final age = clock.difference(stamp.toUtc());
        if (age.isNegative || age >= const Duration(days: 7)) continue;
        final exact = proof['networkKey'] == sameNetwork;
        final weight = (exact ? 1.0 : proof['network'] == context.type ? .30 : .12) /
            (1 + age.inHours / 24.0);
        good += weight;
      }
    }
    return (1 + good) / (2 + good + bad);
  }
  /// Retry order is separate from neural training: an inconclusive probe is not
  /// a negative training label. Old results lose their scheduling preference.
  int recentPriority(VpnServer server, NetworkContext context, {DateTime? now}) {
    if (context.ambiguous) return 0;
    final id = key(server, context.environmentKey);
    final clock = now ?? DateTime.now().toUtc();
    for (final entry in journal.reversed) {
      if (entry['profile'] != id) continue;
      final stamp = DateTime.tryParse(entry['time']?.toString() ?? '');
      if (stamp == null) return 0;
      final age = clock.difference(stamp);
      if (age.isNegative) return 0;
      if ((entry['outcome'] == 'verified' || entry['outcome'] == 'usable' || entry['outcome'] == 'proxy_verified') && age < const Duration(hours: 24)) return 1;
      if ((entry['outcome'] == 'proxy_unconfirmed' || entry['outcome'] == 'unconfirmed' || entry['outcome'] == 'slow_or_unstable' || entry['outcome'] == 'preflight_unreachable') &&
          age < const Duration(minutes: 10)) { return -1; }
      return 0;
    }
    return 0;
  }
  int recentSpeed(VpnServer server, NetworkContext context, {DateTime? now}) {
    if (context.ambiguous) return 0;
    final id = key(server, context.environmentKey);
    final clock = now ?? DateTime.now().toUtc();
    for (final entry in journal.reversed) {
      if (entry['profile'] != id) continue;
      final stamp = DateTime.tryParse(entry['time']?.toString() ?? '');
      if (stamp == null || clock.isBefore(stamp) || clock.difference(stamp) >= const Duration(hours: 24)) return 0;
      if (entry['outcome'] != 'verified' && entry['outcome'] != 'usable' && entry['outcome'] != 'proxy_verified') return 0;
      return max(0, (entry['bytesPerSecond'] as num?)?.toInt() ?? 0);
    }
    return 0;
  }
  List<double> features(VpnServer s, String network, int? latency, {NetworkContext? context}) {
    final h = history[key(s, context?.environmentKey ?? network)] ?? [0, 0];
    return [s.protocol == 'wireguard' ? 1 : 0, s.protocol == 'vless' ? 1 : 0,
      s.protocol == 'shadowsocks' ? 1 : 0, network == 'wifi' ? 1 : 0,
      network == 'mobile' ? 1 : 0, latency == null ? 0 : 1 / (1 + latency / 200),
      (h[0] + 1) / (h[1] + 2), min(h[1], 10) / 10, ...(context ?? NetworkContext(type: network)).features];
  }
  List<double> _activation(List<double> x) => hidden.map((w) {
    var z = w.last;
    for (var i = 0; i < 18; i++) { z += w[i] * x[i]; }
    final e = exp(2 * z.clamp(-15, 15));
    return (e - 1) / (e + 1);
  }).toList();
  double predict(List<double> x) {
    final h = _activation(x);
    var z = output.last;
    for (var j = 0; j < 6; j++) { z += output[j] * h[j]; }
    return 1 / (1 + exp(-z.clamp(-30, 30)));
  }
  /// Sparse server-property features, crossed with the current network class.
  Map<int, double> _vector(VpnServer s, String network, int? latency, {NetworkContext? context}) {
    final networkClass = network == 'mobile' ? 'mobile' : network == 'wifi' ? 'wifi' : 'other';
    final tokens = FeatureStats.featuresOf(s);
    final country = s.countryCode.trim().toUpperCase();
    if (country.length == 2 && RegExp(r'^[A-Z]{2}
  void observe(VpnServer s, String network, int? latency, {required bool success, NetworkContext? context, double? reward}) {
    final target = (reward ?? (success ? 1 : 0)).clamp(0, 1).toDouble();
    model.train(_vector(s, network, latency, context: context), target);
    final x = features(s, network, latency, context: context);
    for (var step = 0; step < 4; step++) {
      final h = _activation(x), old = List<double>.from(output);
      final error = predict(x) - (reward ?? (success ? 1 : 0)).clamp(0, 1);
      for (var j = 0; j < 6; j++) {
        final delta = error * old[j] * (1 - h[j] * h[j]);
        for (var i = 0; i < 18; i++) { hidden[j][i] -= .08 * delta * x[i]; }
        hidden[j][18] -= .08 * delta;
        output[j] -= .08 * error * h[j];
      }
      output[6] -= .08 * error;
    }
    final id = key(s, context?.environmentKey ?? network), h = history.putIfAbsent(key(s, context?.environmentKey ?? network), () => [0, 0]);
    h[0] += success ? 1 : 0; h[1]++; samples++;
    if (history.length > 500) history.remove(history.keys.firstWhere((k) => k != id));
  }
  String encode() => jsonEncode({'version': 3, 'journal': journal, 'model': model.toJson(),
    'history': history, 'samples': samples, 'proven': proven,
    'sourceReliability': sourceReliability.encode()});
  static AdaptiveSelector decode(String? raw) {
    final model = AdaptiveSelector();
    if (raw == null) return model;
    try {
      final j = jsonDecode(raw) as Map;
      final version = j['version'];
      if (version != 2 && version != 3) return model;
      LinearModel? restored;
      if (version == 3) {
        restored = LinearModel.fromJson(j['model']);
        if (restored == null) return model;
      }
      List<List<double>>? h;
      List<double>? o;
      if (version == 2) {
        h = (j['hidden'] as List).map((r) => (r as List).map((n) => (n as num).toDouble()).toList()).toList();
        o = (j['output'] as List).map((n) => (n as num).toDouble()).toList();
        if (h.length != 6 || h.any((r) => r.length != 19) || o.length != 7 || [...h.expand((r) => r), ...o].any((v) => !v.isFinite)) return model;
      }
      final records = Map<String, dynamic>.from(j['history'] as Map);
      if (records.length > 1000) return model;
      final parsed = records.map((k, v) => MapEntry(k, (v as List).cast<int>()));
      if (parsed.values.any((r) => r.length != 2 || r[0] < 0 || r[1] < r[0])) return model;
      final entries = j['journal'];
      if (entries is List && entries.length <= 1000) {
        for (final entry in entries) {
          if (entry is! Map || entry.keys.any((key) => key is! String)) continue;
          final row = Map<String, dynamic>.from(entry);
          if (row['time'] is! String || DateTime.tryParse(row['time'] as String) == null ||
              row['profile'] is! String || row['network'] is! String ||
              row['protocol'] is! String || row['outcome'] is! String) { continue; }
          var valid = true;
          for (final field in ['bytesPerSecond', 'verifiedLatencyMs']) {
            final value = row[field];
            if (value != null && (value is! num || !value.isFinite || value < 0)) {
              valid = false;
            }
          }
          if (valid) model.journal.add(row);
        }
      }
      final proofs = j['proven'];
      if (proofs is Map && proofs.length <= 800) {
        for (final entry in proofs.entries) {
          if (entry.key is! String || (entry.key as String).length != 64 ||
              entry.value is! List || (entry.value as List).length > 3) { continue; }
          final items = <Map<String, dynamic>>[];
          for (final row in entry.value as List) {
            if (row is! Map) continue;
            final parsed = Map<String, dynamic>.from(row);
            if (parsed['networkKey'] is! String || parsed['time'] is! String ||
                parsed['network'] is! String ||
                DateTime.tryParse(parsed['time'] as String) == null) { continue; }
            items.add(parsed);
          }
          if (items.isNotEmpty) model.proven[entry.key as String] = items;
        }
      }
      model.sourceReliability = SourceReliability.decode(j['sourceReliability']);
      if (version == 2) { model.hidden = h!; model.output = o!; }
      model.model = restored ?? LinearModel();
      model.history.addAll(parsed); model.samples = j['samples'] as int;
    } catch (_) { return AdaptiveSelector(); }
    return model;
  }
}

).hasMatch(country)) tokens.add('cc:$country');
    final scale = 1 / sqrt(tokens.length * 2);
    final x = <int, double>{};
    void put(String token, double value) {
      final index = LinearModel.index(token);
      x[index] = (x[index] ?? 0) + value;
    }
    for (final token in tokens) {
      put(token, scale);
      put('$networkClass|$token', scale);
    }
    final h = history[key(s, context?.environmentKey ?? network)] ?? const [0, 0];
    put('num:lat', latency == null ? 0 : 1 / (1 + latency / 200));
    put('num:hist', (h[0] + 1) / (h[1] + 2) - .5);
    put('num:histn', min(h[1], 10) / 10);
    final numbers = (context ?? NetworkContext(type: network)).features;
    for (var i = 0; i < numbers.length; i++) { put('ctx:$i', numbers[i]); }
    return x;
  }

  double score(VpnServer s, String network, int? latency, {NetworkContext? context}) {
    final latencyTerm = latency == null ? 0.0 : 1 / (1 + latency / 200);
    final learned = model.predict(_vector(s, network, latency, context: context));
    final h = history[key(s, context?.environmentKey ?? network)] ?? const [0, 0];
    final historyRatio = (h[0] + 1) / (h[1] + 2);
    return .65 * learned + .25 * historyRatio + .1 * latencyTerm;
  }
  void observe(VpnServer s, String network, int? latency, {required bool success, NetworkContext? context, double? reward}) {
    final x = features(s, network, latency, context: context);
    for (var step = 0; step < 4; step++) {
      final h = _activation(x), old = List<double>.from(output);
      final error = predict(x) - (reward ?? (success ? 1 : 0)).clamp(0, 1);
      for (var j = 0; j < 6; j++) {
        final delta = error * old[j] * (1 - h[j] * h[j]);
        for (var i = 0; i < 18; i++) { hidden[j][i] -= .08 * delta * x[i]; }
        hidden[j][18] -= .08 * delta;
        output[j] -= .08 * error * h[j];
      }
      output[6] -= .08 * error;
    }
    final id = key(s, context?.environmentKey ?? network), h = history.putIfAbsent(key(s, context?.environmentKey ?? network), () => [0, 0]);
    h[0] += success ? 1 : 0; h[1]++; samples++;
    if (history.length > 500) history.remove(history.keys.firstWhere((k) => k != id));
  }
  String encode() => jsonEncode({'version': 2, 'journal': journal, 'hidden': hidden,
    'output': output, 'history': history, 'samples': samples, 'proven': proven,
    'sourceReliability': sourceReliability.encode()});
  static AdaptiveSelector decode(String? raw) {
    final model = AdaptiveSelector();
    if (raw == null) return model;
    try {
      final j = jsonDecode(raw) as Map;
      if (j['version'] != 2) return model;
      final h = (j['hidden'] as List).map((r) => (r as List).map((n) => (n as num).toDouble()).toList()).toList();
      final o = (j['output'] as List).map((n) => (n as num).toDouble()).toList();
      if (h.length != 6 || h.any((r) => r.length != 19) || o.length != 7 || [...h.expand((r) => r), ...o].any((v) => !v.isFinite)) return model;
      final records = Map<String, dynamic>.from(j['history'] as Map);
      if (records.length > 500) return model;
      final parsed = records.map((k, v) => MapEntry(k, (v as List).cast<int>()));
      if (parsed.values.any((r) => r.length != 2 || r[0] < 0 || r[1] < r[0])) return model;
      final entries = j['journal'];
      if (entries is List && entries.length <= 200) {
        for (final entry in entries) {
          if (entry is! Map || entry.keys.any((key) => key is! String)) continue;
          final row = Map<String, dynamic>.from(entry);
          if (row['time'] is! String || DateTime.tryParse(row['time'] as String) == null ||
              row['profile'] is! String || row['network'] is! String ||
              row['protocol'] is! String || row['outcome'] is! String) { continue; }
          var valid = true;
          for (final field in ['bytesPerSecond', 'verifiedLatencyMs']) {
            final value = row[field];
            if (value != null && (value is! num || !value.isFinite || value < 0)) {
              valid = false;
            }
          }
          if (valid) model.journal.add(row);
        }
      }
      final proofs = j['proven'];
      if (proofs is Map && proofs.length <= 500) {
        for (final entry in proofs.entries) {
          if (entry.key is! String || (entry.key as String).length != 64 ||
              entry.value is! List || (entry.value as List).length > 3) { continue; }
          final items = <Map<String, dynamic>>[];
          for (final row in entry.value as List) {
            if (row is! Map) continue;
            final parsed = Map<String, dynamic>.from(row);
            if (parsed['networkKey'] is! String || parsed['time'] is! String ||
                parsed['network'] is! String ||
                DateTime.tryParse(parsed['time'] as String) == null) { continue; }
            items.add(parsed);
          }
          if (items.isNotEmpty) model.proven[entry.key as String] = items;
        }
      }
      model.sourceReliability = SourceReliability.decode(j['sourceReliability']);
      model.hidden = h; model.output = o; model.history.addAll(parsed); model.samples = j['samples'] as int;
    } catch (_) { return AdaptiveSelector(); }
    return model;
  }
}

