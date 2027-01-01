import 'dart:convert';
import 'dart:math';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/adaptive_selector.dart';
import 'package:quiet_vpn/core/models.dart';
import 'package:quiet_vpn/core/network_context.dart';

// Reference implementations preserve the pre-index journal semantics.
bool workedRef(AdaptiveSelector m, VpnServer s, NetworkContext c, DateTime now) {
  if (c.ambiguous) return false;
  final clock = now.toUtc();
  final same = m.key(s, c.environmentKey), id = m.profileId(s);
  for (final row in m.journal.reversed) {
    if (row['profile'] != same) continue;
    final stamp = DateTime.tryParse(row['time']?.toString() ?? '');
    if (stamp == null) continue;
    final age = clock.difference(stamp.toUtc());
    if (age.isNegative || age >= const Duration(minutes: 10)) continue;
    if (row['outcome'] == 'verified' || row['outcome'] == 'usable') break;
    if (row['outcome'] == 'slow_or_unstable') {
        return false;
      }
  }
  final scopeId = crypto.sha256.convert(utf8.encode(c.sourceLearningScope)).toString();
  for (final row in m.journal.reversed) {
    if (row['profile'] != same && row['profileId'] != id) continue;
    final stamp = DateTime.tryParse(row['time']?.toString() ?? '');
    if (stamp == null) continue;
    final age = clock.difference(stamp.toUtc());
    if (age.isNegative || age >= const Duration(days: 7)) continue;
    final exact = row['profile'] == same;
    final sameScope = row['scopeId'] == scopeId || (row['scopeId'] == null && exact);
    if (sameScope &&
        row['outcome'] == 'slow_or_unstable' &&
        age < const Duration(minutes: 10)) {
      return false;
    }
    if (sameScope && (row['outcome'] == 'verified' || row['outcome'] == 'usable')) { return true; }
  }
  for (final proof in m.proven[id] ?? const <Map<String, dynamic>>[]) {
    final stamp = DateTime.tryParse(proof['time']?.toString() ?? '');
    if (stamp == null) continue;
    final age = clock.difference(stamp.toUtc());
    final sameScope = proof['scopeId'] == scopeId ||
        (proof['scopeId'] == null && proof['networkKey'] == same);
    if (!age.isNegative && age < const Duration(days: 7) && sameScope) { return true; }
  }
  return false;
}

double experienceRef(AdaptiveSelector m, VpnServer s, NetworkContext c, DateTime now) {
  if (c.ambiguous) return .5;
  final clock = now.toUtc();
  final same = m.key(s, c.environmentKey), id = m.profileId(s);
  var good = 0.0, bad = 0.0;
  for (final row in m.journal.reversed) {
    final exact = row['profile'] == same;
    if (!exact && row['profileId'] != id) continue;
    final stamp = DateTime.tryParse(row['time']?.toString() ?? '');
    if (stamp == null) continue;
    final age = clock.difference(stamp.toUtc());
    if (age.isNegative || age >= const Duration(days: 7)) continue;
    final sameScope = row['scopeId'] == crypto.sha256
        .convert(utf8.encode(c.sourceLearningScope)).toString() ||
        (row['scopeId'] == null && exact);
    if (!sameScope) continue;
    final weight = 1 / (1 + age.inHours / 24.0);
    switch (row['outcome']) {
      case 'verified':
      case 'usable':
        good += weight;
      case 'proxy_verified':
        good += weight * .4;
      case 'slow_or_unstable':
        bad += weight * .65;
      default:
        break;
    }
  }
  if (good == 0) {
    for (final proof in m.proven[id] ?? const <Map<String, dynamic>>[]) {
      final stamp = DateTime.tryParse(proof['time']?.toString() ?? '');
      if (stamp == null) continue;
      final age = clock.difference(stamp.toUtc());
      if (age.isNegative || age >= const Duration(days: 7)) continue;
      final scopeId = crypto.sha256
          .convert(utf8.encode(c.sourceLearningScope)).toString();
      final sameScope = proof['scopeId'] == scopeId ||
          (proof['scopeId'] == null && proof['networkKey'] == same);
      if (!sameScope) continue;
      good += 1 / (1 + age.inHours / 24.0);
    }
  }
  return (1 + good) / (2 + good + bad);
}

int priorityRef(AdaptiveSelector m, VpnServer s, NetworkContext c, DateTime now) {
  if (c.ambiguous) { return 0; }
  final id = m.key(s, c.environmentKey);
  for (final entry in m.journal.reversed) {
    if (entry['profile'] != id) continue;
    final stamp = DateTime.tryParse(entry['time']?.toString() ?? '');
    if (stamp == null) return 0;
    final age = now.toUtc().difference(stamp);
    if (age.isNegative) { return 0; }
    final outcome = entry['outcome'];
    if ((outcome == 'verified' || outcome == 'usable' || outcome == 'proxy_verified') &&
        age < const Duration(hours: 24)) { return 1; }
    if ((outcome == 'proxy_unconfirmed' || outcome == 'slow_or_unstable' || outcome == 'preflight_unreachable') &&
        age < const Duration(minutes: 10)) { return -1; }
    return 0;
  }
  return 0;
}

