import 'dart:convert';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'models.dart';
import 'network_context.dart';
import 'contextual_search.dart';
import 'feature_stats.dart';
import 'neural_model.dart';

/// Local online model learns expected connection quality from hashed server properties.
/// It starts neutral and learns only from confirmed connection outcomes.
class AdaptiveSelector {
  static const journalLimit = 1000, historyLimit = 1000, provenLimit = 800;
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
  AdaptiveSelector();
  static const scopeModelLimit = 128;
  /// A small global model is retained as a weak prior; local models learn only
  /// from outcomes observed in their durable Wi-Fi/carrier scope.
  NeuralModel model = NeuralModel();
  final scopeModels = <String, NeuralModel>{};

  NeuralModel _modelFor(NetworkContext context) {
    final scope = _learningScopeId(context);
    final existing = scopeModels[scope];
    if (existing != null) {
      // Map insertion order is the persisted LRU order. Refresh a scope when
      // it is used so an active network is not evicted by a new network.
      scopeModels.remove(scope);
      scopeModels[scope] = existing;
      return existing;
    }
    // Do not copy shared weights into the local posterior: that would make
    // old cross-network evidence a full-strength starting point. The shared
    // model is blended separately as a small prior during scoring.
    final created = NeuralModel();
    scopeModels[scope] = created;
    if (scopeModels.length > scopeModelLimit) {
      final oldest = scopeModels.keys.firstWhere((key) => key != scope);
      scopeModels.remove(oldest);
    }
    return created;
  }
  final history = <String, List<int>>{};
  int samples = 0;
  final journal = <Map<String, dynamic>>[];
  /// Real system-VPN successes outlive the bounded 200-event diagnostics log.
  /// Keys are SHA-256 profile fingerprints, values carry no raw server secrets.
  final proven = <String, List<Map<String, dynamic>>>{};
  // Index journal rows by profile/network so ranking does not rescan all 1,000 events
  // for every candidate. Rows remain mutable for compatibility with persisted tests.
  final _byProfile = <String, List<Map<String, dynamic>>>{};
  final _byId = <String, List<Map<String, dynamic>>>{};
  final _seq = Expando<int>('journal-seq');
  final _stamps = Expando<({String? raw, DateTime? value})>('journal-stamp');
  int _indexedCount = -1;
  Map<String, dynamic>? _indexedLast;

  void _syncJournalIndex() {
    if (journal.length == _indexedCount &&
        (journal.isEmpty ? _indexedLast == null : identical(journal.last, _indexedLast))) {
      return;
    }
    _byProfile.clear();
    _byId.clear();
    var sequence = 0;
    for (final row in journal) {
      _seq[row] = sequence++;
      final profile = row['profile'], id = row['profileId'];
      if (profile is String) (_byProfile[profile] ??= []).add(row);
      if (id is String) (_byId[id] ??= []).add(row);
    }
    _indexedCount = journal.length;
    _indexedLast = journal.isEmpty ? null : journal.last;
  }

  DateTime? _journalStamp(Map<String, dynamic> row) {
    final raw = row['time']?.toString();
    final cached = _stamps[row];
    if (cached != null && cached.raw == raw) return cached.value;
    final parsed = DateTime.tryParse(raw ?? '');
    _stamps[row] = (raw: raw, value: parsed);
    return parsed;
  }

  Iterable<Map<String, dynamic>> _profileRows(String profile) sync* {
    _syncJournalIndex();
    final rows = _byProfile[profile];
    if (rows == null) return;
    for (var i = rows.length - 1; i >= 0; i--) {
      yield rows[i];
    }
  }

  List<Map<String, dynamic>> _relatedRows(String profile, String id) {
    _syncJournalIndex();
    final rows = <Map<String, dynamic>>{...? _byId[id], ...? _byProfile[profile]}.toList();
    rows.sort((a, b) => (_seq[b] ?? 0).compareTo(_seq[a] ?? 0));
    return rows;
  }

