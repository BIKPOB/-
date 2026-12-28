import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/network_context.dart';
import 'package:quiet_vpn/core/adaptive_selector.dart';

void main() {
  test('persisted network keys hide mobile operator and SIM metadata', () {
    const mobile = NetworkContext(type:'mobile', session:'test-session',
      operator:'25002', simOperator:'25002', roaming:false);
    final key = mobile.persistedEnvironmentKey;
    expect(key, matches(RegExp(r'^[0-9a-f]{64}$')));
    expect(key, isNot(contains('25002')));
    expect(NetworkContext.persistedKey(mobile.environmentKey), key);
    expect(NetworkContext.persistedKey(key), key);
  });

  test('different Ethernet connections do not share learned server priority', () {
    const a = NetworkContext(type: 'ethernet', session: 'provider-a');
    const b = NetworkContext(type: 'ethernet', session: 'provider-b');
    expect(a.environmentKey, isNot(b.environmentKey));
  });

  test('Ethernet link rate is labelled separately and never used as measured speed', () {
    final network = NetworkContext.fromMap({'type': 'ethernet', 'session': 'same', 'linkMbps': 1000});
    expect(network.label, contains('не скорость интернета'));
    expect(network.linkMbps, 1000);
    expect(network.downKbps, isNull);
    expect(network.features, const NetworkContext(type: 'ethernet').features);
    expect(network.sameConnection(const NetworkContext(type: 'ethernet', session: 'same')), true);
  });

  test('Ethernet route identity ignores DNS/profile refresh without changing learning keys', () {
    const before = NetworkContext(type:'ethernet', session:'legacy-profile-dns-a',
      connectionIdentity:'stable-ethernet-route');
    const after = NetworkContext(type:'ethernet', session:'legacy-profile-dns-b',
      connectionIdentity:'stable-ethernet-route');
    expect(before.sameConnection(after), isTrue,
      reason:'Transient DNS/profile metadata must not abort a search on the same Ethernet route');
    expect(before.environmentKey, isNot(after.environmentKey),
      reason:'Persistent learning scope remains on the legacy session key; do not silently remap stored data');
    expect(before.sameConnection(const NetworkContext(type:'ethernet',
      session:'different', connectionIdentity:'different-gateway-or-prefix')), isFalse);
  });

  test('signal fluctuation keeps session, changing Wi-Fi cancels session', () {
    const a = NetworkContext(type: 'wifi', session: '1', signal: -60);
    expect(a.sameConnection(const NetworkContext(type: 'wifi', session: '1', signal: -85)), isTrue);
    expect(a.sameConnection(const NetworkContext(type: 'wifi', session: '2')), isFalse);
  });

  test('network change diagnostics expose only short hashes', () {
    const before = NetworkContext(type:'ethernet', session:'raw-session-one',
      connectionIdentity:'raw-private-one');
    const after = NetworkContext(type:'ethernet', session:'raw-session-two',
      connectionIdentity:'raw-private-two');
    final summary = before.connectionChangeSummary(after);
    expect(summary, contains('идентификатор маршрута'));
    expect(summary, isNot(contains('raw-private-one')));
    expect(summary, isNot(contains('raw-private-two')));
    expect(summary, matches(RegExp(r'[0-9a-f]{8} → [0-9a-f]{8}')));
  });

  test('missing and weak signal are distinct and features remain bounded', () {
    const missing = NetworkContext();
    const weak = NetworkContext(signal: -120, downKbps: 10000000, upKbps: -1);
    expect(missing.features[1], 0);
    expect(weak.features[1], 1);
    expect(weak.features.every((v) => v.isFinite && v >= -1 && v <= 1), isTrue);
  });

  test('old binary labels are not imported into the measured-quality model', () {
    final old = {'version': 2, 'hidden': List.generate(6, (_) => List.filled(19, .1)),
      'output': List.filled(7, .2), 'history': <String, dynamic>{}, 'samples': 3};
    final fresh = AdaptiveSelector.decode(jsonEncode(old));
    expect(fresh.samples, 0);
    expect(fresh.model.size, 0);
  });

  test('radio and band distinguish environments, missing data is explicit', () {
    final wifi = NetworkContext.fromMap({'type': 'wifi', 'extended': true, 'wifiMhz': 5180});
    expect(wifi.wifiBand, 5);
    expect(wifi.features.length, 10);
    expect(wifi.environmentKey, isNot(const NetworkContext(type: 'wifi', wifiMhz: 2412).environmentKey));
    expect(const NetworkContext(type: 'mobile', extended: true).label, contains('нет разрешения'));
    expect(const NetworkContext(type: 'mobile', radio: 13).radioLabel, 'LTE');
  });
}
