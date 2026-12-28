import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';
import '../core/models.dart';
import '../core/network_context.dart';
import '../core/profile_policy.dart';
import '../core/traffic.dart';
import 'desktop_capabilities.dart';
import 'vpn_engine.dart';
import 'candidate_host.dart';
import 'windows_config.dart';
import '../core/xray_failure.dart';
import 'windows_probe.dart';
import '../core/site_bypass.dart';

class WindowsEngine implements VpnEngine, TrafficSource, DesktopCapabilities, ReserveCandidateHost, SiteBypassHost, QuickProbeSupport, NativeHandoverHost, TrafficGateHost {
  bool _quickProbe = false;
  @override void setQuickProbe(bool value) { _quickProbe = value; }
  final _events = StreamController<EngineEvent>.broadcast();
  final _probe = WindowsProbe();
  final _root = File(Platform.resolvedExecutable).parent.path;
  File? _bypassFile;
  List<String> _bypassSites = [];
  @override List<String> get bypassSites => List.unmodifiable(_bypassSites);
  @override Future<void> saveBypassSites(List<String> sites) async {
    final normalized = SiteBypass.parse(sites.join('\n'));
    final file = _bypassFile;
    if (file == null) throw StateError('Настройки ещё не загружены');
    await file.writeAsString(jsonEncode(normalized), flush: true);
    _bypassSites = normalized;
  }
  Process? _xray;
  Future<void>? _xrayOutput;
  Process? _wfpGateProcess;
  StreamSubscription<String>? _wfpGateOutput;
  bool _wfpGateActive = false, _wfpGateLost = false, _switching = false, _internalSwitchDisconnect = false;
  int _manualDisconnectEpoch = 0;
  VpnServer? _activeServer;
  Map<String, String> _preResolvedEndpoints = {};
  @override bool get trafficGateActive => _wfpGateActive || _wfpGateLost;
  bool _active = false, _stopping = false;
  int _epoch = 0;
  XraySessionLog _log = XraySessionLog();
  String _candidateDetail = 'Проверочный Xray не запускался';
  Future<void> _captureStream(Stream<List<int>> stream, XraySessionLog log, {void Function()? onStarted}) async {
    await for (final text in stream.map((bytes) { log.bytes += bytes.length; return bytes; })
        .transform(const Utf8Decoder(allowMalformed: true))) {
      log.add(text);
      if (log.started) onStarted?.call();
    }
  }
  String _protocol = '', _detail = 'Windows VPN не запускался';
  String? _privateDir;
  String get _alias => _protocol == 'wireguard' ? 'QuietVPN-AWG' : WindowsConfig.adapter;
  String _file(String name) => '$_root${Platform.pathSeparator}engines${Platform.pathSeparator}$name';
  @override Stream<EngineEvent> get events => _events.stream;
  void _emit(ConnectionState state, String detail, {bool quality = false, int? speed, int? latencyMs, bool httpsVerified = false}) {
    _detail = detail;
    if (!_events.isClosed) _events.add(EngineEvent(state, detail, quality, speed, latencyMs, httpsVerified));
  }
  Future<ProcessResult> _run(String program, List<String> args, {int seconds = 15}) async {
    final p = await Process.start(program, args, runInShell: false);
    final out = p.stdout.transform(const Utf8Decoder(allowMalformed: true)).join();
    final err = p.stderr.transform(const Utf8Decoder(allowMalformed: true)).join();
    try {
      final code = await p.exitCode.timeout(Duration(seconds: seconds));
      return ProcessResult(p.pid, code, await out, await err);
    } finally { p.kill(); }
  }
  Future<Map<String, dynamic>> _system(String operation, {String? path}) async {
    final systemRoot = Platform.environment['SystemRoot'] ?? r'C:\Windows';
    final r = await _run('$systemRoot\\System32\\WindowsPowerShell\\v1.0\\powershell.exe',
      ['-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', _file('network.ps1'),
       '-Operation', operation, '-Alias', _alias, if (path != null) ...['-Path', path]]);
    if (r.exitCode != 0) throw StateError('Windows: операция $operation не выполнена (${r.exitCode})');
    final value = r.stdout.toString().trim();
    return value.isEmpty ? {} : Map<String, dynamic>.from(jsonDecode(value) as Map);
  }
  Future<void> _installWfpGate() async {
    if (_wfpGateActive) return;
    final network = await _system('network');
    final index = network['physicalInterfaceIndex'];
    final rawIndices = network['physicalInterfaceIndices'];
    final indices = rawIndices is List
        ? rawIndices.whereType<num>().map((value) => value.toInt()).where((value) => value > 0).toList()
        : (index is num && index.toInt() > 0 ? [index.toInt()] : <int>[]);
    if (network['ambiguous'] != false || network['foreignVpn'] != false || indices.isEmpty) {
      throw StateError('WFP gate: физические интерфейсы не определены однозначно');
    }
    final arguments = <String>['install'];
    for (final interfaceIndex in indices) {
      arguments.addAll(['--interface-index', '$interfaceIndex']);
    }
    arguments.addAll(['--allow', _file('xray.exe'), '--allow', _file('amneziawg.exe')]);
    final endpointAddresses = _preResolvedEndpoints.values.toSet();
    if (endpointAddresses.isEmpty) {
      throw StateError('WFP gate: адреса обоих VPN endpoint не разрешены до переключения');
    }
    for (final address in endpointAddresses) {
      arguments.addAll(['--allow-ip', address]);
    }
    final process = await Process.start(_file('quietvpn-wfp-gate.exe'), arguments, runInShell: false);
    _wfpGateProcess = process;
    final ready = Completer<void>();
    final error = StringBuffer();
    process.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen(error.write);
    final output = process.stdout.transform(const Utf8Decoder(allowMalformed: true)).transform(const LineSplitter()).listen(
      (line) {
        if (line.trim() == 'READY' && !ready.isCompleted) {
          _wfpGateActive = true;
          _wfpGateLost = false;
          ready.complete();
        } else if (line.startsWith('ERROR') && !ready.isCompleted) {
          ready.completeError(StateError(line));
        }
      },
      onError: (Object e) { if (!ready.isCompleted) ready.completeError(e); },
      onDone: () { if (!ready.isCompleted) ready.completeError(StateError('WFP gate exited before READY')); },
    );
    _wfpGateOutput = output;
    unawaited(process.exitCode.then((code) {
      if (identical(_wfpGateProcess, process)) {
        final unexpectedExit = _wfpGateActive;
        _wfpGateProcess = null;
        _wfpGateActive = false;
        if (unexpectedExit) {
          _wfpGateLost = true;
          _emit(ConnectionState.error, 'WFP gate unexpectedly exited ($code); direct traffic protection must be re-established');
        }
      }
      if (!ready.isCompleted) ready.completeError(StateError('WFP gate failed ($code): ${error.toString()}'));
    }));
    try {
      await ready.future.timeout(const Duration(seconds: 8));
      if (!_wfpGateActive || !identical(_wfpGateProcess, process)) {
        throw StateError('WFP gate exited immediately after installation');
      }
    } catch (_) {
      process.kill();
      try { await process.exitCode.timeout(const Duration(seconds: 3)); } catch (_) {}
      await output.cancel();
      if (identical(_wfpGateProcess, process)) _wfpGateProcess = null;
      _wfpGateActive = false;
      try {
        await _cleanupPersistentWfpGate();
      } catch (_) {
        _wfpGateLost = true;
      }
      rethrow;
    }
  }

