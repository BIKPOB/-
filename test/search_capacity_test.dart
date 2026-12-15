import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/models.dart';
import 'package:quiet_vpn/core/selection_policy.dart';
import 'package:quiet_vpn/core/candidate_lab.dart';
import 'package:quiet_vpn/data/public_catalog.dart';

void main() {
  test('fast and deep candidate caps increase without changing time budgets', () {
    const policy = SelectionPolicy();
    expect(policy.fastCandidates, 24);
    expect(policy.deepCandidates, 48);
    expect(policy.fastSeconds, 45);
    expect(policy.deepSeconds, 100);
    expect(CandidateLab.meteredHandshakeGroup, 12);
    expect(CandidateLab.handshakeGroup, 24);
  });

  test('remote policy accepts expanded counts and retains bounded wait times', () {
    final policy = SelectionPolicy.parse(
      '{"schema":1,"version":2,"region":"RU","fastCandidates":24,"deepCandidates":48,"fastSeconds":45,"deepSeconds":100}');
    expect(policy.fastCandidates, 24);
    expect(policy.deepCandidates, 48);
    expect(policy.fastSeconds, 45);
    expect(policy.deepSeconds, 100);
  });

  test('restored source groups preserve distinct mobile, protocol and upstream feeds', () {
    VpnServer server(String source, String protocol) => VpnServer(
      id: '$source-$protocol', name: 'test', country: 'test', countryCode: '--',
      host: 'example.org', port: 443, transport: 'tcp', profile: 'fixture',
      source: source, protocol: protocol);
    expect(PublicCatalog.sourceGroup(server(PublicCatalog.recoverySource, 'vless')),
      'RU Mobile whitelist');
    expect(PublicCatalog.sourceGroup(server('igareck RU Mobile-150', 'vless')),
      'RU Mobile whitelist');
    expect(PublicCatalog.sourceGroup(server('igareck RU VLESS', 'vless')),
      'igareck · VLESS');
    expect(PublicCatalog.sourceGroup(server('igareck RU Shadowsocks', 'shadowsocks')),
      'igareck · Shadowsocks');
    expect(PublicCatalog.sourceGroup(server('0xRadikal/Free-v2ray-Configs verified', 'vless')),
      '0xRadikal · verified feed');
    expect(PublicCatalog.sourceGroup(server('Au1rxx/free-vpn-subscriptions', 'vless')),
      'Au1rxx · general subscription');
    expect(PublicCatalog.sourceGroup(server('NiREvil/vless', 'wireguard')),
      'NiREvil · WireGuard');
    expect(PublicCatalog.sourceGroup(server('vair/VLESS alive', 'vless')),
      'vair · VLESS alive');
    expect(PublicCatalog.sourceGroup(server('barry-far/VLESS', 'vless')),
      'barry-far · VLESS');
    expect(PublicCatalog.sourceGroup(server('barry-far/Shadowsocks', 'shadowsocks')),
      'barry-far · Shadowsocks');
  });
}