int speedRef(AdaptiveSelector m, VpnServer s, NetworkContext c, DateTime now) {
  if (c.ambiguous) return 0;
  final id = m.key(s, c.environmentKey);
  final clock = now.toUtc();
  for (final entry in m.journal.reversed) {
    if (entry['profile'] != id) continue;
    final stamp = DateTime.tryParse(entry['time']?.toString() ?? '');
    if (stamp == null || clock.isBefore(stamp) ||
        clock.difference(stamp) >= const Duration(hours: 24)) { return 0; }
    // Proxy-only HTTPS can screen a candidate, but it is not a full-tunnel
    // throughput measurement. Continue to the latest usable VPN sample instead.
    if (entry['outcome'] == 'proxy_verified') continue;
    if (entry['outcome'] != 'verified' && entry['outcome'] != 'usable') {
      return 0;
    }
    return max(0, (entry['bytesPerSecond'] as num?)?.toInt() ?? 0);
  }
  return 0;
}

void main() {
  final base = DateTime.utc(2026, 11, 30, 12);
  const outcomes = ['verified', 'usable', 'proxy_verified', 'proxy_unconfirmed',
    'unconfirmed', 'slow_or_unstable', 'preflight_unreachable',
    'network_uncertain', 'recovery_unconfirmed'];
  const ages = [0, 1, 5, 9, 10, 11, 30, 600, 1500, 3000, 10000, 12000];

  VpnServer serverOf(int i, int variant) => VpnServer(
    id: 's$i-$variant', name: '', country: '', countryCode: '',
    host: 'h$i.example', port: 443, transport: 'tcp',
    profile: 'vless://u$i@h$i.example:443#variant$variant',
    source: 'test', protocol: 'vless');

  test('indexed lookups equal original journal scans on randomized journals', () {
    final random = Random(11);
    var compared = 0;
    for (var trial = 0; trial < 250; trial++) {
      final model = AdaptiveSelector();
      final servers = [for (var i = 0; i < 1 + random.nextInt(5); i++)
        for (var v = 0; v < 2; v++) serverOf(i, v)];
      final contexts = [for (var n = 0; n < 1 + random.nextInt(3); n++)
        NetworkContext(type: random.nextBool() ? 'wifi' : 'mobile',
          session: 's$n', historyKey: 'k$n')];
      for (var r = 0; r < random.nextInt(60); r++) {
        model.record(servers[random.nextInt(servers.length)],
          contexts[random.nextInt(contexts.length)],
          outcomes[random.nextInt(outcomes.length)],
          speed: random.nextBool() ? 90000 : null, verifiedLatencyMs: 40);
      }
      for (final row in model.journal) {
        final roll = random.nextDouble();
        row['time'] = roll < .03 ? 'broken' : roll < .05 ? '' :
          base.subtract(Duration(minutes: ages[random.nextInt(ages.length)],
            seconds: random.nextInt(60) - 30)).toIso8601String();
        if (random.nextDouble() < .1) {
          row.remove('profileId');
        }
        if (random.nextDouble() < .1) {
          row['bytesPerSecond'] =
              [0, 5000, 90000][random.nextInt(3)];
        }
      }
      for (final proofs in model.proven.values) {
        for (final proof in proofs) {
          proof['time'] = base.subtract(Duration(hours: random.nextInt(200))).toIso8601String();
        }
      }
      for (var q = 0; q < 25; q++) {
        final s = servers[random.nextInt(servers.length)];
        final c = contexts[random.nextInt(contexts.length)];
        final now = base.add(Duration(minutes: [0, 3, 15, 200][random.nextInt(4)]));
        expect(model.workedBefore(s, c, now: now), workedRef(model, s, c, now),
          reason: 'workedBefore trial $trial');
        expect(model.experienceScore(s, c, now: now),
          closeTo(experienceRef(model, s, c, now), 1e-12),
          reason: 'experience trial $trial');
        expect(model.recentPriority(s, c, now: now), priorityRef(model, s, c, now),
          reason: 'priority trial $trial');
        expect(model.recentSpeed(s, c, now: now), speedRef(model, s, c, now),
          reason: 'speed trial $trial');
        compared++;
      }
    }
    expect(compared, 250 * 25);
  });

  test('the index follows journal append and clear operations', () {
    final model = AdaptiveSelector();
    const wifi = NetworkContext(type: 'wifi', session: 's', historyKey: 'k');
    final s = serverOf(1, 0);
    final now = DateTime.now().toUtc();
    expect(model.workedBefore(s, wifi, now: now), isFalse);
    model.journal.add({'time': now.toIso8601String(),
      'profile': model.key(s, wifi.environmentKey), 'profileId': model.profileId(s),
      'network': 'wifi', 'protocol': 'vless', 'outcome': 'verified'});
    expect(model.workedBefore(s, wifi, now: now), isTrue);
    expect(model.recentPriority(s, wifi, now: now), 1);
    model.journal.clear();
    expect(model.workedBefore(s, wifi, now: now), isFalse);
    expect(model.recentPriority(s, wifi, now: now), 0);
  });

  test('full journal lookups stay within the performance budget', () {
    final model = AdaptiveSelector();
    const wifi = NetworkContext(type: 'wifi', session: 's', historyKey: 'k');
    for (var i = 0; i < AdaptiveSelector.journalLimit; i++) {
      model.record(serverOf(i, 0), wifi, 'unconfirmed');
    }
    final watch = Stopwatch()..start();
    var verdicts = 0;
    for (var i = 0; i < AdaptiveSelector.journalLimit; i++) {
      final s = serverOf(i, 0);
      model.experienceScore(s, wifi);
      if (model.recentPriority(s, wifi) == -1) verdicts++;
      model.workedBefore(s, wifi);
      model.recentSpeed(s, wifi);
    }
    expect(verdicts, 0,
      reason: 'Unconfirmed outcomes are diagnostic only, not a retry penalty');
    expect(watch.elapsedMilliseconds, lessThan(1500));
  });
}