  Future<void> _cleanupPersistentWfpGate() async {
    final result = await Process.run(_file('quietvpn-wfp-gate.exe'), ['cleanup'],
        runInShell: false).timeout(const Duration(seconds: 10));
    if (result.exitCode != 0) {
      throw StateError('Не удалось удалить сохранённые WFP-фильтры (${result.exitCode})');
    }
    _wfpGateActive = false;
    _wfpGateLost = false;
  }

  Future<void> _removeWfpGate() async {
    final process = _wfpGateProcess;
    _wfpGateProcess = null;
    if (process != null) {
      try {
        process.stdin.writeln('release');
        await process.stdin.flush();
        await process.stdin.close();
        final code = await process.exitCode.timeout(const Duration(seconds: 5));
        if (code != 0) _wfpGateLost = true;
      } catch (_) {
        process.kill();
        try { await process.exitCode.timeout(const Duration(seconds: 3)); } catch (_) {}
        _wfpGateLost = true;
      }
    }
    final output = _wfpGateOutput;
    _wfpGateOutput = null;
    await output?.cancel();
    // Also run idempotent cleanup if the helper crashed between gate install
    // and explicit release. Persistent WFP filters survive that process exit.
    await _cleanupPersistentWfpGate();
  }

  Future<bool> _connectAndVerify(VpnServer server) async {
    final result = Completer<bool>();
    final subscription = events.listen((event) {
      if (result.isCompleted) return;
      if (event.state == ConnectionState.connected) result.complete(event.httpsVerified);
      if (event.state == ConnectionState.error) result.complete(false);
    });
    try {
      await connect(server, null);
      return await result.future.timeout(const Duration(seconds: 55));
    } catch (_) {
      return false;
    } finally {
      await subscription.cancel();
    }
  }

