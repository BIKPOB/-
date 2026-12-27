import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/adaptive_selector.dart';
import 'package:quiet_vpn/core/models.dart';
import 'package:quiet_vpn/core/network_context.dart';
const server = VpnServer(id: 'test', name: 'test', country: '', countryCode: '', host: 'example.com',
  port: 443, transport: 'tcp', profile: 'secret-profile', source: 'test', protocol: 'vless');
void main() {
  test('persisted scope keys are hashed and legacy raw keys migrate', () {
    final selector = AdaptiveSelector();
    const mobile = NetworkContext(type:'mobile', session:'test-session',
      operator:'25002', simOperator:'25002', roaming:false);
    selector.observe(server, 'mobile', 50, success:true, context:mobile);
    final encoded = selector.encode();
    expect(encoded, isNot(contains('25002')));
    expect(encoded, isNot(contains('mobile|')));
    final json = jsonDecode(encoded) as Map<String, dynamic>;
    final models = json['scopeModels'] as Map<String, dynamic>;
    expect(models.keys.single, matches(RegExp(r'^[0-9a-f]{64}
    final selector = AdaptiveSelector();
    for (var i = 0; i < 40; i++) {
      final context = NetworkContext(type:'wifi', session:'session-$i',
        historyKey:'router-$i', wifiMhz:2412);
      selector.observe(server, 'wifi', 50, success:true, context:context);
    }
    expect(selector.scopeModels.length, 40);
    final restored = AdaptiveSelector.decode(selector.encode());
    expect(restored.scopeModels.length, 40);
    final first = NetworkContext(type:'wifi', session:'reconnected',
      historyKey:'router-0', wifiMhz:2412);
    expect(restored.scopeModelConfidence(first), greaterThan(0));
  });
  test('network-limited outcome preserves proven history and source estimate', () {
    final model=AdaptiveSelector();
    const network=NetworkContext(type:'mobile',session:'lte');
    final now=DateTime(2026,11,14);
    model.record(server,network,'verified',verifiedLatencyMs:50,now:now);
    final before=model.sourceReliability.estimate(server,network,now:now).optimistic;
    model.record(server,network,'network_limited',now:now);
    expect(model.sourceReliability.estimate(server,network,now:now).optimistic,before);
    expect(model.workedBefore(server,network,now:now),isTrue);
    final restored=AdaptiveSelector.decode(model.encode());
    expect(restored.workedBefore(server,network,now:now),isTrue);
  });
  test('cross-network success does not hide a fresh local VPN failure', () {
    final model = AdaptiveSelector();
    const wifi = NetworkContext(type:'wifi', session:'home');
    const mobile = NetworkContext(type:'mobile', session:'lte');
    model.record(server, wifi, 'unconfirmed');
    model.record(server, mobile, 'usable', verifiedLatencyMs:50);
    expect(model.workedBefore(server, wifi), isFalse);
    expect(model.workedBefore(server, mobile), isTrue);
    model.record(server, wifi, 'verified', verifiedLatencyMs:70);
    expect(model.workedBefore(server, wifi), isTrue);
  });
  test('damaged journal rows cannot crash ranking or discard valid training', () {
    final model = AdaptiveSelector()..observe(server, 'wifi', 50, success:true);
    const wifi = NetworkContext(type:'wifi');
    model.record(server, wifi, 'usable', speed:90000, verifiedLatencyMs:50);
    final encoded = jsonDecode(model.encode()) as Map<String,dynamic>;
    final valid = (encoded['journal'] as List).single as Map;
    (encoded['journal'] as List).addAll([
      {...valid, 'bytesPerSecond':'broken'},
      {...valid, 'verifiedLatencyMs':-1},
      42,
    ]);
    final restored = AdaptiveSelector.decode(jsonEncode(encoded));
    expect(restored.samples, 1);
    expect(restored.journal.length, 1);
    expect(restored.recentSpeed(server, wifi), 90000);
    expect(restored.score(server, 'wifi', 50), model.score(server, 'wifi', 50));
  });
  test('seven-day proof survives reconnects but never becomes cross-network priority', () {
    final model = AdaptiveSelector();
    const wifi = NetworkContext(type:'wifi', session:'home', historyKey:'home-router');
    const wifiReconnect = NetworkContext(type:'wifi', session:'new-session', historyKey:'home-router');
    const anotherWifi = NetworkContext(type:'wifi', session:'work', historyKey:'work-router');
    const mobile = NetworkContext(type:'mobile', session:'lte',
      operator:'25002', simOperator:'25002', roaming:false);
    final now = DateTime.utc(2026, 11, 9, 12);
    model.record(server, wifi, 'usable', now:now); // actual VPN HTTPS proof, speed unknown
    expect(model.workedBefore(server, wifi, now:now), isTrue);
    expect(model.workedBefore(server, wifiReconnect, now:now), isTrue,
      reason:'A new session on the same learning scope must retain proven history');
    expect(model.workedBefore(server, anotherWifi, now:now), isFalse);
    expect(model.workedBefore(server, mobile, now:now), isFalse,
      reason:'Wi-Fi success is not proof of mobile availability');
    expect(model.experienceScore(server, wifi, now:now),
      greaterThan(model.experienceScore(server, anotherWifi, now:now)));
    expect(model.experienceScore(server, anotherWifi, now:now),
      greaterThan(model.experienceScore(server, mobile, now:now)));
    expect(model.experienceScore(server, wifi, now:now), greaterThan(.5));
    model.record(server, wifi, 'preflight_unreachable', now:now); // weak TCP evidence only
    expect(model.workedBefore(server, wifi, now:now), isTrue);
    model.record(server, wifi, 'unconfirmed', now:now);
    expect(model.workedBefore(server, wifi, now:now), isFalse);
    expect(model.workedBefore(server, wifiReconnect,
      now:now.add(const Duration(minutes:11))), isTrue);
    expect(model.workedBefore(server, wifi,
      now:now.add(const Duration(days:8))), isFalse);
    final saved = model.encode();
    expect(saved, isNot(contains('secret-profile')));
    final restored = AdaptiveSelector.decode(saved);
    expect(restored.workedBefore(server, wifiReconnect, now:now), isFalse,
      reason:'A fresh failure on the same learning scope also applies after reconnect');
    expect(restored.workedBefore(server, wifiReconnect,
      now:now.add(const Duration(minutes:11))), isTrue);
    expect(restored.workedBefore(server, anotherWifi, now:now), isFalse);
  });
  test('learned verified VPN survives a full diagnostic journal and restart', () {
    final model = AdaptiveSelector();
    const wifi = NetworkContext(type:'wifi', session:'my-net');
    model.record(server, wifi, 'usable', verifiedLatencyMs: 72);
    for (var i = 0; i < AdaptiveSelector.journalLimit + 40; i++) {
      final other = VpnServer.fromJson({...server.toJson(), 'id':'other-$i',
        'profile':'unconfirmed-profile-$i'});
      model.record(other, wifi, 'preflight_unreachable');
    }
    expect(model.journal.length, AdaptiveSelector.journalLimit);
    expect(model.journal.any((e) => e['outcome'] == 'usable'), isFalse);
    expect(model.workedBefore(server, wifi), isTrue);
    expect(model.experienceScore(server, wifi), greaterThan(.5));
    final saved = model.encode();
    expect(saved, isNot(contains('secret-profile')));
    expect(saved, isNot(contains('example.com')));
    final copy = AdaptiveSelector.decode(saved);
    expect(copy.workedBefore(server, wifi), isTrue);
    expect(copy.proven.length, 1);
  });
  test('negative preflight only defers this network for ten minutes', () {
    final selector = AdaptiveSelector();
    const network = NetworkContext(type: 'mobile');
    final now = DateTime.now().toUtc();
    selector.record(server, network, 'preflight_unreachable');
    selector.journal.last['time'] = now.toIso8601String();
    expect(selector.recentPriority(server, network, now: now), -1);
    expect(selector.recentPriority(server, const NetworkContext(type: 'wifi'), now: now), 0);
    expect(selector.recentPriority(server, network, now: now.add(const Duration(minutes: 10))), 0);
    expect(selector.samples, 0);
  });
  test('preflight ranks live TCP first but retains failed TCP as tunnel fallback', () {
    VpnServer candidate(String id, String protocol) => VpnServer(id: id, name: id,
      country: '', countryCode: '', host: 'example.com', port: 443,
      transport: protocol == 'wireguard' ? 'udp' : 'tcp', profile: id,
      source: id, protocol: protocol);
    final failed = candidate('failed', 'shadowsocks');
    final udp = candidate('udp', 'wireguard');
    final live = candidate('live', 'vless');
    final unknown = candidate('unknown', 'vless');
    final ranked = [failed, udp, unknown, live];
    final health = {
      failed.id: const HealthResult(Reachability.unreachable),
      live.id: const HealthResult(Reachability.reachable, 30),
      udp.id: const HealthResult(Reachability.notMeasured),
    };
    expect(AdaptiveSelector.shortlist(ranked, health: health).map((s) => s.id),
      ['live', 'udp', 'unknown', 'failed']);
    expect(AdaptiveSelector.shortlist(ranked, limit: 1, health: health), [live]);
    expect(AdaptiveSelector.shortlist([failed], health: health), [failed]);
  });
  test('retry preference is bounded, network-specific, persisted and does not train', () {
    const wifi = NetworkContext(type: 'wifi');
    const mobile = NetworkContext(type: 'mobile');
    final model = AdaptiveSelector();
    final now = DateTime.utc(2026, 10, 13);
    model.record(server, wifi, 'verified', speed: 200000);
    model.journal.last['time'] = now.toIso8601String();
    expect(model.recentPriority(server, wifi, now: now), 1);
    expect(model.recentPriority(server, mobile, now: now), 0);
    expect(model.recentPriority(server, wifi, now: now.add(const Duration(days: 1))), 0);
    expect(model.recentPriority(server, wifi, now: now.subtract(const Duration(seconds: 1))), 0);
    final restored = AdaptiveSelector.decode(model.encode());
    expect(restored.recentPriority(server, wifi, now: now), 1);
    restored.record(server, wifi, 'unconfirmed');
    restored.journal.last['time'] = now.toIso8601String();
    expect(restored.recentPriority(server, wifi, now: now), -1);
    expect(restored.recentPriority(server, wifi, now: now.add(const Duration(minutes: 10))), 0);
    expect(restored.recentPriority(server, const NetworkContext(type: 'wifi', ambiguous: true), now: now), 0);
    expect(restored.samples, 0);
  });
  test('measured speed preference expires, follows network and excludes failed newest results', () {
    final model = AdaptiveSelector();
    const wifi = NetworkContext(type: 'wifi');
    final now = DateTime.utc(2026, 10, 14);
    model.record(server, wifi, 'usable', speed: 95000);
    model.journal.last['time'] = now.toIso8601String();
    expect(model.recentSpeed(server, wifi, now: now), 95000);
    expect(model.recentPriority(server, wifi, now: now), 1);
    expect(model.recentSpeed(server, const NetworkContext(type: 'mobile'), now: now), 0);
    expect(model.recentSpeed(server, wifi, now: now.add(const Duration(days: 1))), 0);
    model.record(server, wifi, 'unconfirmed');
    model.journal.last['time'] = now.toIso8601String();
    expect(model.recentSpeed(server, wifi, now: now), 0);
  });
  test('new network scopes ramp neural influence with local evidence', () {
    final selector = AdaptiveSelector();
    const wifi = NetworkContext(type: 'wifi', session: 'home', historyKey: 'home-net', wifiMhz: 5180);
    expect(selector.scopeModelConfidence(wifi), 0);
    selector.observe(server, 'wifi', 50, success: true, context: wifi, reward: .9);
    expect(selector.scopeModelConfidence(wifi), closeTo(.2, 1e-12));
    for (var i = 0; i < 4; i++) {
      selector.observe(server, 'wifi', 50, success: true, context: wifi, reward: .9);
    }
    expect(selector.scopeModelConfidence(wifi), 1);
    final restored = AdaptiveSelector.decode(selector.encode());
    expect(restored.scopeModelConfidence(wifi), 1);
  });

  test('contextual outcomes also update only the weak pooled prior', () {
    final selector = AdaptiveSelector();
    const wifi = NetworkContext(type:'wifi', session:'home', historyKey:'router-home', wifiMhz:5180);
    const mobile = NetworkContext(type:'mobile', session:'lte-a', operator:'25002');
    expect(selector.model.trainingSamples, 0);
    selector.observe(server, 'wifi', 55, success:true, context:wifi, reward:.9);
    expect(selector.model.trainingSamples, 1);
    expect(selector.scopeModels[wifi.sourceLearningScope]!.trainingSamples, 1);
    selector.observe(server, 'mobile', 90, success:false, context:mobile, reward:.1);
    expect(selector.model.trainingSamples, 2);
    expect(selector.scopeModels[wifi.sourceLearningScope]!.trainingSamples, 1);
    expect(selector.scopeModels[mobile.sourceLearningScope]!.trainingSamples, 1);
    final restored = AdaptiveSelector.decode(selector.encode());
    expect(restored.model.trainingSamples, 2);
    expect(restored.scopeModels[wifi.sourceLearningScope]!.trainingSamples, 1);
    expect(restored.scopeModels[mobile.sourceLearningScope]!.trainingSamples, 1);
  });

  test('quality reward ranks measured fast outcomes over measured slow outcomes', () {
    final fast = AdaptiveSelector(), slow = AdaptiveSelector();
    for (var i = 0; i < 30; i++) {
      fast.observe(server, 'wifi', 50, success: true, reward: .9);
      slow.observe(server, 'wifi', 50, success: true, reward: .3);
    }
    expect(fast.score(server, 'wifi', 50), greaterThan(slow.score(server, 'wifi', 50)));
  });
  test('uncertain outcomes are journaled without training and journal stays bounded', () {
    final model = AdaptiveSelector();
    for (var i = 0; i < AdaptiveSelector.journalLimit + 20; i++) {
      model.record(server, const NetworkContext(type: 'wifi'), 'unconfirmed');
    }
    expect(model.samples, 0);
    expect(model.journal.length, AdaptiveSelector.journalLimit);
    final encoded = model.encode();
    expect(encoded, isNot(contains('secret-profile')));
    expect(encoded, isNot(contains('example.com')));
    expect(AdaptiveSelector.decode(encoded).journal.length, AdaptiveSelector.journalLimit);
  });
  test('six attempts cover each protocol twice even if WireGuard ranks first', () {
    final ranked = [for (final p in ['wireguard', 'vless', 'shadowsocks'])
      for (var i = 0; i < 8; i++) VpnServer.fromJson({...server.toJson(), 'id': '$p-$i', 'protocol': p})];
    final chosen = AdaptiveSelector.shortlist(ranked);
    expect(chosen.map((s) => s.protocol), ['wireguard', 'vless', 'shadowsocks', 'wireguard', 'vless', 'shadowsocks']);
    expect(AdaptiveSelector.shortlist([]), isEmpty);
    expect(AdaptiveSelector.shortlist(ranked.take(8).toList()).length, 6);
  });
  test('online training increases confidence for success and decreases it for failure', () {
    final good = AdaptiveSelector(), bad = AdaptiveSelector();
    final initial = good.score(server, 'wifi', 100);
    for (var i = 0; i < 20; i++) {
      good.observe(server, 'wifi', 100, success: true);
      bad.observe(server, 'wifi', 100, success: false);
    }
    expect(good.score(server, 'wifi', 100), greaterThan(initial));
    expect(bad.score(server, 'wifi', 100), lessThan(initial));
    expect(good.samples, 20);
  });
  test('learned server properties transfer across profiles sharing an SNI', () {
    VpnServer profile(String id, String uuid, String sni) => VpnServer(
      id: id, name: id, country: '', countryCode: 'DE', host: '203.0.113.10',
      port: 443, transport: 'tcp',
      profile: 'vless://$uuid@203.0.113.10:443?security=reality&sni=$sni&type=tcp',
      source: 'feed-a', protocol: 'vless');
    final trained = profile('one', 'uuid-one', 'cdn.example.org');
    final sameProperties = profile('two', 'uuid-two', 'cdn.example.org');
    final differentProperties = profile('three', 'uuid-three', 'other.example.net');
    final selector = AdaptiveSelector();
    for (var i = 0; i < 24; i++) {
      selector.observe(trained, 'wifi', 45, success: true, reward: .9);
    }
    expect(selector.score(sameProperties, 'wifi', 45),
      greaterThan(selector.score(differentProperties, 'wifi', 45)));
  });
  test('history is separated by network and round-trips without profile secrets', () {
    final model = AdaptiveSelector()..observe(server, 'wifi', 50, success: true);
    expect(model.score(server, 'wifi', 50), greaterThan(model.score(server, 'mobile', 50)));
    final saved = model.encode();
    expect(saved, isNot(contains('secret-profile')));
    expect(saved, isNot(contains('example.com')));
    final copy = AdaptiveSelector.decode(saved);
    expect(copy.score(server, 'wifi', 50), model.score(server, 'wifi', 50));
    expect(AdaptiveSelector.decode('broken').samples, 0);
  });
  test('corrupt v4 model preserves validated VPN proofs and journal', () {
    final original = AdaptiveSelector();
    const wifi = NetworkContext(type: 'wifi', session: 'home');
    final now = DateTime.utc(2026, 12, 16, 10);
    original.record(server, wifi, 'usable', verifiedLatencyMs: 65, now: now);
    original.observe(server, 'wifi', 65, success: true, context: wifi);
    final encoded = jsonDecode(original.encode()) as Map<String, dynamic>;
    encoded['model'] = {'version': 999, 'hidden': 'corrupt'};
    final restored = AdaptiveSelector.decode(jsonEncode(encoded));
    expect(restored.journal.length, 1);
    expect(restored.workedBefore(server, wifi, now: now), isTrue);
    expect(restored.recentPriority(server, wifi, now: now), 1);
    expect(restored.samples, 0);
    expect(restored.score(server, 'wifi', 65, context: wifi), inInclusiveRange(0, 1));
  });
  test('version-3 learning state migrates history but resets incompatible linear weights', () {
    final base = AdaptiveSelector();
    const wifi = NetworkContext(type: 'wifi');
    final legacy = {
      'version': 3,
      'journal': [{
        'time': DateTime.utc(2026, 12, 15).toIso8601String(),
        'profile': base.key(server, wifi.environmentKey),
        'profileId': base.profileId(server),
        'network': 'wifi',
        'protocol': 'vless',
        'outcome': 'verified',
        'bytesPerSecond': 120000,
        'verifiedLatencyMs': 40,
      }],
      'model': {'w': {'2': [.7, .2]}},
      'history': <String, dynamic>{},
      'samples': 12,
      'proven': <String, dynamic>{},
    };
    final restored = AdaptiveSelector.decode(jsonEncode(legacy));
    expect(restored.journal.length, 1);
    expect(restored.samples, 0);
    expect(restored.recentSpeed(server, wifi, now: DateTime.utc(2026, 12, 15, 12)), 120000);
  });

  test('neural forecasts are isolated by Wi-Fi band and shared across mobile sessions per carrier', () {
    final selector = AdaptiveSelector();
    const wifi24 = NetworkContext(type:'wifi', session:'boot-a', historyKey:'router-a', wifiMhz:2412);
    const wifi5 = NetworkContext(type:'wifi', session:'boot-b', historyKey:'router-a', wifiMhz:5180);
    for (var i = 0; i < 36; i++) {
      selector.observe(server, 'wifi', 60, success:true, context:wifi24, reward:.95);
    }
    final trainedWifi = selector.score(server, 'wifi', 60, context:wifi24);
    final otherBand = selector.score(server, 'wifi', 60, context:wifi5);
    expect(trainedWifi, greaterThan(otherBand));

    const mobileA = NetworkContext(type:'mobile', session:'mobile-a',
      operator:'25002', simOperator:'25002', roaming:false, radio:13);
    const mobileReconnect = NetworkContext(type:'mobile', session:'mobile-b',
      operator:'25002', simOperator:'25002', roaming:false, radio:13);
    const otherCarrier = NetworkContext(type:'mobile', session:'mobile-c',
      operator:'25020', simOperator:'25020', roaming:false, radio:13);
    for (var i = 0; i < 36; i++) {
      selector.observe(server, 'mobile', 70, success:true, context:mobileA, reward:.95);
    }
    final sameCarrier = selector.score(server, 'mobile', 70, context:mobileReconnect);
    final differentCarrier = selector.score(server, 'mobile', 70, context:otherCarrier);
    expect(sameCarrier, greaterThan(differentCarrier));

    final restored = AdaptiveSelector.decode(selector.encode());
    expect(restored.scopeModels.length, 2);
    expect(restored.score(server, 'mobile', 70, context:mobileReconnect),
      closeTo(sameCarrier, .000001));
    expect(restored.score(server, 'mobile', 70, context:otherCarrier),
      closeTo(differentCarrier, .000001));
  });

  test('speed forecast uses conservative repeated full-tunnel samples only', () {
    final model = AdaptiveSelector();
    const wifi = NetworkContext(type:'wifi', session:'home');
    const mobile = NetworkContext(type:'mobile', session:'lte');
    final now = DateTime.utc(2026, 12, 16);
    model.record(server, wifi, 'usable', speed:400000, now:now);
    model.record(server, wifi, 'verified', speed:600000, now:now.add(const Duration(minutes:1)));
    model.record(server, wifi, 'usable', speed:800000, now:now.add(const Duration(minutes:2)));
    // A faster proxy-only result is not evidence of full-TUN throughput.
    model.record(server, wifi, 'proxy_verified', speed:5000000, now:now.add(const Duration(minutes:3)));
    model.record(server, mobile, 'usable', speed:9000000, now:now.add(const Duration(minutes:4)));
    final forecast = model.speedForecast(server, wifi, now:now.add(const Duration(minutes:5)));
    expect(forecast.samples, 3);
    expect(forecast.median, 600000);
    expect(forecast.lowerBound, 400000);
    expect(forecast.stability, closeTo(.5, .001));
    expect(forecast.confidence, 1);
    expect(model.recentSpeed(server, wifi, now:now.add(const Duration(minutes:5))), 800000);
  });

  test('proxy-only speed does not become a full-tunnel speed forecast', () {
    final model = AdaptiveSelector();
    const wifi = NetworkContext(type:'wifi');
    model.record(server, wifi, 'proxy_verified', speed:9000000);
    expect(model.speedForecast(server, wifi).samples, 0);
    expect(model.recentSpeed(server, wifi), 0);
  });


}

)));
    final legacy = Map<String, dynamic>.from(json)
      ..['scopeModels'] = {'mobile|25002|25002|home': models.values.single};
    final restored = AdaptiveSelector.decode(jsonEncode(legacy));
    expect(restored.scopeModelConfidence(mobile), greaterThan(0));
    expect(restored.encode(), isNot(contains('25002')));
  });

  test('network-scoped neural models survive more than the former 32-scope cap', () {
    final selector = AdaptiveSelector();
    for (var i = 0; i < 40; i++) {
      final context = NetworkContext(type:'wifi', session:'session-$i',
        historyKey:'router-$i', wifiMhz:2412);
      selector.observe(server, 'wifi', 50, success:true, context:context);
    }
    expect(selector.scopeModels.length, 40);
    final restored = AdaptiveSelector.decode(selector.encode());
    expect(restored.scopeModels.length, 40);
    final first = NetworkContext(type:'wifi', session:'reconnected',
      historyKey:'router-0', wifiMhz:2412);
    expect(restored.scopeModelConfidence(first), greaterThan(0));
  });
  test('network-limited outcome preserves proven history and source estimate', () {
    final model=AdaptiveSelector();
    const network=NetworkContext(type:'mobile',session:'lte');
    final now=DateTime(2026,11,14);
    model.record(server,network,'verified',verifiedLatencyMs:50,now:now);
    final before=model.sourceReliability.estimate(server,network,now:now).optimistic;
    model.record(server,network,'network_limited',now:now);
    expect(model.sourceReliability.estimate(server,network,now:now).optimistic,before);
    expect(model.workedBefore(server,network,now:now),isTrue);
    final restored=AdaptiveSelector.decode(model.encode());
    expect(restored.workedBefore(server,network,now:now),isTrue);
  });
  test('cross-network success does not hide a fresh local VPN failure', () {
    final model = AdaptiveSelector();
    const wifi = NetworkContext(type:'wifi', session:'home');
    const mobile = NetworkContext(type:'mobile', session:'lte');
    model.record(server, wifi, 'unconfirmed');
    model.record(server, mobile, 'usable', verifiedLatencyMs:50);
    expect(model.workedBefore(server, wifi), isFalse);
    expect(model.workedBefore(server, mobile), isTrue);
    model.record(server, wifi, 'verified', verifiedLatencyMs:70);
    expect(model.workedBefore(server, wifi), isTrue);
  });
  test('damaged journal rows cannot crash ranking or discard valid training', () {
    final model = AdaptiveSelector()..observe(server, 'wifi', 50, success:true);
    const wifi = NetworkContext(type:'wifi');
    model.record(server, wifi, 'usable', speed:90000, verifiedLatencyMs:50);
    final encoded = jsonDecode(model.encode()) as Map<String,dynamic>;
    final valid = (encoded['journal'] as List).single as Map;
    (encoded['journal'] as List).addAll([
      {...valid, 'bytesPerSecond':'broken'},
      {...valid, 'verifiedLatencyMs':-1},
      42,
    ]);
    final restored = AdaptiveSelector.decode(jsonEncode(encoded));
    expect(restored.samples, 1);
    expect(restored.journal.length, 1);
    expect(restored.recentSpeed(server, wifi), 90000);
    expect(restored.score(server, 'wifi', 50), model.score(server, 'wifi', 50));
  });
  test('seven-day proof survives reconnects but never becomes cross-network priority', () {
    final model = AdaptiveSelector();
    const wifi = NetworkContext(type:'wifi', session:'home', historyKey:'home-router');
    const wifiReconnect = NetworkContext(type:'wifi', session:'new-session', historyKey:'home-router');
    const anotherWifi = NetworkContext(type:'wifi', session:'work', historyKey:'work-router');
    const mobile = NetworkContext(type:'mobile', session:'lte',
      operator:'25002', simOperator:'25002', roaming:false);
    final now = DateTime.utc(2026, 11, 9, 12);
    model.record(server, wifi, 'usable', now:now); // actual VPN HTTPS proof, speed unknown
    expect(model.workedBefore(server, wifi, now:now), isTrue);
    expect(model.workedBefore(server, wifiReconnect, now:now), isTrue,
      reason:'A new session on the same learning scope must retain proven history');
    expect(model.workedBefore(server, anotherWifi, now:now), isFalse);
    expect(model.workedBefore(server, mobile, now:now), isFalse,
      reason:'Wi-Fi success is not proof of mobile availability');
    expect(model.experienceScore(server, wifi, now:now),
      greaterThan(model.experienceScore(server, anotherWifi, now:now)));
    expect(model.experienceScore(server, anotherWifi, now:now),
      greaterThan(model.experienceScore(server, mobile, now:now)));
    expect(model.experienceScore(server, wifi, now:now), greaterThan(.5));
    model.record(server, wifi, 'preflight_unreachable', now:now); // weak TCP evidence only
    expect(model.workedBefore(server, wifi, now:now), isTrue);
    model.record(server, wifi, 'unconfirmed', now:now);
    expect(model.workedBefore(server, wifi, now:now), isFalse);
    expect(model.workedBefore(server, wifiReconnect,
      now:now.add(const Duration(minutes:11))), isTrue);
    expect(model.workedBefore(server, wifi,
      now:now.add(const Duration(days:8))), isFalse);
    final saved = model.encode();
    expect(saved, isNot(contains('secret-profile')));
    final restored = AdaptiveSelector.decode(saved);
    expect(restored.workedBefore(server, wifiReconnect, now:now), isFalse,
      reason:'A fresh failure on the same learning scope also applies after reconnect');
    expect(restored.workedBefore(server, wifiReconnect,
      now:now.add(const Duration(minutes:11))), isTrue);
    expect(restored.workedBefore(server, anotherWifi, now:now), isFalse);
  });
  test('learned verified VPN survives a full diagnostic journal and restart', () {
    final model = AdaptiveSelector();
    const wifi = NetworkContext(type:'wifi', session:'my-net');
    model.record(server, wifi, 'usable', verifiedLatencyMs: 72);
    for (var i = 0; i < AdaptiveSelector.journalLimit + 40; i++) {
      final other = VpnServer.fromJson({...server.toJson(), 'id':'other-$i',
        'profile':'unconfirmed-profile-$i'});
      model.record(other, wifi, 'preflight_unreachable');
    }
    expect(model.journal.length, AdaptiveSelector.journalLimit);
    expect(model.journal.any((e) => e['outcome'] == 'usable'), isFalse);
    expect(model.workedBefore(server, wifi), isTrue);
    expect(model.experienceScore(server, wifi), greaterThan(.5));
    final saved = model.encode();
    expect(saved, isNot(contains('secret-profile')));
    expect(saved, isNot(contains('example.com')));
    final copy = AdaptiveSelector.decode(saved);
    expect(copy.workedBefore(server, wifi), isTrue);
    expect(copy.proven.length, 1);
  });
  test('negative preflight only defers this network for ten minutes', () {
    final selector = AdaptiveSelector();
    const network = NetworkContext(type: 'mobile');
    final now = DateTime.now().toUtc();
    selector.record(server, network, 'preflight_unreachable');
    selector.journal.last['time'] = now.toIso8601String();
    expect(selector.recentPriority(server, network, now: now), -1);
    expect(selector.recentPriority(server, const NetworkContext(type: 'wifi'), now: now), 0);
    expect(selector.recentPriority(server, network, now: now.add(const Duration(minutes: 10))), 0);
    expect(selector.samples, 0);
  });
  test('preflight ranks live TCP first but retains failed TCP as tunnel fallback', () {
    VpnServer candidate(String id, String protocol) => VpnServer(id: id, name: id,
      country: '', countryCode: '', host: 'example.com', port: 443,
      transport: protocol == 'wireguard' ? 'udp' : 'tcp', profile: id,
      source: id, protocol: protocol);
    final failed = candidate('failed', 'shadowsocks');
    final udp = candidate('udp', 'wireguard');
    final live = candidate('live', 'vless');
    final unknown = candidate('unknown', 'vless');
    final ranked = [failed, udp, unknown, live];
    final health = {
      failed.id: const HealthResult(Reachability.unreachable),
      live.id: const HealthResult(Reachability.reachable, 30),
      udp.id: const HealthResult(Reachability.notMeasured),
    };
    expect(AdaptiveSelector.shortlist(ranked, health: health).map((s) => s.id),
      ['live', 'udp', 'unknown', 'failed']);
    expect(AdaptiveSelector.shortlist(ranked, limit: 1, health: health), [live]);
    expect(AdaptiveSelector.shortlist([failed], health: health), [failed]);
  });
  test('retry preference is bounded, network-specific, persisted and does not train', () {
    const wifi = NetworkContext(type: 'wifi');
    const mobile = NetworkContext(type: 'mobile');
    final model = AdaptiveSelector();
    final now = DateTime.utc(2026, 10, 13);
    model.record(server, wifi, 'verified', speed: 200000);
    model.journal.last['time'] = now.toIso8601String();
    expect(model.recentPriority(server, wifi, now: now), 1);
    expect(model.recentPriority(server, mobile, now: now), 0);
    expect(model.recentPriority(server, wifi, now: now.add(const Duration(days: 1))), 0);
    expect(model.recentPriority(server, wifi, now: now.subtract(const Duration(seconds: 1))), 0);
    final restored = AdaptiveSelector.decode(model.encode());
    expect(restored.recentPriority(server, wifi, now: now), 1);
    restored.record(server, wifi, 'unconfirmed');
    restored.journal.last['time'] = now.toIso8601String();
    expect(restored.recentPriority(server, wifi, now: now), -1);
    expect(restored.recentPriority(server, wifi, now: now.add(const Duration(minutes: 10))), 0);
    expect(restored.recentPriority(server, const NetworkContext(type: 'wifi', ambiguous: true), now: now), 0);
    expect(restored.samples, 0);
  });
  test('measured speed preference expires, follows network and excludes failed newest results', () {
    final model = AdaptiveSelector();
    const wifi = NetworkContext(type: 'wifi');
    final now = DateTime.utc(2026, 10, 14);
    model.record(server, wifi, 'usable', speed: 95000);
    model.journal.last['time'] = now.toIso8601String();
    expect(model.recentSpeed(server, wifi, now: now), 95000);
    expect(model.recentPriority(server, wifi, now: now), 1);
    expect(model.recentSpeed(server, const NetworkContext(type: 'mobile'), now: now), 0);
    expect(model.recentSpeed(server, wifi, now: now.add(const Duration(days: 1))), 0);
    model.record(server, wifi, 'unconfirmed');
    model.journal.last['time'] = now.toIso8601String();
    expect(model.recentSpeed(server, wifi, now: now), 0);
  });
  test('new network scopes ramp neural influence with local evidence', () {
    final selector = AdaptiveSelector();
    const wifi = NetworkContext(type: 'wifi', session: 'home', historyKey: 'home-net', wifiMhz: 5180);
    expect(selector.scopeModelConfidence(wifi), 0);
    selector.observe(server, 'wifi', 50, success: true, context: wifi, reward: .9);
    expect(selector.scopeModelConfidence(wifi), closeTo(.2, 1e-12));
    for (var i = 0; i < 4; i++) {
      selector.observe(server, 'wifi', 50, success: true, context: wifi, reward: .9);
    }
    expect(selector.scopeModelConfidence(wifi), 1);
    final restored = AdaptiveSelector.decode(selector.encode());
    expect(restored.scopeModelConfidence(wifi), 1);
  });

  test('contextual outcomes also update only the weak pooled prior', () {
    final selector = AdaptiveSelector();
    const wifi = NetworkContext(type:'wifi', session:'home', historyKey:'router-home', wifiMhz:5180);
    const mobile = NetworkContext(type:'mobile', session:'lte-a', operator:'25002');
    expect(selector.model.trainingSamples, 0);
    selector.observe(server, 'wifi', 55, success:true, context:wifi, reward:.9);
    expect(selector.model.trainingSamples, 1);
    expect(selector.scopeModels[wifi.sourceLearningScope]!.trainingSamples, 1);
    selector.observe(server, 'mobile', 90, success:false, context:mobile, reward:.1);
    expect(selector.model.trainingSamples, 2);
    expect(selector.scopeModels[wifi.sourceLearningScope]!.trainingSamples, 1);
    expect(selector.scopeModels[mobile.sourceLearningScope]!.trainingSamples, 1);
    final restored = AdaptiveSelector.decode(selector.encode());
    expect(restored.model.trainingSamples, 2);
    expect(restored.scopeModels[wifi.sourceLearningScope]!.trainingSamples, 1);
    expect(restored.scopeModels[mobile.sourceLearningScope]!.trainingSamples, 1);
  });

  test('quality reward ranks measured fast outcomes over measured slow outcomes', () {
    final fast = AdaptiveSelector(), slow = AdaptiveSelector();
    for (var i = 0; i < 30; i++) {
      fast.observe(server, 'wifi', 50, success: true, reward: .9);
      slow.observe(server, 'wifi', 50, success: true, reward: .3);
    }
    expect(fast.score(server, 'wifi', 50), greaterThan(slow.score(server, 'wifi', 50)));
  });
  test('uncertain outcomes are journaled without training and journal stays bounded', () {
    final model = AdaptiveSelector();
    for (var i = 0; i < AdaptiveSelector.journalLimit + 20; i++) {
      model.record(server, const NetworkContext(type: 'wifi'), 'unconfirmed');
    }
    expect(model.samples, 0);
    expect(model.journal.length, AdaptiveSelector.journalLimit);
    final encoded = model.encode();
    expect(encoded, isNot(contains('secret-profile')));
    expect(encoded, isNot(contains('example.com')));
    expect(AdaptiveSelector.decode(encoded).journal.length, AdaptiveSelector.journalLimit);
  });
  test('six attempts cover each protocol twice even if WireGuard ranks first', () {
    final ranked = [for (final p in ['wireguard', 'vless', 'shadowsocks'])
      for (var i = 0; i < 8; i++) VpnServer.fromJson({...server.toJson(), 'id': '$p-$i', 'protocol': p})];
    final chosen = AdaptiveSelector.shortlist(ranked);
    expect(chosen.map((s) => s.protocol), ['wireguard', 'vless', 'shadowsocks', 'wireguard', 'vless', 'shadowsocks']);
    expect(AdaptiveSelector.shortlist([]), isEmpty);
    expect(AdaptiveSelector.shortlist(ranked.take(8).toList()).length, 6);
  });
  test('online training increases confidence for success and decreases it for failure', () {
    final good = AdaptiveSelector(), bad = AdaptiveSelector();
    final initial = good.score(server, 'wifi', 100);
    for (var i = 0; i < 20; i++) {
      good.observe(server, 'wifi', 100, success: true);
      bad.observe(server, 'wifi', 100, success: false);
    }
    expect(good.score(server, 'wifi', 100), greaterThan(initial));
    expect(bad.score(server, 'wifi', 100), lessThan(initial));
    expect(good.samples, 20);
  });
  test('learned server properties transfer across profiles sharing an SNI', () {
    VpnServer profile(String id, String uuid, String sni) => VpnServer(
      id: id, name: id, country: '', countryCode: 'DE', host: '203.0.113.10',
      port: 443, transport: 'tcp',
      profile: 'vless://$uuid@203.0.113.10:443?security=reality&sni=$sni&type=tcp',
      source: 'feed-a', protocol: 'vless');
    final trained = profile('one', 'uuid-one', 'cdn.example.org');
    final sameProperties = profile('two', 'uuid-two', 'cdn.example.org');
    final differentProperties = profile('three', 'uuid-three', 'other.example.net');
    final selector = AdaptiveSelector();
    for (var i = 0; i < 24; i++) {
      selector.observe(trained, 'wifi', 45, success: true, reward: .9);
    }
    expect(selector.score(sameProperties, 'wifi', 45),
      greaterThan(selector.score(differentProperties, 'wifi', 45)));
  });
  test('history is separated by network and round-trips without profile secrets', () {
    final model = AdaptiveSelector()..observe(server, 'wifi', 50, success: true);
    expect(model.score(server, 'wifi', 50), greaterThan(model.score(server, 'mobile', 50)));
    final saved = model.encode();
    expect(saved, isNot(contains('secret-profile')));
    expect(saved, isNot(contains('example.com')));
    final copy = AdaptiveSelector.decode(saved);
    expect(copy.score(server, 'wifi', 50), model.score(server, 'wifi', 50));
    expect(AdaptiveSelector.decode('broken').samples, 0);
  });
  test('corrupt v4 model preserves validated VPN proofs and journal', () {
    final original = AdaptiveSelector();
    const wifi = NetworkContext(type: 'wifi', session: 'home');
    final now = DateTime.utc(2026, 12, 16, 10);
    original.record(server, wifi, 'usable', verifiedLatencyMs: 65, now: now);
    original.observe(server, 'wifi', 65, success: true, context: wifi);
    final encoded = jsonDecode(original.encode()) as Map<String, dynamic>;
    encoded['model'] = {'version': 999, 'hidden': 'corrupt'};
    final restored = AdaptiveSelector.decode(jsonEncode(encoded));
    expect(restored.journal.length, 1);
    expect(restored.workedBefore(server, wifi, now: now), isTrue);
    expect(restored.recentPriority(server, wifi, now: now), 1);
    expect(restored.samples, 0);
    expect(restored.score(server, 'wifi', 65, context: wifi), inInclusiveRange(0, 1));
  });
  test('version-3 learning state migrates history but resets incompatible linear weights', () {
    final base = AdaptiveSelector();
    const wifi = NetworkContext(type: 'wifi');
    final legacy = {
      'version': 3,
      'journal': [{
        'time': DateTime.utc(2026, 12, 15).toIso8601String(),
        'profile': base.key(server, wifi.environmentKey),
        'profileId': base.profileId(server),
        'network': 'wifi',
        'protocol': 'vless',
        'outcome': 'verified',
        'bytesPerSecond': 120000,
        'verifiedLatencyMs': 40,
      }],
      'model': {'w': {'2': [.7, .2]}},
      'history': <String, dynamic>{},
      'samples': 12,
      'proven': <String, dynamic>{},
    };
    final restored = AdaptiveSelector.decode(jsonEncode(legacy));
    expect(restored.journal.length, 1);
    expect(restored.samples, 0);
    expect(restored.recentSpeed(server, wifi, now: DateTime.utc(2026, 12, 15, 12)), 120000);
  });

  test('neural forecasts are isolated by Wi-Fi band and shared across mobile sessions per carrier', () {
    final selector = AdaptiveSelector();
    const wifi24 = NetworkContext(type:'wifi', session:'boot-a', historyKey:'router-a', wifiMhz:2412);
    const wifi5 = NetworkContext(type:'wifi', session:'boot-b', historyKey:'router-a', wifiMhz:5180);
    for (var i = 0; i < 36; i++) {
      selector.observe(server, 'wifi', 60, success:true, context:wifi24, reward:.95);
    }
    final trainedWifi = selector.score(server, 'wifi', 60, context:wifi24);
    final otherBand = selector.score(server, 'wifi', 60, context:wifi5);
    expect(trainedWifi, greaterThan(otherBand));

    const mobileA = NetworkContext(type:'mobile', session:'mobile-a',
      operator:'25002', simOperator:'25002', roaming:false, radio:13);
    const mobileReconnect = NetworkContext(type:'mobile', session:'mobile-b',
      operator:'25002', simOperator:'25002', roaming:false, radio:13);
    const otherCarrier = NetworkContext(type:'mobile', session:'mobile-c',
      operator:'25020', simOperator:'25020', roaming:false, radio:13);
    for (var i = 0; i < 36; i++) {
      selector.observe(server, 'mobile', 70, success:true, context:mobileA, reward:.95);
    }
    final sameCarrier = selector.score(server, 'mobile', 70, context:mobileReconnect);
    final differentCarrier = selector.score(server, 'mobile', 70, context:otherCarrier);
    expect(sameCarrier, greaterThan(differentCarrier));

    final restored = AdaptiveSelector.decode(selector.encode());
    expect(restored.scopeModels.length, 2);
    expect(restored.score(server, 'mobile', 70, context:mobileReconnect),
      closeTo(sameCarrier, .000001));
    expect(restored.score(server, 'mobile', 70, context:otherCarrier),
      closeTo(differentCarrier, .000001));
  });

  test('speed forecast uses conservative repeated full-tunnel samples only', () {
    final model = AdaptiveSelector();
    const wifi = NetworkContext(type:'wifi', session:'home');
    const mobile = NetworkContext(type:'mobile', session:'lte');
    final now = DateTime.utc(2026, 12, 16);
    model.record(server, wifi, 'usable', speed:400000, now:now);
    model.record(server, wifi, 'verified', speed:600000, now:now.add(const Duration(minutes:1)));
    model.record(server, wifi, 'usable', speed:800000, now:now.add(const Duration(minutes:2)));
    // A faster proxy-only result is not evidence of full-TUN throughput.
    model.record(server, wifi, 'proxy_verified', speed:5000000, now:now.add(const Duration(minutes:3)));
    model.record(server, mobile, 'usable', speed:9000000, now:now.add(const Duration(minutes:4)));
    final forecast = model.speedForecast(server, wifi, now:now.add(const Duration(minutes:5)));
    expect(forecast.samples, 3);
    expect(forecast.median, 600000);
    expect(forecast.lowerBound, 400000);
    expect(forecast.stability, closeTo(.5, .001));
    expect(forecast.confidence, 1);
    expect(model.recentSpeed(server, wifi, now:now.add(const Duration(minutes:5))), 800000);
  });

  test('proxy-only speed does not become a full-tunnel speed forecast', () {
    final model = AdaptiveSelector();
    const wifi = NetworkContext(type:'wifi');
    model.record(server, wifi, 'proxy_verified', speed:9000000);
    expect(model.speedForecast(server, wifi).samples, 0);
    expect(model.recentSpeed(server, wifi), 0);
  });


}

