import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/models.dart';
import 'package:quiet_vpn/core/server_monitor.dart';

VpnServer server(String id, int port) => VpnServer(id: id, name: '', country: '',
    countryCode: '', host: '127.0.0.1', port: port, transport: 'tcp', profile: id,
    source: 'test', protocol: 'vless');

void main() {
  test('profiles sharing one host:port cause a single TCP connect', () async {
    final listening = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    var accepted = 0;
    final sub = listening.listen((socket) { accepted++; socket.destroy(); });
    final monitor = ServerMonitor(tcpOnly: true);
    final result = await monitor.sample(
        [for (var i = 0; i < 10; i++) server('p$i', listening.port)],
        parallel: 50, connectTimeout: const Duration(milliseconds: 500));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(result.length, 10);
    expect(result.values.every((r) => r.state == Reachability.reachable), isTrue);
    expect(accepted, 1);
    await sub.cancel(); await listening.close();
  });
  test('a closed port is unreachable with the wide settings', () async {
    final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = closed.port; await closed.close();
    final result = await ServerMonitor(tcpOnly: true).sample([server('x', port)],
        parallel: 200, connectTimeout: const Duration(milliseconds: 500));
    expect(result['x']!.state, Reachability.unreachable);
  });
  test('parallel overrides the constructor limit for one sweep', () async {
    var live = 0, peak = 0;
    final monitor = ServerMonitor(concurrency: 2, probe: (_) async {
      live++; if (live > peak) peak = live;
      await Future<void>.delayed(const Duration(milliseconds: 5)); live--;
      return const HealthResult(Reachability.reachable, 1);
    });
    await monitor.sample([for (var i = 0; i < 20; i++) server('$i', 1)], parallel: 8);
    expect(peak, 8);
  });
}