  @override Future<void> switchTunnel(VpnServer server) async {
    if (_active && !_stopping && _activeServer?.profile == server.profile) {
      final current = await probeHandoverTunnel(quick: true);
      if ((current['delay'] as num? ?? -1) >= 0 && current['httpsVerified'] == true) {
        _emit(ConnectionState.connected, 'Текущий профиль восстановлен и повторно проверен',
            quality: current['quality'] == true,
            speed: (current['bytesPerSecond'] as num?)?.toInt(),
            latencyMs: (current['latencyMs'] as num?)?.toInt(),
            httpsVerified: true);
        return;
      }
    }
    if (!_active || _stopping || _switching) throw StateError('Для смены нужен активный VPN');
    final manualEpoch = _manualDisconnectEpoch;
    final previous = _activeServer;
    if (previous == null) throw StateError('Не сохранён профиль текущего VPN для отката');
    if (server.protocol == 'wireguard' && _bypassSites.isNotEmpty) {
      throw StateError('Очистите исключения сайтов перед переключением на WireGuard');
    }
    _preResolvedEndpoints = {};
    try {
      for (final profile in [previous, server]) {
        final parsed = ProfilePolicy.parse(profile.profile);
        final addresses = await InternetAddress.lookup(parsed.host)
            .timeout(const Duration(seconds: 8));
        if (addresses.isEmpty) throw StateError('DNS сервера недоступен до установки WFP gate');
        _preResolvedEndpoints[profile.profile] =
            addresses.firstWhere((a) => a.type == InternetAddressType.IPv4, orElse: () => addresses.first).address;
      }
    } catch (_) {
      _preResolvedEndpoints = {};
      rethrow;
    }
    if (manualEpoch != _manualDisconnectEpoch) {
      _preResolvedEndpoints = {};
      throw StateError('Переключение отменено пользователем');
    }
    try {
      await _installWfpGate();
    } catch (_) {
      _preResolvedEndpoints = {};
      rethrow;
    }
    if (manualEpoch != _manualDisconnectEpoch) {
      await _removeWfpGate();
      _preResolvedEndpoints = {};
      throw StateError('Переключение отменено пользователем');
    }
    _switching = true;
    try {
      if (manualEpoch != _manualDisconnectEpoch) throw StateError('Переключение отменено пользователем');
      _internalSwitchDisconnect = true;
      try { await disconnect(); } finally { _internalSwitchDisconnect = false; }
      if (manualEpoch != _manualDisconnectEpoch) throw StateError('Переключение отменено пользователем');
      if (!_wfpGateActive || _active || _stopping) throw StateError('WFP gate or отключение прежнего туннеля не подтверждены');
      if (!await _connectAndVerify(server) || !_wfpGateActive) throw StateError('Новый сервер или WFP gate не прошли проверку');
      if (manualEpoch != _manualDisconnectEpoch) throw StateError('Переключение отменено пользователем');
      _emit(ConnectionState.connected, 'Автопереключение подтверждено · WFP gate удерживается до финального допуска', httpsVerified: true);
    } catch (error) {
      if (manualEpoch != _manualDisconnectEpoch) {
        if (!_active && (_wfpGateActive || _wfpGateLost)) await _removeWfpGate();
        rethrow;
      }
      if (_wfpGateLost && !_wfpGateActive) {
        try {
          await _installWfpGate();
        } catch (_) {
          _emit(ConnectionState.error, 'WFP gate потерян и не может быть восстановлен; переключение остановлено');
          rethrow;
        }
      }
      var restored = false;
      try {
        if (_active) await disconnect();
        if (!_active && !_stopping) restored = await _connectAndVerify(previous);
      } catch (_) { restored = false; }
      if (restored) {
        _emit(ConnectionState.connected, 'Новый сервер не прошёл проверку · прежний профиль восстановлен · WFP gate удерживается', httpsVerified: true);
      } else {
        _emit(ConnectionState.error, 'Переключение и откат не подтверждены. WFP продолжает блокировать прямой выход в интернет. ${error.runtimeType}');
      }
      rethrow;
    } finally {
      _switching = false;
      _preResolvedEndpoints = {};
    }
  }

