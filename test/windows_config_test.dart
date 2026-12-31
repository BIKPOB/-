import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/platform/windows_config.dart';
import 'package:quiet_vpn/platform/windows_probe.dart';

void main() {
  test('Windows site bypass applies only to TCP, keeping UDP on the proxy route', () {
    final config = WindowsConfig.xray(
      'vless://12345678-1234-1234-1234-123456789abc@example.com:443?security=tls',
      '203.0.113.1', bypassSites: ['example.ru', '192.0.2.25']);
    final rules = config['routing']['rules'] as List;
    final bypassRules = rules.where((rule) => rule['outboundTag'] == 'direct-sites').toList();
    expect(bypassRules, hasLength(2));
    expect(bypassRules.every((rule) => rule['network'] == 'tcp'), isTrue);
  });

  test('selected physical network and disabled IPv6 retain leak protection', () {
    final config = WindowsConfig.xray('vless://12345678-1234-1234-1234-123456789abc@example.com:443?security=tls',
      '203.0.113.1',physicalInterface:'Ethernet',ipv6:false);
    final settings = config['inbounds'][0]['settings'] as Map;
    expect(settings['autoOutboundsInterface'],'Ethernet');
    expect(settings['autoSystemRoutingTable'],['0.0.0.0/0']);
    expect(settings['gateway'],['172.29.211.1/30']);
    expect(settings['autoSystemWfpBlockLeak'],contains('misconfigtun'));
  });
  test('Windows IPv6 TUN gateway keeps global-scope RFC 6724 preference', () {
    final enabled = WindowsConfig.xray(
      'vless://12345678-1234-1234-1234-123456789abc@example.com:443?security=tls',
      '203.0.113.1');
    final settings = enabled['inbounds'][0]['settings'] as Map;
    expect(settings['gateway'], ['172.29.211.1/30', '3fff::1/126']);
    expect(settings['autoSystemRoutingTable'], ['0.0.0.0/0', '::/0']);
    expect(settings['gateway'].toString(), isNot(contains('fd7a:')));
  });
  test('unprotected public VLESS is rejected before starting Windows TUN', () {
    expect(() => WindowsConfig.xray(
      'vless://12345678-1234-1234-1234-123456789abc@example.com:443?security=none',
      '203.0.113.1'), throwsFormatException);
  });
  test('Windows Xray routes IPv4 and IPv6, protects DNS and preserves TLS name', () {
    final config = WindowsConfig.xray('vless://12345678-1234-1234-1234-123456789abc@example.com:443?security=tls&sni=verified.example', '203.0.113.1');
    final inbound = (config['inbounds'] as List).single as Map;
    final settings = inbound['settings'] as Map;
    expect(settings['autoSystemRoutingTable'], ['0.0.0.0/0', '::/0']);
    expect(settings['autoOutboundsInterface'], 'auto');
    expect(settings['autoSystemWfpBlockLeak'], contains('dns'));
    final proxy = (config['outbounds'] as List).first as Map;
    expect(proxy['streamSettings']['tlsSettings']['serverName'], 'verified.example');
    expect(proxy['settings']['vnext'][0]['address'], '203.0.113.1');
    expect(config.toString(), isNot(contains('allowInsecure')));
  });
  test('DNS decoder validates transaction and truncation', () {
    final query = WindowsProbe.query('example.com', 1234);
    final reply = Uint8List.fromList([...query, 192, 12, 0, 1, 0, 1, 0, 0, 0, 30, 0, 4, 1, 2, 3, 4]);
    reply[2] = 129; reply[3] = 128; reply[7] = 1;
    expect(WindowsProbe.answer(reply, 1234).address, '1.2.3.4');
    expect(() => WindowsProbe.answer(reply, 1235), throwsFormatException);
    expect(() => WindowsProbe.answer(Uint8List.sublistView(reply, 0, reply.length - 1), 1234), throwsFormatException);
  });
}
