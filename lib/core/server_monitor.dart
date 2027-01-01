import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'models.dart';
import 'package:flutter/services.dart';

typedef Probe = Future<HealthResult> Function(VpnServer server);
typedef Ping = Future<int?> Function(String host);

class ServerMonitor {
  ServerMonitor({Probe? probe, Ping? ping, this.tcpOnly = false, this.icmpForUdp = false, this.concurrency = 24})
    : assert(concurrency > 0), _probe = probe, _ping = ping;
  final bool tcpOnly, icmpForUdp;
  final int concurrency;
  final Probe? _probe;
  final Ping? _ping;
  final Set<Socket> _sockets = {};
  final Set<Process> _processes = {};
  int _generation = 0;
  Future<Map<String, HealthResult>>? _pending;

  /// [parallel] and [connectTimeout] let a wide preflight use more sockets and a
  /// shorter wait than the default sweep; omitted, behaviour is unchanged.
  Future<Map<String, HealthResult>> sample(List<VpnServer> candidates,
      {void Function(String id, HealthResult result)? onResult,
       int? parallel, Duration? connectTimeout}) {
    if (_pending != null) return _pending!;
    final generation = _generation;
    return _pending = _sample(candidates, generation, onResult,
        parallel ?? concurrency, connectTimeout ?? _defaultConnectTimeout).whenComplete(() {
      if (generation == _generation) _pending = null;
    });
  }
  static const _defaultConnectTimeout = Duration(milliseconds: 1500);

  static String _hostKey(String host) {
    var value = host.trim();
    if (value.startsWith('[') && value.endsWith(']')) {
      value = value.substring(1, value.length - 1);
    }
    final address = InternetAddress.tryParse(value);
    if (address != null) return address.address.toLowerCase();
    if (value.endsWith('.')) value = value.substring(0, value.length - 1);
    return value.toLowerCase();
  }
  Future<Map<String, HealthResult>> _sample(List<VpnServer> candidates, int generation,
      void Function(String, HealthResult)? onResult, int parallel, Duration connectTimeout) async {
    // Dart sockets follow the default route. Never grade endpoints through a
    // leftover/other VPN; native startup binds DNS and sockets to BaseNetwork.
    if (Platform.isAndroid && tcpOnly && _probe == null) {
      var safe = false;
      try { safe = await const MethodChannel('quietvpn/xray-state')
        .invokeMethod<bool>('preflightRouteSafe').timeout(const Duration(seconds: 2)) == true; } catch (_) { }
      if (!safe) {
        return {for (final s in candidates) s.id:
          const HealthResult(Reachability.notMeasured, null, 'Маршрут TCP-проверки не подтверждён')};
      }
    }
    final results = <String, HealthResult>{};
    // Bound parallel sockets/processes even when callers request a very wide
    // sweep. A zero/negative override must not silently disable all workers.
    final workerLimit = parallel.clamp(1, 32).toInt();
    // Share ICMP across normalized host names and TCP across normalized
    // host:port pairs (case and DNS trailing-dot variants are equivalent).
    final pings = <String, Future<int?>>{};
    final tcpByEndpoint = <String, Future<HealthResult>>{};
    var next = 0;
    final workerCount = candidates.length < workerLimit ? candidates.length : workerLimit;
    Future<void> worker() async {
      while (next < candidates.length && generation == _generation) {
        final server = candidates[next++];
        HealthResult result;
        try {
          if (_probe != null) {
            result = await _probe(server);
          } else if (tcpOnly) {
            result = server.transport == 'tcp'
              ? await tcpByEndpoint.putIfAbsent('${_hostKey(server.host)}:${server.port}',
                  () => _tcp(server, generation, connectTimeout))
              : icmpForUdp
                  ? await _icmpEndpoint(server, generation, pings)
                  : const HealthResult(Reachability.notMeasured, null, 'UDP: требуется проверка туннеля');
          } else {
            final ms = await pings.putIfAbsent(_hostKey(server.host),
              () => (_ping?.call(server.host) ?? _icmp(server.host, generation)));
            if (generation != _generation) return;
            result = ms != null
              ? HealthResult(Reachability.reachable, ms, 'ICMP')
              : await _tcp(server, generation);
          }
        } catch (_) { result = const HealthResult(Reachability.notMeasured); }
        if (generation == _generation) {
          results[server.id] = result;
          onResult?.call(server.id, result);
        }
      }
    }
    await Future.wait(List.generate(workerCount, (_) => worker()));
    return results;
  }
  static int? parsePing(String output) {
    final match = RegExp(r'time[=<]\s*([0-9]+(?:\.[0-9]+)?)\s*ms', caseSensitive: false).firstMatch(output);
    final value = double.tryParse(match?.group(1) ?? '');
    return value?.ceil();
  }
  Future<int?> _icmp(String host, int generation) async {
    if (!(Platform.isAndroid || Platform.isWindows) || !RegExp(r'^[a-zA-Z0-9:][a-zA-Z0-9.:%_-]*$').hasMatch(host)) return null;
    Process? process;
    try {
      process = await Process.start(Platform.isWindows ? '${Platform.environment['SystemRoot'] ?? r'C:\Windows'}\\System32\\PING.EXE' : '/system/bin/ping', Platform.isWindows ? ['-n', '1', '-w', '2000', host] : ['-n', '-c', '1', '-W', '2', '-w', '3', host]);
      _processes.add(process);
      if (generation != _generation) { process.kill(ProcessSignal.sigkill); return null; }
      final output = process.stdout.transform(utf8.decoder).join();
      final errors = process.stderr.drain<void>();
      final code = await process.exitCode.timeout(const Duration(seconds: 4));
      await errors;
      final text = await output;
      return code == 0 ? parsePing(text) : null;
    } catch (_) { return null; }
    finally {
      if (process != null) { process.kill(ProcessSignal.sigkill); _processes.remove(process); }
    }
  }
  Future<HealthResult> _icmpEndpoint(VpnServer server, int generation, Map<String, Future<int?>> pings) async {
    final hostKey = _hostKey(server.host);
    final ms = await pings.putIfAbsent(hostKey, () => (_ping?.call(server.host) ?? _icmp(server.host, generation)));
    if (generation != _generation) return const HealthResult(Reachability.paused);
    return ms == null
        ? const HealthResult(Reachability.notMeasured, null, 'ICMP: нет ответа (UDP-узел)')
        : HealthResult(Reachability.reachable, ms, 'ICMP до узла (не WireGuard RTT)');
  }
  Future<HealthResult> _tcp(VpnServer server, int generation,
      [Duration timeout = _defaultConnectTimeout]) async {
    if (server.transport != 'tcp') return const HealthResult(Reachability.notMeasured, null, 'ICMP: нет ответа');
    final watch = Stopwatch()..start();
    try {
      final socket = await Socket.connect(server.host, server.port, timeout: timeout);
      _sockets.add(socket);
      try {
        if (generation != _generation) return const HealthResult(Reachability.paused);
        return HealthResult(Reachability.reachable, watch.elapsedMilliseconds, 'TCP');
      } finally { socket.destroy(); _sockets.remove(socket); }
    } on SocketException { return const HealthResult(Reachability.unreachable); }
  }
  void cancel() {
    _generation++;
    _pending = null;
    for (final socket in _sockets) { socket.destroy(); }
    _sockets.clear();
    for (final process in _processes) { process.kill(ProcessSignal.sigkill); }
    _processes.clear();
  }
}
