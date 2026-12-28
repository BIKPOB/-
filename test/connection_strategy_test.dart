import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/models.dart';
import 'package:quiet_vpn/core/connection_strategy.dart';
import 'package:quiet_vpn/core/xray_failure.dart';
import 'package:quiet_vpn/data/public_catalog.dart';

void main() {
  test('quick tunnel budget adapts to verified RTT without exceeding search deadline', () {
    expect(ConnectionStrategy.quickAttemptBudget(null, const Duration(seconds: 15)),
      const Duration(seconds: 5));
    expect(ConnectionStrategy.quickAttemptBudget(100, const Duration(seconds: 15)),
      const Duration(seconds: 5));
    expect(ConnectionStrategy.quickAttemptBudget(300, const Duration(seconds: 15)),
      const Duration(seconds: 8));
    expect(ConnectionStrategy.quickAttemptBudget(650, const Duration(seconds: 15)),
      const Duration(seconds: 9));
    expect(ConnectionStrategy.quickAttemptBudget(1200, const Duration(seconds: 15)),
      const Duration(seconds: 10));
    expect(ConnectionStrategy.quickAttemptBudget(1200, const Duration(seconds: 4)),
      const Duration(seconds: 4));
    expect(ConnectionStrategy.quickAttemptBudget(-1, const Duration(seconds: 15)),
      const Duration(seconds: 5));
  });
  test('untried candidates precede failed proxy screens without discarding fallback', () {
    final pool = PublicCatalog.parse([for (var i = 0; i < 10; i++)
      'vless://12345678-1234-1234-1234-123456789abc@node$i.example:443?security=tls'].join('\n')).servers;
    final queue = ConnectionStrategy.tunnelQueue([], pool, deep: true,
      priority: (_) => 0, screened: pool.take(6).map(ConnectionStrategy.profileKey).toSet());
    expect(queue.take(4).map((s) => s.host), pool.skip(6).map((s) => s.host));
    expect(queue.length, 10);
    expect(queue.map(ConnectionStrategy.profileKey).toSet().length, 10);
  });
  test('proven alternative wins; protected candidates get two exploration slots', () {
    final servers = PublicCatalog.parse('ss://aes-128-gcm:secret@a.example:443\n'
      'vless://12345678-1234-1234-1234-123456789abc@b.example:443?security=tls\n'
      'vless://12345678-1234-1234-1234-123456789abc@c.example:443?security=tls\n'
      'ss://aes-128-gcm:secret@d.example:443').servers;
    final selected = ConnectionStrategy.select(servers, limit: 3, priority: (_) => 0);
    expect(selected.map((s) => s.host), ['a.example', 'b.example', 'd.example']);
    final proven = ConnectionStrategy.select(servers, limit: 1,
      priority: (s) => s.host == 'd.example' ? 1 : 0);
    expect(proven.single.host, 'd.example');
    final cooldown = ConnectionStrategy.select(servers, limit: 2,
      priority: (s) => s.host == 'b.example' ? -1 : 0);
    expect(cooldown.any((s) => s.host == 'b.example'), false);
  });
  test('deep queue keeps all available candidates after zero or one proxy success', () {
    final pool = PublicCatalog.parse([for (var i = 0; i < 12; i++)
      'vless://12345678-1234-1234-1234-123456789abc@node$i.example:443?security=tls'].join('\n')).servers;
    for (final verified in [pool.take(0).toList(), [pool.last]]) {
      final queue = ConnectionStrategy.tunnelQueue(verified, pool,
        deep: true, priority: (_) => 0);
      expect(queue.length, 12);
      expect(queue.map((s) => s.profile).toSet().length, 12);
      if (verified.isNotEmpty) expect(queue.first, pool.last);
    }
    expect(ConnectionStrategy.tunnelQueue([], pool.take(3).toList(),
      deep: true, priority: (_) => 0).length, 3);
    expect(ConnectionStrategy.tunnelQueue([pool.last], pool,
      deep: false, priority: (_) => 0).length, 12);
  });
  test('deep WireGuard fallback keeps all distinct configurations', () {
    final pool = [for (var i = 0; i < 10; i++) VpnServer(
      id: '$i', name: '$i', country: 'Test', countryCode: 'US',
      host: '192.0.2.${i + 1}', port: 51820, transport: 'udp',
      profile: '# public config\n[Interface]\nPrivateKey = fixture-$i', source: 'same-source')];
    final queue = ConnectionStrategy.tunnelQueue([], [...pool, ...pool],
      deep: true, priority: (_) => 0);
    expect(queue.length, 10);
    expect(queue.map((s) => s.profile).toSet().length, 10);
    expect(ConnectionStrategy.tunnelQueue([], pool,
      deep: false, priority: (_) => 0).length, 10);
  });
  test('TCP preflight rejects only TCP profiles and preserves UDP tunnel candidates', () {
    final tcp = PublicCatalog.parse(
      'vless://12345678-1234-1234-1234-123456789abc@tcp.example:443?security=tls').servers.single;
    final udp = VpnServer(id:'wg',name:'WG',country:'Test',countryCode:'US',
      host:'192.0.2.10',port:51820,transport:'udp',
      profile:'[Interface]\nPrivateKey = fixture',source:'test');
    final failures = ConnectionStrategy.tcpPreflightFailures(
      [tcp, udp], {tcp.id: const HealthResult(Reachability.unreachable)});
    expect(failures, {ConnectionStrategy.profileKey(tcp)});
    expect(failures.contains(ConnectionStrategy.profileKey(udp)), isFalse);
  });
  test('terminally excluded candidates never enter the tunnel fallback queue', () {
    final pool = PublicCatalog.parse([for (var i = 0; i < 5; i++)
      'vless://12345678-1234-1234-1234-123456789abc@node$i.example:443?security=tls'].join('\n')).servers;
    final excluded = {ConnectionStrategy.profileKey(pool.first)};
    final queue = ConnectionStrategy.tunnelQueue([], pool, deep:true,
      priority: (_) => 0, excluded: excluded);
    expect(queue.length, 4);
    expect(queue.any((s) => ConnectionStrategy.profileKey(s) == excluded.single), isFalse);
  });
  test('quick queue caps at 16 and deep queue caps at 32', () {
    final pool = PublicCatalog.parse([for (var i = 0; i < 40; i++)
      'vless://12345678-1234-1234-1234-123456789abc@wide$i.example:443?security=tls'].join('\n')).servers;
    final quick = ConnectionStrategy.tunnelQueue([], pool,
      deep: false, priority: (_) => 0);
    final deep = ConnectionStrategy.tunnelQueue([], pool,
      deep: true, priority: (_) => 0);
    expect(quick.length, 16);
    expect(deep.length, 32);
    expect(deep.map(ConnectionStrategy.profileKey).toSet().length, 32);
  });
  test('proxy-confirmed finalist leads, then AI-ranked protocol queues interleave', () {
    final proxies = PublicCatalog.parse(
      'vless://12345678-1234-1234-1234-123456789abc@vless.example:443?security=tls\n'
      'ss://aes-128-gcm:secret@ss.example:443').servers;
    final wireguard = VpnServer(id:'wg',name:'WG',country:'Test',countryCode:'US',
      host:'wg.example',port:51820,transport:'udp',
      profile:'[Interface]\nPrivateKey = fixture',source:'NiREvil/vless');
    final queue = ConnectionStrategy.tunnelQueue(
      [proxies.first], [...proxies, wireguard],
      deep:false, priority:(_) => 0);
    expect(queue.map((s) => s.protocol), ['vless','shadowsocks','wireguard']);
  });

  test('AI-ranked protocol order is preserved while candidates remain interleaved', () {
    final proxies = PublicCatalog.parse(
      'vless://12345678-1234-1234-1234-123456789abc@vless1.example:443?security=tls\n'
      'vless://12345678-1234-1234-1234-123456789abc@vless2.example:443?security=tls\n'
      'ss://aes-128-gcm:secret@ss1.example:443\n'
      'ss://aes-128-gcm:secret@ss2.example:443').servers;
    final wireguard = VpnServer(id:'wg',name:'WG',country:'Test',countryCode:'US',
      host:'wg.example',port:51820,transport:'udp',
      profile:'[Interface]\nPrivateKey = fixture',source:'NiREvil/vless');
    final ranked = [proxies[0], wireguard, proxies[2], proxies[1], proxies[3]];
    final queue = ConnectionStrategy.tunnelQueue([], ranked,
      deep:true, priority:(_) => 0);
    expect(queue.map((s) => s.protocol),
      ['vless', 'wireguard', 'shadowsocks', 'vless', 'shadowsocks']);

    final ssFirst = ConnectionStrategy.tunnelQueue([], [proxies[2], proxies[0], wireguard],
      deep:true, priority:(_) => 0);
    expect(ssFirst.take(3).map((s) => s.protocol),
      ['shadowsocks', 'vless', 'wireguard']);
  });

  test('endpoint diversity tries distinct VLESS hosts before alternate profiles', () {
    final pool = PublicCatalog.parse(
      'vless://12345678-1234-1234-1234-123456789abc@shared.example:443?security=tls&sni=one.example\n'
      'vless://22345678-1234-1234-1234-123456789abc@shared.example:443?security=tls&sni=two.example\n'
      'vless://32345678-1234-1234-1234-123456789abc@unique1.example:443?security=tls\n'
      'vless://42345678-1234-1234-1234-123456789abc@shared.example:443?security=tls&sni=three.example\n'
      'vless://52345678-1234-1234-1234-123456789abc@unique2.example:443?security=tls').servers;
    final queue = ConnectionStrategy.tunnelQueue([], pool,
      deep: true, priority: (_) => 0);

    expect(queue.take(3).map((s) => s.host),
      ['shared.example', 'unique1.example', 'unique2.example']);
    expect(queue.length, 5);
    expect(queue.map(ConnectionStrategy.profileKey).toSet().length, 5);
    expect(queue.skip(3).every((s) => s.host == 'shared.example'), isTrue);
  });

  test('local Windows TUN and Xray runtime failures are not server failures', () {
    expect(XrayFailure.isLocalRuntimeFailure('Не удалось запустить TUN-интерфейс'), isTrue);
    expect(XrayFailure.isLocalRuntimeFailure('Windows Filtering Platform: access denied'), isTrue);
    expect(XrayFailure.isLocalRuntimeFailure('SocketTimeoutException: remote server'), isFalse);
    expect(XrayFailure.isLocalRuntimeFailure(null), isFalse);
  });

  test('Xray reason does not expose log credentials or addresses', () {
    const raw = 'failed to build > invalid "password": SECRET at private.example';
    expect(XrayFailure.explain(raw), 'Некорректный ключ REALITY');
    expect(XrayFailure.explain('unrecognized SECRET'), isNull);
  });
}