  @override Future<void> releaseTrafficGate() async {
    if (_wfpGateLost && !_wfpGateActive) await _installWfpGate();
    if (!_wfpGateActive) return;
    if (!_active || _stopping) throw StateError('WFP gate останется включённым до подтверждения VPN или отключения');
    final result = await probeHandoverTunnel(quick: true);
    if ((result['delay'] as num? ?? -1) < 0 || result['httpsVerified'] != true) {
      throw StateError('Нельзя снять WFP gate: HTTPS через VPN не подтверждён');
    }
    await _removeWfpGate();
  }
  Future<void> _verifyBundle() async {
    final manifest = jsonDecode(await File(_file('SHA256.json')).readAsString()) as Map;
    for (final name in ['xray.exe', 'amneziawg.exe', 'wintun.dll', 'network.ps1', 'quietvpn-wfp-gate.exe']) {
      final file = File(_file(name));
      if (!await file.exists() || sha256.convert(await file.readAsBytes()).toString() != manifest[name]) {
        throw StateError('Файлы VPN повреждены. Переустановите Quiet VPN.');
      }
    }
  }
  @override Future<void> initialize() async {
    await _verifyBundle();
    await _system('check');
    await _cleanupPersistentWfpGate();
    final support = await getApplicationSupportDirectory();
    _bypassFile = File('${support.path}\\site-bypass.json');
    if (await _bypassFile!.exists()) {
      _bypassSites = SiteBypass.parse((jsonDecode(await _bypassFile!.readAsString()) as List).cast<String>().join('\n'));
    }
    _privateDir = '${support.path}\\tunnel';
    await _system('prepare', path: _privateDir);
    // Stop only our service left by an interrupted previous session.
    await _stopAwg();
    await _system('cleanup');
  }
  Future<void> _stopAwg() async {
    final systemRoot = Platform.environment['SystemRoot'] ?? r'C:\Windows';
    final existing = await _run('$systemRoot\\System32\\sc.exe', ['query', r'AmneziaWGTunnel$QuietVPN-AWG']);
    if (existing.exitCode == 1060) return;
    await _run(_file('amneziawg.exe'), ['/uninstalltunnelservice', 'QuietVPN-AWG']);
    // Service deletion is asynchronous even when the uninstall process succeeds.
    // Wait until SCM confirms absence before reusing the fixed tunnel name.
    for (var i = 0; i < 30; i++) {
      final check = await _run('$systemRoot\\System32\\sc.exe', ['query', r'AmneziaWGTunnel$QuietVPN-AWG']);
      if (check.exitCode == 1060) return;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    throw StateError('Отключение службы WireGuard не подтверждено');
  }

  String _wireGuardWithResolvedEndpoint(String profile, String address, int port) {
    final endpoint = address.contains(':') ? '[$address]:$port' : '$address:$port';
    final lines = profile.split('\n');
    var replaced = false;
    for (var i = 0; i < lines.length; i++) {
      final separator = lines[i].indexOf('=');
      if (separator < 0) continue;
      final key = lines[i].substring(0, separator).trim().toLowerCase();
      if (key == 'endpoint') {
        lines[i] = '${lines[i].substring(0, separator + 1)} $endpoint';
        replaced = true;
        break;
      }
    }
    if (!replaced) throw StateError('WireGuard profile has no Endpoint field');
    return lines.join('\n');
  }

  Future<void> _validateConfig(Map<String, dynamic> config) async {

    final p = await Process.start(_file('xray.exe'), ['run', '-test', '-config', 'stdin:'],
      workingDirectory: '$_root\\engines', runInShell: false);
    final out = p.stdout.transform(const Utf8Decoder(allowMalformed: true)).join();
    final err = p.stderr.transform(const Utf8Decoder(allowMalformed: true)).join();
    try {
      p.stdin.write(jsonEncode(config));
      await p.stdin.flush(); await p.stdin.close();
      final code = await p.exitCode.timeout(const Duration(seconds: 8));
      final logs = '${await out}\n${await err}';
      if (code != 0) {
        throw StateError('Xray: проверка конфигурации до запуска VPN: ${XrayFailure.explain(logs) ?? "конфигурация отклонена"} (код $code)');
      }
    } finally { p.kill(); }
  }

  Future<void> _startXrayTunnel(Map<String,dynamic> config, int token) async {
    final p = await Process.start(_file('xray.exe'), ['run', '-config', 'stdin:'],
      workingDirectory: '$_root\\engines', runInShell: false);
    if (token != _epoch) { p.kill(); await p.exitCode; return; }
    _xray = p;
    final log = XraySessionLog();
    _log = log;
    final started = Completer<bool>();
    String? startupFailure;
    final output = Future.wait([
      _captureStream(p.stdout, log, onStarted: () {
        if (!started.isCompleted) started.complete(true);
      }),
      _captureStream(p.stderr, log, onStarted: () {
        if (!started.isCompleted) started.complete(true);
      }),
    ]).then((_) {});
    _xrayOutput = output;
    final exited = p.exitCode.then((code) async {
      await output;
      if (identical(_xray, p)) _xray = null;
      startupFailure = 'Xray завершился, код $code; журнал: ${log.bytes} байт; ${log.summary}';
      if (!started.isCompleted) started.complete(false);
      // A process that exits before the "started" marker is handled by the
      // awaited startup future below. Once started, an unexpected exit is an
      // asynchronous tunnel failure and must still be reported.
      if (log.started && token == _epoch && !_stopping) {
        _emit(ConnectionState.error, startupFailure!);
      }
      return code;
    });
    try {
      p.stdin.write(jsonEncode(config));
      await p.stdin.flush();
      await p.stdin.close();
      final ready = await started.future.timeout(const Duration(seconds: 25), onTimeout: () => false);
      if (token != _epoch) return;
      if (!ready) {
        final code = await exited.timeout(const Duration(milliseconds: 100), onTimeout: () => -9999);
        throw StateError(startupFailure ??
            (code == -9999 ? 'Xray не подтвердил запуск за 25 секунд; ${log.summary}' : 'Xray не запустился; ${log.summary}'));
      }
    } catch (_) {
      if (identical(_xray, p)) {
        p.kill();
        try { await p.exitCode.timeout(const Duration(seconds: 8)); } catch (_) {}
      }
      try { await output.timeout(const Duration(seconds: 3)); } catch (_) {}
      if (identical(_xray, p)) _xray = null;
      if (identical(_xrayOutput, output)) _xrayOutput = null;
      rethrow;
    }
  }

  Future<void> _startXrayWithAdapterRecovery(Map<String,dynamic> config, int token) async {
    try {
      await _startXrayTunnel(config, token);
    } catch (_) {
      const collision = 'VPN-адаптер или ресурс уже существует';
      if (token != _epoch || !_log.summary.contains(collision)) rethrow;
      // Xray's pinned Windows TUN implementation first opens the named Wintun
      // adapter, then creates it. A stale hidden PnP instance can make both
      // operations fail with ERROR_ALREADY_EXISTS. Remove only our exact
      // deterministic QuietVPN-Xray device, and only after its Xray owner exits.
      await _system('recover');
      if (token != _epoch) return;
      _emit(ConnectionState.connecting, 'Windows: восстановлен остаточный Wintun-адаптер; повторный запуск Xray');
      await _startXrayTunnel(config, token);
    }
  }

  Process? _candidateCore;
  @override Future<String> resolveCandidate(String host) async {
    final addresses=await InternetAddress.lookup(host);
    if(addresses.isEmpty) throw StateError('Нет адреса');
    return addresses.firstWhere((a)=>a.type==InternetAddressType.IPv4,orElse:()=>addresses.first).address;
  }
  @override Future<void> startReserveCandidates(String configuration) async {
    if (!_active || _stopping) throw StateError('Резерв доступен только при активном VPN');
    final network = await _system('network');
    if (network['ambiguous'] == true || network['foreignVpn'] != false || network['physicalInterface'] is! String) {
      throw StateError('Независимый маршрут резерва не подтверждён');
    }
    final config = Map<String,dynamic>.from(jsonDecode(configuration) as Map);
    for (final outbound in config['outbounds'] as List) {
      if (outbound['protocol'] == 'blackhole') continue;
      final stream = outbound.putIfAbsent('streamSettings', () => <String,dynamic>{}) as Map;
      final options = stream.putIfAbsent('sockopt', () => <String,dynamic>{}) as Map;
      options['interface'] = network['physicalInterface'];
    }
    await _startCandidateProcess(jsonEncode(config));
  }
  @override Future<void> startCandidates(String configuration) async {
    if(_active || _stopping) throw StateError('VPN уже активен');
    await _startCandidateProcess(configuration);
  }
  Future<void> _startCandidateProcess(String configuration) async {
    await stopCandidates();
    await _verifyBundle();
    await _validateConfig(Map<String,dynamic>.from(jsonDecode(configuration) as Map));
    final p=await Process.start(_file('xray.exe'), ['run','-config','stdin:'],
      workingDirectory:'$_root\\engines',runInShell:false);
    _candidateCore=p;
    final log = XraySessionLog();
    final output = Future.wait([_captureStream(p.stdout,log),_captureStream(p.stderr,log)]);
    final exited = p.exitCode.then((code) async {
      await output;
      _candidateDetail = 'Проверочный Xray: код $code; ${log.summary}';
      return code;
    });
    p.stdin.write(configuration);await p.stdin.flush();await p.stdin.close();
    try { await CandidatePorts.wait(configuration); }
    catch (_) {
      if (await exited.timeout(const Duration(milliseconds:100),onTimeout:()=>-9999) != -9999) {
        throw CandidateStartException(_candidateDetail);
      }
      rethrow;
    }
    if(await exited.timeout(const Duration(milliseconds:1),onTimeout:()=>-9999)!=-9999) {
      throw CandidateStartException(_candidateDetail);
    }
  }
  @override Future<void> stopCandidates() async {
    final p=_candidateCore;_candidateCore=null;
    if(p!=null) {p.kill();await p.exitCode.timeout(const Duration(seconds:3));}
  }

  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    final token = ++_epoch;
    await stopCandidates();
    if (token != _epoch) return;
    if (_active || _stopping) throw StateError('Сначала отключите VPN');
    final profile = ProfilePolicy.parse(server.profile);
    if (profile.protocol == 'wireguard' && _bypassSites.isNotEmpty) {
      throw StateError('Исключения сайтов поддерживают VLESS/Shadowsocks. Выберите такой сервер или очистите список исключений.');
    }
    await _verifyBundle();
    if (token != _epoch) return;
    _protocol = profile.protocol; _active = true; _activeServer = server; _log = XraySessionLog();
    _emit(ConnectionState.connecting, 'Windows: запуск ${profile.protocol}');
    try {
      if (profile.protocol == 'wireguard') {
        final file = File('$_privateDir\\QuietVPN-AWG.conf');
        final cachedEndpoint = _preResolvedEndpoints[server.profile];
        final configText = cachedEndpoint == null
            ? profile.text
            : _wireGuardWithResolvedEndpoint(profile.text, cachedEndpoint, profile.port);
        await file.writeAsString(configText, flush: true);
        if (token != _epoch) return;
        final result = await _run(_file('amneziawg.exe'), ['/installtunnelservice', file.path]);
        if (token != _epoch) { await _stopAwg(); return; }
        if (result.exitCode != 0) throw StateError('Не удалось запустить службу WireGuard (${result.exitCode})');
        final systemRoot = Platform.environment['SystemRoot'] ?? r'C:\Windows';
        final demand = await _run('$systemRoot\\System32\\sc.exe', ['config', r'AmneziaWGTunnel$QuietVPN-AWG', 'start=', 'demand']);
        if (demand.exitCode != 0) throw StateError('Не удалось настроить службу WireGuard');
      } else {
        final cachedEndpoint = _preResolvedEndpoints[server.profile];
        final addresses = cachedEndpoint == null
            ? await InternetAddress.lookup(profile.host).timeout(const Duration(seconds: 8))
            : [InternetAddress.tryParse(cachedEndpoint)!];
        if (addresses.isEmpty) throw StateError('DNS сервера недоступен');
        await _system('cleanup');
        if (token != _epoch) return;
        final network = await _system('network');
        if (network['ambiguous'] != false || network['foreignVpn'] != false || network['physicalInterface'] is! String) {
          throw StateError('Не подтверждён однозначный физический маршрут для Xray');
        }
        if (network['forwarding'] == true) {
          throw StateError('На исходящем интерфейсе включена пересылка пакетов. Отключите мобильную точку доступа/общий доступ перед запуском VPN.');
        }
        final endpoint = addresses.firstWhere((a) => a.type == InternetAddressType.IPv4, orElse: () => addresses.first);
        final config = WindowsConfig.xray(profile.text, endpoint.address, bypassSites: _bypassSites,
          physicalInterface: network['physicalInterface'] as String, ipv6: network['ipv6'] == true);
        await _validateConfig(config);
        if (token != _epoch) return;
        await _startXrayWithAdapterRecovery(config, token);
      }
      unawaited(_verify(token));
    } catch (_) { rethrow; }
  }
  Future<void> _verify(int token) async {
    try {
      Map<String, dynamic> info = {};
      for (var i = 0; i < 15; i++) {
        if (token != _epoch) return;
        info = await _system('tunnel');
        if (info['ready'] == true) break;
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
      if (token != _epoch) return;
      if (info['ready'] != true) throw StateError('Интерфейс VPN не появился');
      _emit(ConnectionState.connecting, 'Windows: проверка DNS, HTTPS и скорости через VPN');
      final result = await _probe.measure(info['address'] as String, quick:_quickProbe);
      if (token != _epoch) return;
      if ((result['delay'] as num? ?? -1) < 0) {
        _emit(ConnectionState.error, result['detail'] as String);
        return;
      }
      _emit(ConnectionState.connected, result['detail'] as String,
        quality: result['quality'] == true, speed: result['bytesPerSecond'] as int?,
        latencyMs: (result['latencyMs'] as num?)?.toInt(), httpsVerified: result['httpsVerified'] == true);
    } catch (e) {
      if (token == _epoch) _emit(ConnectionState.error, 'Windows VPN: ${e is StateError ? e.message : e.runtimeType}');
    }
  }
  @override Future<Map<String, dynamic>> probeHandoverTunnel({required bool quick}) async {
    if (!_active || _stopping) return {'delay': -1, 'quality': false, 'detail': 'VPN выключен'};
    final info = await _system('tunnel');
    if (info['ready'] != true) return {'delay': -1, 'quality': false, 'detail': 'Нет интерфейса VPN'};
    return _probe.measure(info['address'] as String, quick: quick);
  }
  @override Future<Map<String, dynamic>> probeTunnel() async {
    if (!_active || _stopping) return {'delay': -1, 'quality': false, 'detail': 'VPN выключен'};
    final info = await _system('tunnel');
    if (info['ready'] != true) return {'delay': -1, 'quality': false, 'detail': 'Нет интерфейса VPN'};
    return _probe.measure(info['address'] as String, quick:_quickProbe);
  }
  @override Future<void> disconnect() async {
    if (!_internalSwitchDisconnect) _manualDisconnectEpoch++;
    _stopping = true; _epoch++; _probe.cancel();
    try {
      await stopCandidates();
      if (_protocol == 'wireguard') await _stopAwg();
      final p = _xray;
      if (p != null) {
        p.kill();
        await p.exitCode.timeout(const Duration(seconds: 8));
      }
      // Drain both Xray streams before the next attempt. Process exit alone is
      // not enough: late TUN errors and adapter-close diagnostics arrive on EOF.
      await _xrayOutput?.timeout(const Duration(seconds: 3));
      _xray = null;
      _xrayOutput = null;
      await _system('cleanup');
      final config = File('$_privateDir\\QuietVPN-AWG.conf');
      if (await config.exists()) await config.delete();
      _active = false;
      _activeServer = null;
      _emit(ConnectionState.disconnected, 'VPN отключён');
      if (!_switching && (_wfpGateActive || _wfpGateLost)) await _removeWfpGate();
    } finally { _stopping = false; }
  }
  @override Future<NetworkContext> readNetwork() async => NetworkContext.fromMap(await _system('network'));
  @override Future<TrafficCounters?> readTraffic() async {
    if (!_active || _stopping) return null;
    final info = await _system('tunnel');
    return info['ready'] == true ? TrafficCounters((info['received'] as num).toInt(), (info['sent'] as num).toInt()) : null;
  }
  @override Future<String> diagnostics() async => 'Quiet VPN · Windows ${Platform.operatingSystemVersion}\n'
    'Движки: Xray / AmneziaWG\n$_detail\nЖурнал процесса Xray: ${_log.bytes} байт · ${_log.summary}\n$_candidateDetail';
  @override Future<void> reconcile() async {
    if (!_active) return;
    final info = await _system('tunnel');
    if (info['ready'] != true && !_stopping) _emit(ConnectionState.error, 'Интерфейс VPN пропал');
  }
  @override Future<void> dispose() async {
    await stopCandidates();
    if (_active || _wfpGateActive || _wfpGateLost) await disconnect();
    await _events.close();
  }
}