  SourceReliability sourceReliability = SourceReliability();
  void record(VpnServer server, NetworkContext context, String outcome,
      {int? speed, int? verifiedLatencyMs, DateTime? now}) {
    final clock = (now ?? DateTime.now()).toUtc();
    final scopeId = _learningScopeId(context);
    journal.add({'time': clock.toIso8601String(),
      'profile': key(server, context.environmentKey), 'profileId': profileId(server),
      'scopeId': scopeId, 'network': context.type,
      'protocol': server.protocol, 'outcome': outcome, 'bytesPerSecond': speed,
      'verifiedLatencyMs': verifiedLatencyMs});
    while (journal.length > journalLimit) { journal.removeAt(0); }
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
        'scopeId': scopeId,
        'network': context.type,
        'verifiedLatencyMs': verifiedLatencyMs,
      });
      if (contexts.length > 3) { contexts.removeRange(3, contexts.length); }
      if (proven.length > provenLimit) { proven.remove(proven.keys.first); }
    }
  }
  String key(VpnServer s, String network) => sha256.convert(utf8.encode('$network|${s.protocol}|${s.profile}')).toString();

  /// Persist only a one-way scope token; this lets proven history survive a
  /// reconnect without allowing a Wi-Fi success to become a mobile priority.
  String _learningScopeId(NetworkContext context) =>
      sha256.convert(utf8.encode(context.sourceLearningScope)).toString();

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
    for (final row in _profileRows(sameNetwork)) {
      final stamp = _journalStamp(row);
      if (stamp == null) continue;
      final age = clock.difference(stamp.toUtc());
      if (age.isNegative || age >= const Duration(minutes: 10)) { continue; }
      if (row['outcome'] == 'verified' || row['outcome'] == 'usable') break;
      if (row['outcome'] == 'unconfirmed' || row['outcome'] == 'slow_or_unstable') return false;
    }
    final scopeId = _learningScopeId(context);
    for (final row in _relatedRows(sameNetwork, id)) {
      final stamp = _journalStamp(row);
      if (stamp == null) continue;
      final age = clock.difference(stamp.toUtc());
      if (age.isNegative || age >= const Duration(days: 7)) { continue; }
      final exactNetwork = row['profile'] == sameNetwork;
      final sameScope = row['scopeId'] == scopeId ||
          (row['scopeId'] == null && exactNetwork); // legacy journal migration
      if (sameScope &&
          (row['outcome'] == 'unconfirmed' || row['outcome'] == 'slow_or_unstable') &&
          age < const Duration(minutes: 10)) { return false; }
      // Only a verified result from this learning scope may receive the
      // historical-first scheduling priority. Other scopes remain weak
      // ranking evidence in experienceScore(), never a proof of availability.
      if (sameScope && (row['outcome'] == 'verified' || row['outcome'] == 'usable')) {
        return true;
      }
    }
    // Recent TCP failures do not evict verified VPN results from long-lived
    // memory. A fresh negative on this network was handled above.
    for (final proof in proven[id] ?? const <Map<String, dynamic>>[]) {
      final stamp = DateTime.tryParse(proof['time']?.toString() ?? '');
      if (stamp == null) continue;
      final age = clock.difference(stamp.toUtc());
      final sameScope = proof['scopeId'] == scopeId ||
          (proof['scopeId'] == null && proof['networkKey'] == sameNetwork);
      if (!age.isNegative && age < const Duration(days: 7) && sameScope) { return true; }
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
    for (final row in _relatedRows(sameNetwork, id)) {
      final exact = row['profile'] == sameNetwork;
      final stamp = _journalStamp(row);
      if (stamp == null) continue;
      final age = clock.difference(stamp.toUtc());
      if (age.isNegative || age >= const Duration(days: 7)) { continue; }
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
        if (age.isNegative || age >= const Duration(days: 7)) { continue; }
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
    for (final entry in _profileRows(id)) {
      final stamp = _journalStamp(entry);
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
  /// Conservative throughput forecast from recent, full-system-VPN samples on
  /// this exact network. Proxy-only HTTPS measurements are deliberately excluded:
  /// they are useful for screening but can overstate real TUN performance.
  ({int median, int lowerBound, double stability, double confidence, int samples})
      speedForecast(VpnServer server, NetworkContext context, {DateTime? now}) {
    if (context.ambiguous) {
      return (median:0, lowerBound:0, stability:0, confidence:0, samples:0);
    }
    final clock = (now ?? DateTime.now()).toUtc();
    final id = key(server, context.environmentKey);
    final speeds = <int>[];
    for (final row in _profileRows(id)) {
      if (row['profile'] != id) continue;
      if (row['outcome'] != 'verified' && row['outcome'] != 'usable') continue;
      final stamp = _journalStamp(row);
      if (stamp == null) continue;
      final age = clock.difference(stamp.toUtc());
      if (age.isNegative || age >= const Duration(days:7)) continue;
      final speed = (row['bytesPerSecond'] as num?)?.toInt() ?? 0;
      if (speed > 0) speeds.add(speed);
      if (speeds.length >= 5) break;
    }
    if (speeds.isEmpty) {
      return (median:0, lowerBound:0, stability:0, confidence:0, samples:0);
    }
    final sorted = [...speeds]..sort();
    final median = sorted[sorted.length ~/ 2];
    final lowerBound = sorted[((sorted.length - 1) * .25).floor()];
    final stability = sorted.first / max(1, sorted.last);
    return (median:median, lowerBound:lowerBound, stability:stability,
      confidence:min(1.0, sorted.length / 3).toDouble(), samples:sorted.length);
  }

  int recentSpeed(VpnServer server, NetworkContext context, {DateTime? now}) {
    if (context.ambiguous) return 0;
    final id = key(server, context.environmentKey);
    final clock = now ?? DateTime.now().toUtc();
    for (final entry in _profileRows(id)) {
      final stamp = _journalStamp(entry);
      if (stamp == null || clock.isBefore(stamp) || clock.difference(stamp) >= const Duration(hours: 24)) return 0;
      if (entry['outcome'] == 'proxy_verified') continue;
      if (entry['outcome'] != 'verified' && entry['outcome'] != 'usable') return 0;
      return max(0, (entry['bytesPerSecond'] as num?)?.toInt() ?? 0);
    }
    return 0;
  }
  /// Sparse server-property features, crossed with the current network class.
  Map<int, double> _vector(VpnServer s, String network, int? latency, {NetworkContext? context}) {
    final networkClass = network == 'mobile' ? 'mobile' : network == 'wifi' ? 'wifi' : 'other';
    final tokens = FeatureStats.featuresOf(s);
    final country = s.countryCode.trim().toUpperCase();
    if (country.length == 2 && RegExp(r'^[A-Z]{2}$').hasMatch(country)) tokens.add('cc:$country');
    final scale = 1 / sqrt(tokens.length * 2);
    final x = <int, double>{};
    void put(String token, double value) {
      final index = NeuralModel.index(token);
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

  /// Confidence of the local network model, independent of global sample count.
  /// Five distinct outcome observations saturate local-model trust.
  double scopeModelConfidence(NetworkContext context) {
    final local = scopeModels[_learningScopeId(context)];
    return local == null ? 0.0 : min(1.0, local.trainingSamples / 5).toDouble();
  }

  double score(VpnServer s, String network, int? latency, {NetworkContext? context}) {
    final latencyTerm = latency == null ? 0.0 : 1 / (1 + latency / 200);
    final vector = _vector(s, network, latency, context: context);
    final scope = context == null ? null : _learningScopeId(context);
    final local = scope == null ? null : scopeModels.remove(scope);
    if (local != null) scopeModels[scope!] = local;
    final sharedPrior = model.predict(vector);
    // Do not let one result on a newly encountered Wi-Fi/carrier scope make
    // its local neural model dominate ranking. Retain the old weights, but
    // ramp their influence from neutral to 85% over five local observations.
    final localWeight = local == null ? 0.0 : .85 * min(1.0, local.trainingSamples / 5);
    final learned = (.85 - localWeight) * .5 +
        localWeight * (local?.predict(vector) ?? .5) + .15 * sharedPrior;
    final h = history[key(s, context?.environmentKey ?? network)] ?? const [0, 0];
    final historyRatio = (h[0] + 1) / (h[1] + 2);
    return .65 * learned + .25 * historyRatio + .1 * latencyTerm;
  }

  /// A server-attributed VPN outcome trains the property model with quality in [0, 1].
  void observe(VpnServer s, String network, int? latency, {required bool success, NetworkContext? context, double? reward}) {
    final target = (reward ?? (success ? 1 : 0)).clamp(0, 1).toDouble();
    final vector = _vector(s, network, latency, context: context);
    // Keep a deliberately weak pooled prior across network scopes. Its
    // influence in score() is capped at 15%; each Wi-Fi band/carrier still
    // learns its own posterior independently below. Without this update the
    // shared prior remains at random initialization for all contextual samples.
    model.train(vector, target, steps: 1, rate: .02);
    if (context == null) {
      // Legacy context-free observations already contributed to the pooled prior.
    } else {
      _modelFor(context).train(vector, target);
    }
    final id = key(s, context?.environmentKey ?? network);
    final h = history.putIfAbsent(id, () => [0, 0]);
    h[0] += success ? 1 : 0;
    h[1]++;
    samples++;
    if (history.length > historyLimit) {
      history.remove(history.keys.firstWhere((k) => k != id));
    }
  }
  String encode() => jsonEncode({'version': 5, 'journal': journal, 'model': model.toJson(),
    'scopeModels': {for (final entry in scopeModels.entries) entry.key: entry.value.toJson()},
    'history': history, 'samples': samples, 'proven': proven,
    'sourceReliability': sourceReliability.encode()});

  /// Version 2 files retain their journal and proofs, but legacy dense weights
  /// cannot be mapped to sparse feature weights, so the new model starts neutral.
  static AdaptiveSelector decode(String? raw) {
    final selector = AdaptiveSelector();
    if (raw == null) return selector;
    try {
      final j = jsonDecode(raw) as Map;
      final version = j['version'];
      if (version != 2 && version != 3 && version != 4 && version != 5) return selector;
      NeuralModel? restored;
      if (version == 4 || version == 5) {
        // A damaged model must not erase independently validated connection
        // evidence. Fall back to a cold model and keep the journal/proofs.
        restored = NeuralModel.fromJson(j['model']);
      } else if (version == 2) {
        // Validate the legacy dense network before retaining its journal.
        final oldHidden = (j['hidden'] as List).map((r) =>
            (r as List).map((n) => (n as num).toDouble()).toList()).toList();
        final oldOutput = (j['output'] as List).map((n) => (n as num).toDouble()).toList();
        if (oldHidden.length != 6 || oldHidden.any((r) => r.length != 19) ||
            oldOutput.length != 7 ||
            [...oldHidden.expand((r) => r), ...oldOutput].any((v) => !v.isFinite)) {
          return selector;
        }
      }
      final records = Map<String, dynamic>.from(j['history'] as Map);
      if (records.length > historyLimit) return selector;
      final parsed = records.map((k, v) => MapEntry(k, (v as List).cast<int>()));
      if (parsed.values.any((r) => r.length != 2 || r[0] < 0 || r[1] < r[0])) return selector;
      final entries = j['journal'];
      if (entries is List && entries.length <= journalLimit) {
        for (final entry in entries) {
          if (entry is! Map || entry.keys.any((key) => key is! String)) { continue; }
          final row = Map<String, dynamic>.from(entry);
          if (row['time'] is! String || DateTime.tryParse(row['time'] as String) == null ||
              row['profile'] is! String || row['network'] is! String ||
              row['protocol'] is! String || row['outcome'] is! String) { continue; }
          var valid = true;
          for (final field in ['bytesPerSecond', 'verifiedLatencyMs']) {
            final value = row[field];
            if (value != null && (value is! num || !value.isFinite || value < 0)) valid = false;
          }
          if (valid) selector.journal.add(row);
        }
      }
      final proofs = j['proven'];
      if (proofs is Map && proofs.length <= provenLimit) {
        for (final entry in proofs.entries) {
          if (entry.key is! String || (entry.key as String).length != 64 ||
              entry.value is! List || (entry.value as List).length > 3) { continue; }
          final items = <Map<String, dynamic>>[];
          for (final row in entry.value as List) {
            if (row is! Map) { continue; }
            final parsedRow = Map<String, dynamic>.from(row);
            if (parsedRow['networkKey'] is! String || parsedRow['time'] is! String ||
                parsedRow['network'] is! String ||
                DateTime.tryParse(parsedRow['time'] as String) == null) { continue; }
            items.add(parsedRow);
          }
          if (items.isNotEmpty) selector.proven[entry.key as String] = items;
        }
      }
      selector.sourceReliability = SourceReliability.decode(j['sourceReliability']);
      selector.model = restored ?? NeuralModel();
      final scoped = j['scopeModels'];
      if (version == 5 && scoped is Map) {
        // Keep the newest LRU scopes if a persisted store exceeds the current
        // cap. An oversized scope map must not reset every local model.
        final entries = scoped.entries.toList();
        final start = entries.length > scopeModelLimit
            ? entries.length - scopeModelLimit : 0;
        for (final entry in entries.skip(start)) {
          if (entry.key is! String || (entry.key as String).isEmpty ||
              (entry.key as String).length > 256) {
            continue;
          }
          final storedKey = entry.key as String;
          // Version-5 builds before this migration stored raw sourceLearningScope
          // strings (including mobile operator/SIM codes). Hash them on load so
          // new writes never persist those identifiers in map keys.
          final scopeKey = RegExp(r'^[0-9a-f]{64}
        }
      }
      selector.history.addAll(parsed);
      // Samples describe the restored weights, not the retained journal.
      // Do not claim training progress when the serialized model was rejected.
      final sampleCount = j['samples'];
      selector.samples = (version == 4 || version == 5) && restored != null &&
          sampleCount is int && sampleCount >= 0 ? sampleCount : 0;
    } catch (_) {
      return AdaptiveSelector();
    }
    return selector;
  }
}
).hasMatch(storedKey)
              ? storedKey
              : sha256.convert(utf8.encode(storedKey)).toString();
          final local = NeuralModel.fromJson(entry.value);
          if (local != null) {
            selector.scopeModels.remove(scopeKey);
            selector.scopeModels[scopeKey] = local;
          }
        }
      }
      selector.history.addAll(parsed);
      // Samples describe the restored weights, not the retained journal.
      // Do not claim training progress when the serialized model was rejected.
      final sampleCount = j['samples'];
      selector.samples = (version == 4 || version == 5) && restored != null &&
          sampleCount is int && sampleCount >= 0 ? sampleCount : 0;
    } catch (_) {
      return AdaptiveSelector();
    }
    return selector;
  }
}
