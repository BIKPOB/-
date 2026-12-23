import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/contextual_search.dart';
import 'package:quiet_vpn/core/models.dart';
import 'package:quiet_vpn/core/network_context.dart';

void main() {
  const server = VpnServer(
    id: 'fixture-1',
    name: 'Fixture',
    country: 'Test',
    countryCode: 'ZZ',
    host: '192.0.2.1',
    port: 443,
    transport: 'tcp',
    profile: 'fixture-profile',
    source: 'fixture-feed',
    protocol: 'vless',
  );

  group('SourceReliability network scopes', () {
    test('keeps 2.4 GHz and 5 GHz Wi-Fi forecasts separate', () {
      final reliability = SourceReliability();
      final now = DateTime.utc(2026, 12, 17, 12);
      final wifi24 = NetworkContext(type: 'wifi', session: 'wifi-24', wifiMhz: 2412);
      final wifi5 = NetworkContext(type: 'wifi', session: 'wifi-5', wifiMhz: 5180);

      reliability.observe(server, wifi24, verifiedVpn: true, now: now);

      final trained24 = reliability.estimate(server, wifi24, now: now);
      final untrained5 = reliability.estimate(server, wifi5, now: now);
      expect(trained24.mean, greaterThan(untrained5.mean));
      expect(untrained5.exposure, 0);
    });

    test('reuses legacy pooled Wi-Fi evidence as a weak prior', () {
      final now = DateTime.utc(2026, 12, 17, 12);
      final legacyKey = sha256.convert(utf8.encode('fixture-feed|vless|wifi')).toString();
      final reliability = SourceReliability.decode({
        'version': 1,
        'stats': {
          legacyKey: [4.0, 0.0, now.millisecondsSinceEpoch.toDouble()],
        },
      });
      final wifi24 = NetworkContext(type: 'wifi', session: 'wifi-24', wifiMhz: 2412);
      final wifi5 = NetworkContext(type: 'wifi', session: 'wifi-5', wifiMhz: 5180);

      final prior24 = reliability.estimate(server, wifi24, now: now);
      final prior5 = reliability.estimate(server, wifi5, now: now);
      expect(prior24.exposure, greaterThan(0));
      expect(prior5.exposure, prior24.exposure);

      reliability.observe(server, wifi24, verifiedVpn: true, now: now);
      expect(
        reliability.estimate(server, wifi24, now: now).mean,
        greaterThan(reliability.estimate(server, wifi5, now: now).mean),
      );
    });

    test('keeps unknown Wi-Fi band evidence isolated', () {
      final reliability = SourceReliability();
      final now = DateTime.utc(2026, 12, 17, 12);
      final knownBand = NetworkContext(type: 'wifi', session: 'wifi-a', wifiMhz: 5180);
      final unknownBand = NetworkContext(type: 'wifi', session: 'wifi-b');

      reliability.observe(server, knownBand, verifiedVpn: true, now: now);

      expect(reliability.estimate(server, unknownBand, now: now).exposure, 0);
    });

    test('keeps unknown-band Wi-Fi evidence local to its session', () {
      final reliability = SourceReliability();
      final now = DateTime.utc(2026, 12, 17, 12);
      final unknownA = NetworkContext(type: 'wifi', session: 'wifi-unknown-a');
      final unknownB = NetworkContext(type: 'wifi', session: 'wifi-unknown-b');

      reliability.observe(server, unknownA, verifiedVpn: true, now: now);

      expect(reliability.estimate(server, unknownA, now: now).exposure, greaterThan(0));
      expect(reliability.estimate(server, unknownB, now: now).exposure, 0);
      expect(unknownA.learningScope, isNot(unknownB.learningScope));
    });

    test('shares mobile evidence across LTE and 5G for the same carrier scope', () {
      final reliability = SourceReliability();
      final now = DateTime.utc(2026, 12, 17, 12);
      final lte = NetworkContext(
        type: 'mobile', operator: '25001', simOperator: '25001',
        roaming: false, radio: 13, session: 'mobile-lte',
      );
      final fiveG = NetworkContext(
        type: 'mobile', operator: '25001', simOperator: '25001',
        roaming: false, radio: 20, session: 'mobile-5g',
      );

      reliability.observe(server, lte, verifiedVpn: true, now: now);

      final lteEstimate = reliability.estimate(server, lte, now: now);
      final fiveGEstimate = reliability.estimate(server, fiveG, now: now);
      expect(fiveGEstimate.mean, lteEstimate.mean);
      expect(fiveGEstimate.exposure, lteEstimate.exposure);
    });
  });
}
