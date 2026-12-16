import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/profile_policy.dart';
import 'package:quiet_vpn/core/models.dart';
const config = '''[Interface]
PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
Address = 10.8.0.2/32
DNS = 1.1.1.1
[Peer]
PublicKey = AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = example.com:51820
''';
void main() {
  test('new AmneziaWG fields are retained and invalid header keys are rejected', () {
    final updated = config.replaceFirst('[Peer]', 'HeaderProtectionKey = AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=\nContentPaddingAddition = 8\n[Peer]');
    final parsed = ProfilePolicy.parse(updated);
    expect(parsed.protocol, 'wireguard');
    expect(parsed.text, contains('ContentPaddingAddition = 8'));
    expect(() => ProfilePolicy.parse(config.replaceFirst('[Peer]', 'HeaderProtectionKey = invalid\n[Peer]')), throwsFormatException);
  });
  test('WireGuard config is detected and given an initial keepalive', () {
    final parsed = ProfilePolicy.parse(config);
    expect(parsed.protocol, 'wireguard'); expect(parsed.port, 51820);
    expect(parsed.needsAuth, isFalse); expect(parsed.text, contains('PersistentKeepalive = 25'));
  });
  test('AmneziaWG fields select AmneziaWG without stripping obfuscation', () {
    final parsed = ProfilePolicy.parse(config.replaceFirst('[Peer]', 'Jc = 4\nJmin = 40\nJmax = 70\nH1 = 123\n[Peer]'));
    expect(parsed.protocol, 'wireguard'); expect(parsed.text, contains('Jc = 4'));
  });
  test('executable hooks, invalid keys and multiple peers are rejected', () {
    expect(() => ProfilePolicy.parse(config.replaceFirst('[Peer]', 'PostUp = malicious\n[Peer]')), throwsFormatException);
    expect(() => ProfilePolicy.parse(config.replaceFirst('AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=', 'bad')), throwsFormatException);
    expect(() => ProfilePolicy.parse('$config\n[Peer]\n'), throwsFormatException);
  });
  test('verified HTTPS health cache expires after 15 minutes', () {
    final now = DateTime.utc(2026, 12, 16, 20);
    final fresh = HealthResult(Reachability.reachable, 42, 'HTTPS через VPN',
      now.subtract(const Duration(minutes: 14)));
    final expired = HealthResult(Reachability.reachable, 42, 'HTTPS через VPN',
      now.subtract(const Duration(minutes: 15)));
    expect(ProtocolHealthPolicy.needsProbe(fresh, now), isFalse);
    expect(ProtocolHealthPolicy.needsProbe(expired, now), isTrue);
  });
  test('failed health checks retry sooner and unknown checks are never reused', () {
    final now = DateTime.utc(2026, 12, 16, 20);
    final recentFailure = HealthResult(Reachability.unreachable, null, 'timeout',
      now.subtract(const Duration(minutes: 1)));
    final oldFailure = HealthResult(Reachability.unreachable, null, 'timeout',
      now.subtract(const Duration(minutes: 2)));
    expect(ProtocolHealthPolicy.needsProbe(null, now), isTrue);
    expect(ProtocolHealthPolicy.needsProbe(recentFailure, now), isFalse);
    expect(ProtocolHealthPolicy.needsProbe(oldFailure, now), isTrue);
  });
  test('future timestamps and proxy-only reachability are not trusted as tunnel proof', () {
    final now = DateTime.utc(2026, 12, 16, 20);
    final future = HealthResult(Reachability.reachable, 5, 'HTTPS через VPN',
      now.add(const Duration(minutes: 1)));
    final proxy = HealthResult(Reachability.reachable, 5, 'TCP connect',
      now.subtract(const Duration(minutes: 1)));
    expect(ProtocolHealthPolicy.needsProbe(future, now), isTrue);
    expect(proxy.protocolVerified, isFalse);
  });

}
