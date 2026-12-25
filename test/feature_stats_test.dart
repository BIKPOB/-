import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/feature_stats.dart';
import 'package:quiet_vpn/core/models.dart';
import 'package:quiet_vpn/core/network_context.dart';

VpnServer vless(String id, String host, {int port = 443, String source = 'test',
    String query = 'security=reality&type=tcp&sni=www.example.com&flow=xtls-rprx-vision'}) =>
  VpnServer(id: id, name: '', country: '', countryCode: '', host: host, port: port, transport: 'tcp',
    profile: 'vless://12345678-1234-1234-1234-123456789abc@$host:$port?$query', source: source, protocol: 'vless');
VpnServer shadow(String id, String host, {int port = 8388, String source = 'other', String transport = 'tcp'}) =>
  VpnServer(id: id, name: '', country: '', countryCode: '', host: host, port: port, transport: transport,
    profile: 'ss://YWVzLTI1Ni1nY206cGFzcw@$host:$port', source: source, protocol: 'shadowsocks');
final t0 = DateTime.utc(2026, 11, 30);

void main() {
  test('properties are read from the link, a /24 for literal IPv4 and a domain otherwise', () {
    final byIp = FeatureStats.featuresOf(vless('a', '203.0.113.7'));
    expect(byIp, containsAll(['proto:vless', 'port:443', 'src:test', 'sec:reality', 'net:tcp',
      'sni:www.example.com', 'flow:xtls-rprx-vision', 'net24:203.0.113']));
    final byName = FeatureStats.featuresOf(vless('b', 'node.Example.com'));
    expect(byName, contains('dom:example.com'));
    expect(byName.any((f) => f.startsWith('net24:')), isFalse);
    final ss = FeatureStats.featuresOf(shadow('c', '198.51.100.9'));
    expect(ss, containsAll(['proto:shadowsocks', 'port:8388', 'src:other', 'net24:198.51.100']));
    expect(ss.any((f) => f.startsWith('sec:') || f.startsWith('sni:')), isFalse);
  });

  test('transport evidence generalizes across protocols on the same network', () {
    final failedWireGuardUdp = VpnServer(id: 'wg-failed', name: '', country: '',
      countryCode: '--', host: '203.0.113.7', port: 51820, transport: 'udp',
      source: 'wg-source', protocol: 'wireguard', profile: '[Interface]');
    final stats = FeatureStats()
      ..record('wifi', failedWireGuardUdp, false, t0);
    final udpCandidate = shadow('ss-udp', 'node.example.net', transport: 'udp');
    final tcpCandidate = shadow('ss-tcp', 'other.example.org', transport: 'tcp');
    expect(FeatureStats.featuresOf(failedWireGuardUdp), contains('transport:udp'));
    expect(stats.score('wifi', udpCandidate, t0),
      lessThan(stats.score('wifi', tcpCandidate, t0)),
      reason: 'A measured UDP transport failure should inform other UDP candidates, not TCP');
  });

  test('property learning persists by durable Wi-Fi and mobile scopes', () {
    final server = vless('scope', '203.0.113.7');
    final stats = FeatureStats();
    const wifi24 = NetworkContext(type:'wifi', session:'boot-a', historyKey:'router-a', wifiMhz:2412);
    const wifi24Reconnect = NetworkContext(type:'wifi', session:'boot-b', historyKey:'router-a', wifiMhz:2412);
    const wifi5 = NetworkContext(type:'wifi', session:'boot-c', historyKey:'router-a', wifiMhz:5180);
    const otherWifi = NetworkContext(type:'wifi', session:'boot-d', historyKey:'router-b', wifiMhz:2412);
    stats.record(wifi24.sourceLearningScope, server, false, t0);
    expect(stats.score(wifi24Reconnect.sourceLearningScope, server, t0), lessThan(.5));
    expect(stats.score(wifi5.sourceLearningScope, server, t0), .5);
    expect(stats.score(otherWifi.sourceLearningScope, server, t0), .5);

    const mobileA = NetworkContext(type:'mobile', session:'mobile-a',
      operator:'25002', simOperator:'25002', roaming:false, radio:13);
    const mobileReconnect = NetworkContext(type:'mobile', session:'mobile-b',
      operator:'25002', simOperator:'25002', roaming:false, radio:20);
    const otherCarrier = NetworkContext(type:'mobile', session:'mobile-c',
      operator:'25020', simOperator:'25020', roaming:false, radio:13);
    stats.record(mobileA.sourceLearningScope, server, false, t0);
    final restored = FeatureStats(stats.toJson());
    expect(restored.score(mobileReconnect.sourceLearningScope, server, t0), lessThan(.5));
    expect(restored.score(otherCarrier.sourceLearningScope, server, t0), .5);
  });

  test('without evidence the score is neutral', () {
    expect(FeatureStats().score('wifi', vless('a', '203.0.113.7'), t0), closeTo(.5, 1e-12));
  });

  test('a failure lowers servers sharing properties, most for the shared SNI; unrelated ones stay neutral', () {
    final stats = FeatureStats()..record('wifi', vless('a', '203.0.113.7'), false, t0);
    final sameSni = stats.score('wifi', vless('b', '198.51.100.1', port: 443), t0);
    final otherSni = stats.score('wifi', vless('c', '198.51.100.2', query: 'security=reality&type=tcp&sni=other.example&flow=xtls-rprx-vision'), t0);
    final unrelated = stats.score('wifi', shadow('d', 'x.example.org', transport: 'udp'), t0);
    expect(sameSni, lessThan(otherSni));
    expect(otherSni, lessThan(.5));
    expect(unrelated, closeTo(.5, 1e-12));
  });

  test('a success raises servers sharing properties', () {
    final stats = FeatureStats()..record('wifi', vless('a', '203.0.113.7'), true, t0);
    expect(stats.score('wifi', vless('b', '198.51.100.1'), t0), greaterThan(.5));
  });

  test('statistics are separate for every network', () {
    final stats = FeatureStats()..record('router-a', vless('a', '203.0.113.7'), false, t0);
    expect(stats.score('router-b', vless('b', '198.51.100.1'), t0), closeTo(.5, 1e-12));
    expect(stats.score('router-a', vless('b', '198.51.100.1'), t0), lessThan(.5));
  });

  test('properties of one machine fade within hours, properties of the network last for days', () {
    final stats = FeatureStats()..record('wifi', vless('a', '203.0.113.7'), false, t0);
    final onlySubnet = shadow('e', '203.0.113.99', transport: 'udp'); // shares only the /24, not the failed TCP transport
    expect(stats.score('wifi', onlySubnet, t0), lessThan(.49));
    expect(stats.score('wifi', onlySubnet, t0.add(const Duration(days: 7))), closeTo(.5, 1e-6));
    final sameSni = vless('b', '198.51.100.1');
    final now = stats.score('wifi', sameSni, t0);
    final later = stats.score('wifi', sameSni, t0.add(const Duration(days: 7)));
    expect(later, greaterThan(now));
    expect(later, lessThan(.5));
  });

  test('favouring reality lifts only reality servers', () {
    final stats = FeatureStats();
    final reality = vless('a', '203.0.113.7');
    final tls = vless('b', '198.51.100.1', query: 'security=tls&type=ws&sni=cdn.example');
    expect(stats.score('wifi', reality, t0, favourReality: true), greaterThan(.5));
    expect(stats.score('wifi', tls, t0, favourReality: true), closeTo(.5, 1e-12));
  });

  test('survives JSON and ignores damaged stored data', () {
    final stats = FeatureStats()
      ..record('wifi', vless('a', '203.0.113.7'), false, t0)
      ..record('wifi', vless('b', '203.0.113.8'), true, t0);
    final probe = vless('c', '203.0.113.9');
    final restored = FeatureStats(jsonDecode(jsonEncode(stats.toJson())));
    expect(restored.score('wifi', probe, t0), closeTo(stats.score('wifi', probe, t0), 1e-9));
    for (final damaged in <Object?>[null, 42, 'text', {'wifi': 'broken'}, {'wifi': {'f': [1, 2]}},
        {'wifi': {'f': [1, 'x', 3]}}, {'wifi': {'f': [double.nan, 0, 1]}},
        {'wifi': {'f': [-1, 0, 1]}}, {'wifi': {'f': [0, double.infinity, 1]}},
        {7: {'f': [1, 2, 3]}}]) {
      expect(FeatureStats(damaged).score('wifi', probe, t0), closeTo(.5, 1e-12));
    }
  });

  test('weaker evidence moves the score less and zero weight is ignored', () {
    final full = FeatureStats()..record('wifi', vless('a', '203.0.113.7'), false, t0);
    final half = FeatureStats()..record('wifi', vless('a', '203.0.113.7'), false, t0, weight: .5);
    final none = FeatureStats()..record('wifi', vless('a', '203.0.113.7'), false, t0, weight: 0);
    final probe = vless('b', '198.51.100.1');
    expect(half.score('wifi', probe, t0), greaterThan(full.score('wifi', probe, t0)));
    expect(half.score('wifi', probe, t0), lessThan(.5));
    expect(none.score('wifi', probe, t0), closeTo(.5, 1e-12));
  });

  test('a timeout counts half of an active failure', () {
    expect(FeatureStats.failureEvidence('HTTPS через прокси: TimeoutException/TimeoutException'), .5);
    expect(FeatureStats.failureEvidence('HTTPS через прокси: TimeoutException'), .5);
    expect(FeatureStats.failureEvidence('HTTPS через прокси: SocketException/TimeoutException'), 1.0);
    expect(FeatureStats.failureEvidence('HTTPS через прокси: HandshakeException/HandshakeException'), 1.0);
    expect(FeatureStats.failureEvidence('Разрешение адреса: TimeoutException'), 1.0);
    expect(FeatureStats.failureEvidence(null), 1.0);
  });

  test('TCP evidence teaches only the address rows, not SNI, security or port', () {
    final stats = FeatureStats()..recordEndpoint('wifi', vless('a', '203.0.113.7'), false, t0);
    // Same SNI, security, port, source, different /24: no evidence at all.
    expect(stats.score('wifi', vless('b', '198.51.100.1'), t0), closeTo(.5, 1e-12));
    // Same /24 only: lowered.
    expect(stats.score('wifi', shadow('c', '203.0.113.99'), t0), lessThan(.5));
    stats.recordEndpoint('wifi', shadow('d', '198.51.100.5'), true, t0);
    expect(stats.score('wifi', shadow('e', '198.51.100.6'), t0), greaterThan(.5));
  });

  test('machine-level rows are dropped before what the network filters', () {
    final stats = FeatureStats()..record('wifi', vless('keep', '203.0.113.7', query: 'security=reality&sni=keep.example'), false, t0);
    for (var i = 0; i < 400; i++) {
      stats.recordEndpoint('wifi', vless('s$i', '10.${i ~/ 250}.${i % 250}.1'), i.isEven, t0.add(Duration(minutes: i + 1)));
    }
    final rows = stats.toJson()['wifi'] as Map;
    expect(rows.length, lessThanOrEqualTo(FeatureStats.maxFeaturesPerNetwork));
    expect(rows.keys.any((key) => key.startsWith('sni:')), isTrue);
    expect(jsonEncode(rows), isNot(contains('keep.example')),
      reason: 'Persisted feature evidence must not expose the original SNI');
  });


  test('legacy plaintext feature keys migrate to opaque fingerprints', () {
    final legacy = {'wifi': {'sni:private.example': [0.0, 2.0, t0.millisecondsSinceEpoch.toDouble()]}};
    final restored = FeatureStats(legacy);
    final encoded = jsonEncode(restored.toJson());
    expect(encoded, isNot(contains('private.example')));
    final candidate = vless('candidate', '198.51.100.8',
      query: 'security=reality&type=tcp&sni=private.example&flow=xtls-rprx-vision');
    expect(restored.score('wifi', candidate, t0), lessThan(.5),
      reason: 'Legacy success/failure evidence must survive migration');
  });

  test('stored statistics stay bounded', () {
    final stats = FeatureStats();
    for (var i = 0; i < 400; i++) {
      stats.record('wifi', vless('s$i', '10.${i ~/ 250}.${i % 250}.1', query: 'security=reality&sni=sni$i.example'),
        i.isEven, t0.add(Duration(seconds: i)));
    }
    expect((stats.toJson()['wifi'] as Map).length, lessThanOrEqualTo(FeatureStats.maxFeaturesPerNetwork));
    for (var i = 0; i < FeatureStats.maxNetworks + 4; i++) {
      stats.record('net$i', vless('n$i', '198.51.100.1'), true, t0.add(Duration(hours: i + 1)));
    }
    final networks = stats.toJson().keys;
    expect(networks.length, lessThanOrEqualTo(FeatureStats.maxNetworks));
    expect(networks, contains('net${FeatureStats.maxNetworks + 3}'));
    expect(networks, contains('net4'));
    expect(networks, isNot(contains('net0')), reason: 'Only the oldest scope should leave the bounded recent window');
  });
}
