import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/adaptive_selector.dart';
import 'package:quiet_vpn/core/models.dart';
import 'package:quiet_vpn/core/network_context.dart';

void main() {
  test('indexed journal handles a full journal without repeated full scans', () {
    final selector = AdaptiveSelector();
    const network = NetworkContext(type: 'wifi', session: 'index-test');
    VpnServer server(int i) => VpnServer(
      id: 'index-$i', name: 'index-$i', country: '', countryCode: '',
      host: 'node-$i.example', port: 443, transport: 'tcp',
      profile: 'vless://uuid-$i@node-$i.example:443',
      source: 'index-test', protocol: 'vless',
    );

    for (var i = 0; i < AdaptiveSelector.journalLimit; i++) {
      selector.record(server(i), network, 'unconfirmed');
    }

    final watch = Stopwatch()..start();
    var deferred = 0;
    for (var i = 0; i < AdaptiveSelector.journalLimit; i++) {
      final candidate = server(i);
      selector.experienceScore(candidate, network);
      if (selector.recentPriority(candidate, network) == -1) deferred++;
      selector.workedBefore(candidate, network);
      selector.recentSpeed(candidate, network);
    }
    expect(deferred, AdaptiveSelector.journalLimit);
    expect(watch.elapsedMilliseconds, lessThan(1500));
  });

  test('index rebuilds after append and clear; timestamp edits invalidate parsed cache', () {
    final selector = AdaptiveSelector();
    const network = NetworkContext(type: 'wifi', session: 'index-mutation');
    const candidate = VpnServer(
      id: 'mutation', name: 'mutation', country: '', countryCode: '',
      host: 'mutation.example', port: 443, transport: 'tcp',
      profile: 'vless://mutation@mutation.example:443',
      source: 'test', protocol: 'vless',
    );
    final now = DateTime.utc(2026, 12, 15);
    expect(selector.workedBefore(candidate, network, now: now), isFalse);
    selector.record(candidate, network, 'verified', now: now);
    expect(selector.workedBefore(candidate, network, now: now), isTrue);
    selector.journal.last['time'] = now.subtract(const Duration(days: 8)).toIso8601String();
    expect(selector.workedBefore(candidate, network, now: now), isFalse);
    selector.journal.clear();
    expect(selector.recentPriority(candidate, network, now: now), 0);
  });
}
