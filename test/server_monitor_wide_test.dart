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
  test('UDP endpoint ICMP is exposed as a hint, not a WireGuard tunnel RTT', () async {
    final udp = VpnServer(id:'wg', name:'', country:'', countryCode:'', host:'198.51.100.10', port:51820,
      transport:'udp', profile:'wg-profile', source:'test', protocol:'wireguard');
    final monitor = ServerMonitor(tcpOnly:true, icmpForUdp:true, ping: (_) async => 810);
    final result = await monitor.sample([udp], parallel:200);
    expect(result['wg']!.state, Reachability.reachable);
    expect(result['wg']!.milliseconds, 810);
    expect(result['wg']!.protocolVerified, isFalse);
    expect(result['wg']!.method, contains('не WireGuard RTT'));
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
  test('TCP sweep never exceeds the hard 32-worker ceiling', () async {
    var live = 0, peak = 0;
    final monitor = ServerMonitor(tcpOnly: true, probe: (_) async {
      live++;
      if (live > peak) peak = live;
      await Future<void>.delayed(const Duration(milliseconds: 10));
      live--;
      return const HealthResult(Reachability.reachable, 1);
    });
    await monitor.sample([for (var i = 0; i < 100; i++) server('$i', 1)], parallel: 200);
    expect(peak, 32);
  });

  test('non-positive parallel override is safely clamped to one worker', () async {
    var calls = 0;
    final monitor = ServerMonitor(tcpOnly: true, probe: (_) async {
      calls++;
      return const HealthResult(Reachability.reachable, 1);
    });
    final result = await monitor.sample([server('one', 1)], parallel: 0);
    expect(result.length, 1);
    expect(calls, 1);
  });

  test('TCP deduplication treats DNS case and trailing dot as the same endpoint', () async {
    final listening = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    var accepted = 0;
    final sub = listening.listen((socket) { accepted++; socket.destroy(); });
    final first = VpnServer.fromJson({...server('first', listening.port).toJson(), 'host':'LOCALHOST'});
    final second = VpnServer.fromJson({...server('second', listening.port).toJson(), 'host':'localhost.'});
    final result = await ServerMonitor(tcpOnly:true).sample([first, second],
      parallel:8, connectTimeout:const Duration(seconds:1));
    await Future<void>.delayed(const Duration(milliseconds:50));
    expect(result.length, 2);
    expect(result.values.every((r)=>r.state==Reachability.reachable), isTrue);
    expect(accepted, 1);
    await sub.cancel();
    await listening.close();
  });

}
