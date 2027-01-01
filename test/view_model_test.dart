import 'dart:convert';
import 'dart:io';
import 'package:quiet_vpn/core/network_access.dart';
import 'package:quiet_vpn/core/traffic.dart';
import 'package:quiet_vpn/core/smart_idle_policy.dart';
import 'package:quiet_vpn/core/candidate_lab.dart';
import 'package:quiet_vpn/core/network_analysis.dart';
import 'package:quiet_vpn/core/selection_policy.dart';
import 'package:quiet_vpn/platform/desktop_capabilities.dart';
import 'package:quiet_vpn/platform/candidate_host.dart';
import 'package:quiet_vpn/core/network_context.dart';
import 'package:quiet_vpn/core/network_baseline.dart';
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart' hide ConnectionState;
import 'package:quiet_vpn/ui/home_page.dart';
import 'package:flutter/services.dart';
import 'package:quiet_vpn/core/models.dart';
import 'package:quiet_vpn/core/server_monitor.dart';
import 'package:quiet_vpn/data/profile_store.dart';
import 'package:quiet_vpn/data/public_catalog.dart';
import 'package:quiet_vpn/platform/vpn_engine.dart';
import 'package:quiet_vpn/viewmodels/vpn_view_model.dart';

const server = VpnServer(id: 'fixture', name: 'fixture', country: 'Test', countryCode: 'US',
  host: '8.8.8.8', port: 443, transport: 'tcp', source: 'test',
  protocol: 'vless', profile: 'vless://12345678-1234-1234-1234-123456789abc@8.8.8.8:443?security=tls');

class MemoryProfiles extends ProfileStore {
  String? selector, attempts, networkLab, protocolHealth;
  @override Future<String?> loadNetworkLab() async => networkLab;
  @override Future<void> saveNetworkLab(String value) async {networkLab=value;}
  @override Future<String?> loadAttempts() async => attempts;
  @override Future<void> saveAttempts(String value) async { attempts = value; }
  @override Future<List<VpnServer>> load() async => [server];
  @override Future<String?> loadSelector() async => selector;
  @override Future<void> saveSelector(String value) async { selector = value; }
  @override Future<String?> loadProtocolHealth() async => protocolHealth;
  @override Future<void> saveProtocolHealth(String value) async { protocolHealth = value; }
  @override Future<void> clearLearningData() async {
    selector = null; attempts = null; networkLab = null; protocolHealth = null;
  }
  @override Future<void> save(List<VpnServer> servers) async {}
  @override Future<Credentials?> credentials(String id) async => null;
}
const wireGuardFixture = VpnServer(id: 'wg-test', name: 'wg-test', country: 'Test', countryCode: '--',
  host: 'example.com', port: 51820, transport: 'udp', source: 'test',
  protocol: 'wireguard', profile: '''[Interface]
PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
Address = 10.8.0.2/32
DNS = 1.1.1.1
[Peer]
PublicKey = AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE=
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = example.com:51820
''');
class WireGuardProfiles extends MemoryProfiles {
  @override Future<List<VpnServer>> load() async => [wireGuardFixture];
}
class EmptyProfiles extends MemoryProfiles {
  @override Future<List<VpnServer>> load() async => [];
}
class ControlledEngine implements VpnEngine {
  final controller = StreamController<EngineEvent>.broadcast();
  final started = Completer<void>();
  final release = Completer<void>();
  int connects = 0, disconnects = 0;
  @override Stream<EngineEvent> get events => controller.stream;
  @override Future<void> initialize() async {}
  @override Future<void> reconcile() async {}
  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    connects++; started.complete(); await release.future;
  }
  @override Future<void> disconnect() async { disconnects++; }
  @override Future<void> dispose() => controller.close();
}

class SearchKeepAliveEngine extends ControlledEngine implements SearchSessionHost, SearchCancelHost {
  int starts = 0, stops = 0;
  bool? lastDeep;
  final cancelRequests = StreamController<void>.broadcast();
  @override Stream<void> get searchCancelRequests => cancelRequests.stream;
  void cancelFromNotification() => cancelRequests.add(null);
  @override Future<void> beginSearchSession({required bool deep}) async {
    starts++; lastDeep = deep;
  }
  @override Future<void> endSearchSession() async { stops++; }
  @override Future<void> dispose() async {
    await cancelRequests.close();
    await super.dispose();
  }
}
class SlowFirstEngine extends ControlledEngine {
  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    connects++;
    controller.add(EngineEvent(ConnectionState.connected, 'VPN transfer test', connects > 1));
  }
}
class AutoEngine extends ControlledEngine {
  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    connects++;
    controller.add(EngineEvent(connects == 1 ? ConnectionState.error : ConnectionState.connected,
      connects == 1 ? 'transport failure' : 'HTTPS verified'));
  }
}
class NetworkMetadataEngine extends ControlledEngine {
  bool tunnel = false;
  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    connects++; tunnel = true;
    controller.add(EngineEvent(ConnectionState.connected, 'probe result', connects > 1));
  }
  @override Future<void> disconnect() async { disconnects++; tunnel = false; }
}
class MeasuredEngine extends ControlledEngine {
  final chosen = <String>[];
  int currentSpeed = 0;
  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    connects++; chosen.add(server.host);
    currentSpeed = server.host == '9.9.9.9' ? 900000 : 200000;
    controller.add(EngineEvent(ConnectionState.connected, 'measured', true, currentSpeed));
  }
}
class ProxyLabEngine extends MeasuredEngine implements CandidateHost {
  @override Future<String> resolveCandidate(String host) async => host;
  @override Future<void> startCandidates(String configuration) async {throw StateError('Not used in manual test');}
  @override Future<void> stopCandidates() async {}
}
class WireGuardAndroidHealthEngine extends ControlledEngine {
  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    connects++;
    controller.add(const EngineEvent(ConnectionState.connected, 'WireGuard native tunnel ready'));
  }
}
class WireGuardHealthEngine extends ProxyLabEngine implements DesktopCapabilities {
  @override Future<NetworkContext> readNetwork() async =>
    const NetworkContext(type: 'ethernet', session: 'same-physical-network');
  @override Future<String> diagnostics() async => '';
  @override Future<Map<String, dynamic>> probeTunnel() async =>
    throw StateError('Windows must not perform a second HTTPS probe');
  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    connects++;
    controller.add(const EngineEvent(ConnectionState.connected, 'HTTPS via TUN', true, 160000, 85));
  }
}
class HttpsOnlyQuickEngine extends ProxyLabEngine implements QuickProbeSupport {
  final flags = <bool>[];
  @override void setQuickProbe(bool value) => flags.add(value);
  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    connects++;
    controller.add(const EngineEvent(ConnectionState.connected,
      'HTTPS через Xray подтверждён', false, null, null, true));
  }
}
class MobileLabEngine extends WireGuardHealthEngine {
  MobileLabEngine(this.context);
  final NetworkContext context;
  @override Future<NetworkContext> readNetwork() async => context;
}
class HealthLabFixture extends CandidateLab {
  HealthLabFixture(super.host);
  int calls=0;
  @override Future<List<CandidateResult>> run(List<VpnServer> candidates,{required bool deep,
    required bool metered,bool firstWins=false,bool healthOnly=false,int target=131072,NetworkAnalysis? analysis,Map<String,int> latencyHints=const {},
    SelectionPolicy policy=const SelectionPolicy(),required Future<bool> Function() routeValid,
    required void Function(String) status,void Function(CandidateResult)? onResult,
    Future<void> Function(List<VpnServer>)? onAttempt}) async {
    expect(healthOnly,isTrue);
    expect(await routeValid(),isTrue);
    calls++;
    return [for(final server in candidates) CandidateResult(server,42,[],null)];
  }
}
class CountingHealthBatch extends HealthLabFixture {
  CountingHealthBatch(super.host,this.onBatch);
  final void Function(int) onBatch;
  @override Future<List<CandidateResult>> run(List<VpnServer> candidates,{required bool deep,
    required bool metered,bool firstWins=false,bool healthOnly=false,int target=131072,NetworkAnalysis? analysis,Map<String,int> latencyHints=const {},
    SelectionPolicy policy=const SelectionPolicy(),required Future<bool> Function() routeValid,
    required void Function(String) status,void Function(CandidateResult)? onResult,
    Future<void> Function(List<VpnServer>)? onAttempt}) async {
    onBatch(candidates.length);
    return super.run(candidates,deep:deep,metered:metered,firstWins:firstWins,healthOnly:healthOnly,latencyHints:latencyHints,
      routeValid:routeValid,status:status);
  }
}
class EmptyHealthLabFixture extends HealthLabFixture {
  EmptyHealthLabFixture(super.host);
  @override Future<List<CandidateResult>> run(List<VpnServer> candidates,{required bool deep,
    required bool metered,bool firstWins=false,bool healthOnly=false,int target=131072,NetworkAnalysis? analysis,Map<String,int> latencyHints=const {},
    SelectionPolicy policy=const SelectionPolicy(),required Future<bool> Function() routeValid,
    required void Function(String) status,void Function(CandidateResult)? onResult,
    Future<void> Function(List<VpnServer>)? onAttempt}) async {
    expect(healthOnly,isTrue);
    expect(await routeValid(),isTrue);
    calls++;
    return [];
  }
}
class IdleBaselineMonitor extends BaselineMonitor {
  @override Future<void> pause(bool value) async {}
  @override Future<NetworkBaseline?> tick(NetworkContext context,
      {Future<NetworkContext> Function()? readNetwork, bool forSelection=false}) async => null;
}
class CountingAccessMonitor extends NetworkAccessMonitor {
  final contexts = <NetworkContext>[];
  final budgets = <Duration>[];
  @override Future<NetworkAccessSnapshot> check(NetworkContext context,
      {Duration timeout = const Duration(seconds:3)}) async {
    contexts.add(context); budgets.add(timeout);
    return NetworkAccessSnapshot(context,DateTime.now(),{
      'yandex.ru':20, 'vk.com':25, 'www.gstatic.com':null, 'cp.cloudflare.com':null,
    });
  }
}
class DelayedAccessMonitor extends CountingAccessMonitor {
  final started=Completer<void>(), release=Completer<void>();
  @override Future<NetworkAccessSnapshot> check(NetworkContext context,
      {Duration timeout=const Duration(seconds:3)}) async {
    started.complete(); await release.future;
    return super.check(context,timeout:timeout);
  }
}
class CountingNetworkAnalyzer extends NetworkAnalyzer {
  final contexts = <NetworkContext>[];
  @override Future<NetworkAnalysis> analyze(NetworkContext context) async {
    contexts.add(context);
    return NetworkAnalysis(context.environmentKey,DateTime.now(),20,[30,31,32],true,true,[],session:context.session);
  }
}
class DesktopSpeedEngine extends MeasuredEngine implements DesktopCapabilities {
  @override Future<NetworkContext> readNetwork() async => const NetworkContext(type: 'ethernet');
  @override Future<String> diagnostics() async => '';
  @override Future<Map<String, dynamic>> probeTunnel() async =>
    {'delay': 100, 'quality': true, 'httpsVerified': true, 'bytesPerSecond': currentSpeed};
  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    connects++; chosen.add(server.host);
    currentSpeed = server.host == '1.1.1.1' ? 900000 : server.host == '9.9.9.9' ? 300000 : 200000;
    // Old/native quality flags must not override the desktop speed requirement.
    controller.add(EngineEvent(ConnectionState.connected, 'measured', true, currentSpeed));
  }
}
class SlowDesktopEngine extends DesktopSpeedEngine {
  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    connects++; currentSpeed=387500; chosen.add(server.host);
    controller.add(EngineEvent(ConnectionState.connected,'3.1 Mbit fixture',true,currentSpeed));
  }
}
class FourthRoundEngine extends MeasuredEngine {
  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    connects++; chosen.add(server.host); currentSpeed=900000;
    controller.add(EngineEvent(connects<=24 ? ConnectionState.error : ConnectionState.connected,
      'round fixture',true,connects<=24 ? null : currentSpeed));
  }
}
class StableGoalEngine extends DesktopSpeedEngine {
  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    connects++; chosen.add(server.host);
    currentSpeed = connects == 1 ? 4000000 : 111250;
    controller.add(EngineEvent(ConnectionState.connected, 'session-sensitive speed', true, currentSpeed));
  }
}
class ReserveEngine extends DesktopSpeedEngine implements ReserveCandidateHost, TrafficSource {
  ReserveEngine({this.rejectReserve=false});
  final bool rejectReserve;
  @override Future<TrafficCounters?> readTraffic() async => const TrafficCounters(0, 0);
  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    connects++; chosen.add(server.host);
    currentSpeed=Platform.isWindows && connects==1 ? 2000000 : connects==1 ? 200000 : (rejectReserve && connects==2 ? 100000 : 2000000);
    controller.add(EngineEvent(ConnectionState.connected,'reserve fixture',true,currentSpeed,null,true));
  }
  Future<void> beforeNativeSwitch() async {}
  @override Future<String> resolveCandidate(String host) async => host;
  @override Future<void> startCandidates(String configuration) async {}
  @override Future<void> startReserveCandidates(String configuration) async {}
  @override Future<void> stopCandidates() async {}
}
class TrafficUiEngine extends ReserveEngine {
  int reads = 0;
  @override Future<TrafficCounters?> readTraffic() async {
    reads++;
    return TrafficCounters(reads * 4096, reads * 2048);
  }
}
mixin WindowsReserveHandover on ReserveEngine implements NativeHandoverHost, TrafficGateHost {
  bool _gateActive = false, _nativeCancelled = false;
  @override bool get trafficGateActive => _gateActive;
  @override Future<void> disconnect() async {
    _nativeCancelled = true;
    await super.disconnect();
  }
  @override Future<void> switchTunnel(VpnServer server) async {
    _nativeCancelled = false;
    await beforeNativeSwitch();
    if (_nativeCancelled) throw StateError('Native handover cancelled by user');
    if (disconnects < connects) disconnects++;
    connects++;
    chosen.add(server.host);
    currentSpeed = rejectReserve && server.host == '9.9.9.9' ? 100000 : server.host == '9.9.9.9' ? 4000000 : 2000000;
    _gateActive = true;
    controller.add(EngineEvent(ConnectionState.connected, 'WFP gate HTTPS verified', true, currentSpeed, 100, true));
  }
  @override Future<Map<String, dynamic>> probeHandoverTunnel({required bool quick}) async =>
      {'delay': 100, 'latencyMs': 100, 'quality': true, 'httpsVerified': true, 'bytesPerSecond': currentSpeed};
  @override Future<void> releaseTrafficGate() async {
    if (!_gateActive) return;
    _gateActive = false;
  }
}
class WindowsReserveEngine extends ReserveEngine with WindowsReserveHandover {
  WindowsReserveEngine({super.rejectReserve});
}
class PhysicalHealthEngine extends ReserveEngine {
  bool foreign = false;
  @override Future<NetworkContext> readNetwork() async => NetworkContext(
    type:'wifi', session:'physical-home', metered:false,
    vpnPresent:connects > disconnects || foreign, ownVpn:connects > disconnects,
    foreignVpn:foreign);
}
class DelayedRecoveryEngine extends ReserveEngine {
  final recoveryStarted = Completer<void>();
  final releaseRecovery = Completer<void>();
  bool _initialConnectionCompleted = false;
  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    if (_initialConnectionCompleted) {
      if (!recoveryStarted.isCompleted) recoveryStarted.complete();
      await releaseRecovery.future;
    }
    _initialConnectionCompleted = true;
    await super.connect(server, credentials);
  }
  @override Future<void> beforeNativeSwitch() async {
    if (!recoveryStarted.isCompleted) recoveryStarted.complete();
    await releaseRecovery.future;
  }
}
class WindowsDelayedRecoveryEngine extends DelayedRecoveryEngine with WindowsReserveHandover {}
class ReserveLabFixture extends CandidateLab {
  ReserveLabFixture(this.engine,{this.gate}):super(ReserveHostAdapter(engine));
  final ReserveEngine engine;
  final Completer<void>? gate;
  final entered=Completer<void>();
  @override Future<List<CandidateResult>> run(List<VpnServer> candidates,{required bool deep,
    required bool metered,bool firstWins=false,bool healthOnly=false,int target=131072,NetworkAnalysis? analysis,Map<String,int> latencyHints=const {},
    SelectionPolicy policy=const SelectionPolicy(),required Future<bool> Function() routeValid,
    required void Function(String) status,void Function(CandidateResult)? onResult,
    Future<void> Function(List<VpnServer>)? onAttempt}) async {
    expect(engine.disconnects,0,reason:'Old tunnel must stay up during reserve search');
    if(!entered.isCompleted) entered.complete();
    if(gate!=null) await gate!.future;
    return [CandidateResult(candidates.first,100,[1000000,1000000],null)];
  }
}
class RestoreEngine extends MeasuredEngine {
  RestoreEngine({this.permanent = false});
  final bool permanent;
  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    connects++; chosen.add(server.host);
    currentSpeed = server.host == '8.8.8.8' ? 900000 : 200000;
    if (connects > 2 && (permanent || connects <= 4)) {
      controller.add(const EngineEvent(ConnectionState.error, 'restore fixture failure'));
    } else {
      controller.add(EngineEvent(ConnectionState.connected, 'measured', true, currentSpeed));
    }
  }
}
class RetryEngine extends ControlledEngine {
  final chosen = <String>[];
  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    connects++; chosen.add(server.host);
    controller.add(EngineEvent(ConnectionState.connected, 'measured',
      server.host == '9.9.9.9', server.host == '9.9.9.9' ? 200000 : null));
  }
}
class SlowOnlyEngine extends ControlledEngine {
  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    connects++;
    controller.add(const EngineEvent(ConnectionState.connected, 'measured slow', false, 95000));
  }
}
class FailedEngine extends ControlledEngine {
  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    connects++;
    controller.add(const EngineEvent(ConnectionState.error, 'unconfirmed transport'));
  }
}
class BaseNetworkErrorEngine extends ControlledEngine {
  @override Future<void> connect(VpnServer server, Credentials? credentials) async {
    connects++;
    throw PlatformException(code: 'BASE_NETWORK', message: 'Нет однозначной базовой сети');
  }
}
class StalledSearchEngine extends ControlledEngine {
  @override Future<void> connect(VpnServer server, Credentials? credentials) async { connects++; }
}
void main() {
  test('legacy network lab keys migrate without losing the same-network analysis', () async {
    const context = NetworkContext(type:'mobile', session:'mobile-session',
      operator:'25002', simOperator:'25002', roaming:false);
    final rawKey = context.environmentKey;
    final analysis = NetworkAnalysis(rawKey, DateTime.now(), 3, [12,14,13],
      true, true, const [], session:context.session);
    final profiles = MemoryProfiles()
      ..networkLab = jsonEncode({
        'dpi': {rawKey: {'key':rawKey, 'time':DateTime.now().millisecondsSinceEpoch,
          'verdict':'open', 'outcomes':{'www.google.com':'passed'}}},
        'analyses': [analysis.toJson()],
      })
      ..protocolHealth = jsonEncode({
        'networkKey':rawKey, 'savedAt':DateTime.now().toIso8601String(), 'entries':{},
      });
    final engine = MobileLabEngine(context);
    final vm = VpnViewModel(engine, profiles, ServerMonitor(),
      baselineMonitor:IdleBaselineMonitor(),
      catalogLoader:()async=>const PublicCatalogResult([],false,0));
    try {
      await vm.initialize();
      final persisted = jsonDecode(profiles.networkLab!) as Map<String,dynamic>;
      final storedKey = context.persistedEnvironmentKey;
      expect((persisted['dpi'] as Map).keys.single, storedKey);
      expect((persisted['dpi'] as Map)[storedKey]['key'], storedKey);
      expect((persisted['analyses'] as List).single['key'], storedKey);
      expect(profiles.networkLab, isNot(contains('25002')));
      final health = jsonDecode(profiles.protocolHealth!) as Map<String,dynamic>;
      expect(health['networkKey'], storedKey);
      expect(profiles.protocolHealth, isNot(contains('25002')));
      expect(vm.networkAnalysis, isNotNull,
        reason:'The existing same-network analysis should survive key migration');
    } finally {
      vm.dispose();
      await engine.dispose();
    }
  });

  test('live throughput is sampled while Smart Idle is disabled', () async {
    final engine = TrafficUiEngine();
    final vm = VpnViewModel(engine, MemoryProfiles(), ServerMonitor(),
      baselineMonitor: IdleBaselineMonitor(),
      catalogLoader: () async => const PublicCatalogResult([], false, 0));
    try {
      await vm.initialize();
      vm.select(server.id);
      await vm.connect(null);
      await Future<void>.delayed(const Duration(milliseconds: 2300));
      expect(engine.reads, greaterThanOrEqualTo(2));
      expect(vm.traffic.download, greaterThan(0));
      expect(vm.traffic.upload, greaterThan(0));
      await vm.disconnect();
    } finally {
      vm.dispose();
      await engine.dispose();
    }
  });

  test('deep recovery preserves first HTTPS tunnel without speed download or reconnect', () async {
    final engine=HttpsOnlyQuickEngine(), access=CountingAccessMonitor();
    final profiles=MemoryProfiles();
    final vm=VpnViewModel(engine,profiles,
      ServerMonitor(probe:(_)async=>const HealthResult(Reachability.reachable,1)),
      accessMonitor:access,networkAnalyzer:CountingNetworkAnalyzer(),
      baselineMonitor:IdleBaselineMonitor(),networkReader:()async=>'mobile',
      catalogLoader:()async=>const PublicCatalogResult([],false,0));
    try {
      await vm.initialize();
      await vm.autoConnect(deep:true);
      expect(vm.internetVerified,isTrue);
      expect(vm.connectionVerified,isFalse);
      expect(vm.measuredBytesPerSecond,isNull);
      expect(engine.connects,1);
      expect(engine.disconnects,0);
      expect(engine.flags,contains(true));
      expect(engine.flags.last,isFalse);
      expect(vm.autoStatus,contains('Связь восстановлена'));
      expect(profiles.networkLab,contains('recoveryHistory'));
      expect(vm.learningJournal.last['outcome'],'usable');
      await vm.disconnect();
    } finally {vm.dispose(); await engine.dispose();}
  });
  test('screen lock keeps user-started access checks alive', () async {
    final engine=ProxyLabEngine(), access=DelayedAccessMonitor();
    final vm=VpnViewModel(engine,EmptyProfiles(),ServerMonitor(),
      accessMonitor:access,networkReader:()async=>'wifi',
      baselineMonitor:IdleBaselineMonitor(),
      catalogLoader:()async=>const PublicCatalogResult([],false,0));
    try {
      await vm.initialize();
      final search=vm.autoConnect();
      await access.started.future;
      vm.setForeground(false);
      access.release.complete();
      await search;
      expect(vm.autoAttemptReports.join(),contains('Возможны ограничения сети'));
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('quick search refreshes access profile within its own short budget', () async {
    final engine=ProxyLabEngine(), access=CountingAccessMonitor();
    final vm=VpnViewModel(engine,EmptyProfiles(),ServerMonitor(),
      accessMonitor:access,networkAnalyzer:CountingNetworkAnalyzer(),
      baselineMonitor:IdleBaselineMonitor(),networkReader:()async=>'wifi',
      catalogLoader:()async=>const PublicCatalogResult([],false,0));
    try {
      await vm.initialize();
      await vm.analyzeNetwork();
      expect(access.contexts.length,1);
      await vm.autoConnect();
      expect(access.contexts.length,2);
      expect(access.budgets.last,const Duration(milliseconds:1500));
      expect(vm.autoAttemptReports.join(),contains('Возможны ограничения сети'));
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('health sweep uses the independent physical route while own VPN stays up', () async {
    final engine=PhysicalHealthEngine();
    CandidateHost? usedHost;
    final vm=VpnViewModel(engine,MemoryProfiles(),ServerMonitor(),
      healthLabFactory:(host) { usedHost=host; return HealthLabFixture(host); },
      baselineMonitor:IdleBaselineMonitor(),networkAnalyzer:CountingNetworkAnalyzer(),
      catalogLoader:()async=>const PublicCatalogResult([],false,0));
    try {
      await vm.initialize();
      await vm.connect(null);
      await Future<void>.delayed(Duration.zero);
      expect(vm.state,ConnectionState.connected);
      await vm.checkServerHealth();
      expect(usedHost,isA<ReserveHostAdapter>());
      expect(engine.disconnects,0);
      expect(vm.serverHealth(server)?.protocolVerified,isTrue);
      engine.foreign=true;
      usedHost=null;
      await vm.checkServerHealth();
      expect(usedHost,isNull);
      expect(vm.serverHealth(server)?.protocolVerified,isNot(true));
      expect(engine.disconnects,0);
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('health sweep schedules twelve profiles per unmetered physical batch', () async {
    final engine=PhysicalHealthEngine();
    var count=0;
    final candidates=[for(var i=0;i<15;i++) VpnServer.fromJson({...server.toJson(),
      'id':'health-$i','profile':server.profile.replaceFirst('8.8.8.8','8.8.4.${i+1}')})];
    final vm=VpnViewModel(engine,MemoryProfiles(),ServerMonitor(),
      healthLabFactory:(host)=>CountingHealthBatch(host,(value)=>count=value),
      baselineMonitor:IdleBaselineMonitor(),networkAnalyzer:CountingNetworkAnalyzer(),
      catalogLoader:()async=>PublicCatalogResult(candidates,false,0));
    try {
      await vm.initialize(); await vm.checkServerHealth();
      expect(count,12);
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('network ownership distinguishes our VPN from a foreign VPN', () {
    expect(NetworkContext.fromMap({'vpnPresent':true, 'ownVpn':true, 'foreignVpn':false}).hasForeignVpn, isFalse);
    expect(NetworkContext.fromMap({'vpnPresent':true, 'ownVpn':true, 'foreignVpn':true}).hasForeignVpn, isTrue);
    expect(NetworkContext.fromMap({'vpnPresent':true}).hasForeignVpn, isTrue);
  });
  test('own VPN route does not trigger foreign-VPN warning on reconnect', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('quietvpn/catalog-cache');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async =>
      call.method == 'networkContext' ? {'type':'wifi','vpnPresent':true,'ownVpn':true,'foreignVpn':false} : null);
    final engine = FailedEngine();
    final vm = VpnViewModel(engine, MemoryProfiles(), ServerMonitor(), baselineMonitor: IdleBaselineMonitor(),
      catalogLoader: () async => const PublicCatalogResult([],false,0));
    try {
      await vm.initialize(); await vm.reconnectFromAdvice();
      expect(engine.connects, 1);
      expect(vm.messages.any((m)=>m.text.contains('Отключите сторонний VPN')), isFalse);
    } finally { vm.dispose(); await engine.dispose(); messenger.setMockMethodCallHandler(channel,null); }
  });
  testWidgets('quick search moves to the next stalled candidate within five seconds', (tester) async {
    final engine = StalledSearchEngine();
    final other = VpnServer.fromJson({...server.toJson(), 'id':'other', 'host':'9.9.9.9',
      'profile':server.profile.replaceAll('8.8.8.8','9.9.9.9')});
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.notMeasured)),
      baselineMonitor: IdleBaselineMonitor(), networkReader: () async => 'wifi',
      catalogLoader: () async => PublicCatalogResult([other],false,0));
    await vm.initialize();
    final search=vm.autoConnect(); await tester.pump();
    expect(engine.connects,1);
    await tester.pump(const Duration(seconds:5)); await tester.pump(const Duration(milliseconds:200));
    expect(engine.disconnects,greaterThanOrEqualTo(1));
    expect(engine.connects,2);
    await tester.pump(const Duration(seconds:5)); await tester.pump(const Duration(milliseconds:200));
    await search;
    expect(vm.autoSelecting,isFalse);
    vm.dispose(); await engine.dispose();
  });

  test('foreign VPN blocks quick and manual connection before starting a tunnel', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('quietvpn/catalog-cache');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async =>
      call.method == 'networkContext' ? {'type': 'wifi', 'vpnPresent': true} : null);
    final engine = ControlledEngine();
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.notMeasured)),
      baselineMonitor: IdleBaselineMonitor(),
      catalogLoader: () async => const PublicCatalogResult([], false, 0));
    try {
      await vm.initialize();
      await vm.autoConnect();
      expect(vm.autoSelecting, isFalse);
      expect(engine.connects, 0);
      expect(vm.messages.last.text, contains('Отключите сторонний VPN'));
      await vm.connect(null);
      expect(engine.connects, 0);
      expect(vm.messages.where((m) => m.text.contains('Отключите сторонний VPN')).length, 1);
    } finally {
      vm.dispose(); await engine.dispose();
      messenger.setMockMethodCallHandler(channel, null);
    }
  });

  test('quick selection skips TCP preflight and attempts the real tunnel', () async {
    final engine = FailedEngine();
    var probes = 0;
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.notMeasured)),
      catalogLoader: () async => const PublicCatalogResult([], false, 0),
      networkReader: () async => 'wifi',
      autoMonitor: ServerMonitor(probe: (_) async {
        probes++; return const HealthResult(Reachability.unreachable);
      }));
    try {
      await vm.initialize(); await vm.autoConnect();
      expect(probes, 0);
      expect(engine.connects, 1);
      expect(vm.autoAttemptReports.join('\n'), isNot(contains('TCP:')));
    } finally { vm.dispose(); await engine.dispose(); }
  });

  test('local network error stops selection without penalizing any server', () async {
    final engine = BaseNetworkErrorEngine();
    final store = MemoryProfiles();
    final other = VpnServer.fromJson({...server.toJson(), 'id': 'other',
      'profile': server.profile.replaceAll('8.8.8.8', '9.9.9.9'), 'host': '9.9.9.9'});
    final vm = VpnViewModel(engine, store,
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
      catalogLoader: () async => PublicCatalogResult([other], false, 0),
      networkReader: () async => 'wifi',
      autoMonitor: ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
    try {
      await vm.initialize(); await vm.autoConnect();
      expect(engine.connects, 1);
      expect(store.selector, isNull);
      expect(vm.autoStatus, contains('ошибка выбора базовой сети'));
      expect(vm.autoAttemptReports.join('\n'), contains('Туннель не запускался'));
      expect(vm.autoAttemptReports.join('\n'), isNot(contains('после двух')));
    } finally { vm.dispose(); await engine.dispose(); }
  });
  TestWidgetsFlutterBinding.ensureInitialized();
  test('resume verification preserves session start, disconnect clears it', () async {
    final engine = ControlledEngine();
    engine.release.complete();
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
      baselineMonitor: IdleBaselineMonitor(), networkReader: () async => 'wifi');
    try {
      await vm.initialize(); vm.select(server.id); await vm.connect(null);
      engine.controller.add(const EngineEvent(ConnectionState.connected, 'verified', true));
      await Future<void>.delayed(Duration.zero);
      final started = vm.sessionClock.startedAt;
      expect(started, isNotNull);
      engine.controller.add(const EngineEvent(ConnectionState.connecting, 'rechecking'));
      await Future<void>.delayed(Duration.zero);
      expect(vm.sessionClock.startedAt, started);
      engine.controller.add(const EngineEvent(ConnectionState.connected, 'verified', true));
      await Future<void>.delayed(Duration.zero);
      expect(vm.sessionClock.startedAt, started);
      await vm.disconnect();
      expect(vm.sessionClock.startedAt, isNull);
    } finally { vm.dispose(); await engine.dispose(); }
  });

  testWidgets('quick deadline returns after 15 seconds and rejects late catalog completion', (tester) async {
    final engine = ControlledEngine();
    final catalog = Completer<PublicCatalogResult>();
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
      catalogLoader: () => catalog.future, networkReader: () async => 'wifi');
    await vm.initialize();
    var done = false;
    final search = vm.autoConnect().then((_) { done = true; });
    await tester.pump();
    await tester.pump(const Duration(seconds:16));
    await tester.pump();
    expect(done, true);
    expect(vm.autoStatus, contains('15 секунд'));
    expect(engine.connects, 0);
    catalog.complete(const PublicCatalogResult([server], false, 0));
    await tester.pump();
    await tester.pump();
    expect(engine.connects, 0);
    await search;
    vm.dispose(); await engine.dispose();
  });

  testWidgets('a hung native start cannot lock the stop button forever', (tester) async {
    final engine = ControlledEngine();
    final vm = VpnViewModel(engine, MemoryProfiles(), ServerMonitor(),
      catalogLoader: () async => const PublicCatalogResult([], false, 0),
      networkReader: () async => 'wifi', baselineMonitor: IdleBaselineMonitor());
    try {
      await vm.initialize();
      final search = vm.autoConnect();
      for (var i = 0; i < 25 && !engine.started.isCompleted; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(engine.started.isCompleted, isTrue);
      await tester.pump(const Duration(seconds: 16));
      await tester.pump();
      expect(vm.autoSelecting, isFalse);
      await tester.pump(const Duration(seconds: 13));
      await tester.pump();
      expect(vm.disconnectInProgress, isFalse);
      expect(vm.busy, isFalse, reason: 'A timed-out native start must not lock the power button');
      engine.release.complete();
      await search;
    } finally {
      if (!engine.release.isCompleted) engine.release.complete();
      vm.dispose(); await engine.dispose();
    }
  });
  test('preflight considers a good endpoint beyond the old eight-profile cutoff', () async {
    final engine = MeasuredEngine();
    final pool = [for (var n = 1; n <= 9; n++) VpnServer.fromJson({...server.toJson(),
      'id': 'node-$n', 'host': '9.9.9.$n', 'profile': server.profile.replaceAll('8.8.8.8', '9.9.9.$n')})];
    final probedHosts = <String>{};
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
      catalogLoader: () async => PublicCatalogResult(pool, false, 0), networkReader: () async => 'wifi',
      autoMonitor: ServerMonitor(probe: (s) async {
        probedHosts.add(s.host); return HealthResult(Reachability.reachable, s.host == '9.9.9.9' ? 1 : 1000);
      }));
    try {
      await vm.initialize(); await vm.autoConnect(deep:true);
      expect(probedHosts.length, 10);
      // This test covers the wide preflight funnel, not final ranking: a previously
      // verified saved profile may legitimately remain ahead of a newly probed host.
      expect(probedHosts, contains('9.9.9.9'));
      expect(engine.chosen, isNotEmpty);
      await vm.disconnect();
    } finally { vm.dispose(); await engine.dispose(); }
  });
  for (final deep in [false, true]) {
    test('desktop skips two working slow endpoints and finds a fast one: deep=$deep', () async {
      final engine = DesktopSpeedEngine();
      final pool = [for (final host in ['9.9.9.9', '1.1.1.1'])
        VpnServer.fromJson({...server.toJson(), 'id': host, 'host': host,
          'profile': server.profile.replaceAll('8.8.8.8', host)})];
      final vm = VpnViewModel(engine, MemoryProfiles(),
        ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
        catalogLoader: () async => PublicCatalogResult(pool, false, 0),
        autoMonitor: ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
      try {
        await vm.initialize(); await vm.autoConnect(deep: deep);
        expect(engine.chosen, ['8.8.8.8', '9.9.9.9', '1.1.1.1']);
        expect(vm.targetBytesPerSecond, 625000);
        expect(vm.connectionVerified, true);
        expect(vm.autoAttemptReports.where((r) => r.contains('работает, ниже цели')).length, 2);
        await vm.disconnect();
      } finally { vm.dispose(); await engine.dispose(); }
    });
  }
  test('deep search retains a working slow desktop tunnel when no faster candidate exists', () async {
    final engine = SlowDesktopEngine();
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
      baselineMonitor: IdleBaselineMonitor(),
      catalogLoader: () async => const PublicCatalogResult([], false, 0),
      autoMonitor: ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
    try {
      await vm.initialize(); await vm.autoConnect(deep: true);
      expect(engine.connects, 1);
      expect(engine.disconnects, 0);
      expect(vm.canDisconnect, isTrue);
      expect(vm.connectionVerified, isFalse);
      expect(vm.measuredBytesPerSecond, 387500);
      expect(vm.autoStatus, contains('ниже цели'));
      await vm.disconnect();
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('desktop never preserves a 3.1 Mbit reserve against an 18.2 Mbit goal', () async {
    final engine=SlowDesktopEngine();
    final vm=VpnViewModel(engine,MemoryProfiles(),ServerMonitor(),
      catalogLoader:() async=>const PublicCatalogResult([],false,0),
      autoMonitor:ServerMonitor(probe:(_)async=>const HealthResult(Reachability.reachable,1)));
    try {
      await vm.initialize();
      vm.baseline=NetworkBaseline('', 'ethernet', DateTime.now(), 3791667, 192);
      await vm.autoConnect();
      expect(engine.connects,1); expect(vm.canDisconnect,false);
      expect(vm.connectionVerified,false);
      expect(vm.autoStatus,contains('автоматически не сохранён'));
    } finally {vm.dispose();await engine.dispose();}
  });
  test('one deep invocation reaches tunnel success after staged proxy rounds without repeating endpoints', () async {
    final engine=FourthRoundEngine();
    const channel=MethodChannel('quietvpn/xray-state');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel,
      (_)async=>{'delay':10,'bytesPerSecond':900000,'quality':true});
    final pool=[for(var n=1;n<=40;n++) VpnServer.fromJson({...server.toJson(),
      'id':'round-$n','host':'9.9.9.$n','profile':server.profile.replaceAll('8.8.8.8','9.9.9.$n')})];
    final vm=VpnViewModel(engine,EmptyProfiles(),ServerMonitor(),
      catalogLoader:()async=>PublicCatalogResult(pool,false,0),networkReader:()async=>'wifi',
      autoMonitor:ServerMonitor(probe:(_)async=>const HealthResult(Reachability.reachable,1)));
    try {
      await vm.initialize();await vm.autoConnect(deep:true);
      // After 24 failed tunnel starts, recovery preserves the first working tunnel.
      expect(engine.connects,25);expect(engine.chosen.toSet().length,25);
      expect(vm.autoStatus,contains('Связь восстановлена'));
      expect(vm.connectionVerified,true);
      expect(vm.autoAttemptReports.join('\n'),contains('Раунд 3/4'));
      await vm.disconnect();
    } finally {vm.dispose();await engine.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel,null);}
  });
  test('Android proxy-lab engine also requires measured 5 Mbit minimum', () async {
    final engine=ProxyLabEngine();
    final vm=VpnViewModel(engine,MemoryProfiles(),ServerMonitor(probe:(_) async=>const HealthResult(Reachability.reachable,1)),networkReader:() async=>'wifi');
    try {
      await vm.initialize();await vm.connect(null);
      await Future<void>.delayed(const Duration(milliseconds:10));
      expect(vm.targetBytesPerSecond,625000);
      expect(vm.measuredBytesPerSecond,200000);
      expect(vm.connectionVerified,false);
      await vm.disconnect();
    } finally {vm.dispose();await engine.dispose();}
  });
  test('desktop manual connection cannot mark 1.6 Mbit as good quality', () async {
    final engine = DesktopSpeedEngine();
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
    try {
      await vm.initialize(); await vm.connect(null);
      await Future<void>.delayed(Duration.zero);
      expect(vm.state, ConnectionState.connected);
      expect(vm.connectionVerified, false);
      await vm.disconnect();
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('network baseline keeps search going past a working but insufficient VPN', () async {
    final engine = MeasuredEngine();
    final other = VpnServer.fromJson({...server.toJson(), 'id': 'fast', 'host': '9.9.9.9',
      'profile': server.profile.replaceAll('8.8.8.8', '9.9.9.9')});
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
      catalogLoader: () async => PublicCatalogResult([other], false, 0), networkReader: () async => 'wifi',
      autoMonitor: ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
    try {
      await vm.initialize();
      vm.baseline = NetworkBaseline('', 'wifi', DateTime.now(), 1000000, 10);
      await vm.autoConnect();
      expect(engine.chosen, ['8.8.8.8', '9.9.9.9']);
      expect(vm.targetBytesPerSecond, 600000);
      expect(vm.connectionVerified, true);
      await vm.disconnect();
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('Android WireGuard health uses HTTPS latency, not transfer time', () async {
    final engine = WireGuardAndroidHealthEngine();
    const channel = MethodChannel('quietvpn/xray-state');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'tunnelProbe');
      return {'delay': 7600, 'latencyMs': 37, 'quality': true, 'bytesPerSecond': 160000};
    });
    final vm = VpnViewModel(engine, WireGuardProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.notMeasured)),
      networkReader: () async => 'wifi',
      catalogLoader: () async => const PublicCatalogResult([], false, 0));
    try {
      await vm.initialize();
      await vm.connect(null);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(vm.serverHealth(wireGuardFixture)?.protocolVerified, isTrue);
      expect(vm.serverHealth(wireGuardFixture)?.milliseconds, 37,
        reason: '7.6-second transfer test is not ping');
      await vm.disconnect();
    } finally {
      vm.dispose(); await engine.dispose();
      messenger.setMockMethodCallHandler(channel, null);
    }
  });
  test('WireGuard RTT comes from Windows TUN evidence, not duplicate probing or UDP ping', () async {
    final engine = WireGuardHealthEngine();
    final vm = VpnViewModel(engine, WireGuardProfiles(), ServerMonitor(),
      networkAnalyzer: CountingNetworkAnalyzer(), baselineMonitor: IdleBaselineMonitor(),
      catalogLoader: () async => const PublicCatalogResult([], false, 0));
    try {
      await vm.initialize();
      await vm.connect(null);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(engine.connects, 1);
      expect(vm.serverHealth(wireGuardFixture)?.protocolVerified, isTrue);
      expect(vm.serverHealth(wireGuardFixture)?.milliseconds, 85);
      await vm.disconnect();
      await vm.checkServerHealth();
      expect(vm.serverHealth(wireGuardFixture)?.protocolVerified, isTrue,
        reason: 'Background catalog must not erase recent authenticated WireGuard TUN proof');
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('quick HTTPS proof retains real VPN without fabricating target speed', () async {
    final engine = HttpsOnlyQuickEngine();
    final vm = VpnViewModel(engine, MemoryProfiles(), ServerMonitor(),
      catalogLoader: () async => const PublicCatalogResult([], false, 0),
      networkReader: () async => 'wifi',
      baselineMonitor: IdleBaselineMonitor());
    try {
      await vm.initialize();
      await vm.autoConnect();
      expect(engine.connects, 1);
      expect(engine.flags, [true, false]);
      expect(vm.state, ConnectionState.connected);
      expect(vm.internetVerified, isTrue);
      expect(vm.connectionVerified, isFalse);
      expect(vm.measuredBytesPerSecond, isNull);
      expect(vm.canDisconnect, isTrue);
      expect(vm.autoStatus, contains('HTTPS подтверждён'));
      expect(vm.learningSamples, 1,
        reason: 'A confirmed HTTPS tunnel is a valid binary connection outcome for the selector; absence of a throughput measurement must not fabricate a speed feature or bytes-per-second value');
      expect(vm.learningJournal.single['outcome'], 'usable');
      expect(vm.learningJournal.single['verifiedLatencyMs'], isNull,
        reason: 'A TCP preflight must never be mistaken for HTTPS RTT');
      await vm.disconnect();
      expect(vm.internetVerified, isFalse);
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('learning reset clears persisted and in-memory evidence but preserves profiles and preferences', () async {
    final engine = ControlledEngine();
    final profiles = MemoryProfiles()
      ..selector = '{"version":4,"journal":[],"history":{},"samples":0}'
      ..attempts = 'old attempt diagnostics'
      ..protocolHealth = '{"networkKey":"wifi","entries":{}}'
      ..networkLab = '{"adaptiveRankingEnabled":false,"features":{"old":1},"recoveryHistory":[{"old":true}],"searchMetrics":[{"attempted":true}],"dpi":{"old":true},"analyses":[],"rotation":{"old":true}}';
    final vm = VpnViewModel(engine, profiles, ServerMonitor(),
      catalogLoader: () async => const PublicCatalogResult([], false, 0),
      networkReader: () async => 'wifi',
      baselineMonitor: IdleBaselineMonitor());
    try {
      await vm.initialize();
      expect(vm.searchMetrics, hasLength(1));
      expect(vm.servers, hasLength(1));
      await vm.resetLearning();

      expect(vm.learningSamples, 0);
      expect(vm.learningJournal, isEmpty);
      expect(vm.searchMetrics, isEmpty);
      expect(vm.autoAttemptReports, isEmpty);
      expect(vm.adaptiveRankingEnabled, isFalse);
      expect(vm.servers, hasLength(1), reason: 'Imported VPN profiles must survive learning reset');
      expect(profiles.selector, isNull);
      expect(profiles.attempts, isNull);
      expect(profiles.protocolHealth, isNull);
      expect(profiles.networkLab, contains('"adaptiveRankingEnabled":false'));
      for (final staleKey in ['features', 'recoveryHistory', 'searchMetrics', 'dpi', 'analyses', 'rotation']) {
        expect(profiles.networkLab, isNot(contains('"$staleKey"')));
      }
    } finally { vm.dispose(); await engine.dispose(); }
  });

  test('manual disconnect is allowed while native connect is pending', () async {
    final engine = ControlledEngine();
    final vm = VpnViewModel(engine, MemoryProfiles(), ServerMonitor(),
      catalogLoader: () async => const PublicCatalogResult([], false, 0),
      networkReader: () async => 'wifi',
      baselineMonitor: IdleBaselineMonitor());
    try {
      await vm.initialize();
      final pending = vm.connect(null);
      await engine.started.future;
      expect(vm.busy, isTrue);
      expect(vm.canDisconnect, isTrue);
      await vm.disconnect();
      expect(engine.disconnects, 1);
      engine.release.complete();
      await pending;
      expect(vm.canDisconnect, isFalse);
      expect(vm.state, ConnectionState.disconnected);
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('background HTTPS cache is reused and scoped to the physical network', () async {
    final engine=ProxyLabEngine();
    final lab=HealthLabFixture(engine);
    var network='wifi';
    final vm=VpnViewModel(engine,MemoryProfiles(),ServerMonitor(),
      healthLabFactory:(_)=>lab, networkAnalyzer:CountingNetworkAnalyzer(),baselineMonitor:IdleBaselineMonitor(),
      catalogLoader:() async=>const PublicCatalogResult([],false,0),networkReader:()async=>network);
    try {
      await vm.initialize();
      await vm.checkServerHealth();
      expect(lab.calls,1,reason:vm.backgroundStatus);
      expect(vm.serverHealth(server)?.protocolVerified,isTrue);
      expect(vm.serverHealth(server)?.milliseconds,42);
      await vm.checkServerHealth();
      expect(lab.calls,1,reason:'Fresh results must not be rechecked');
      network='mobile';
      await vm.checkServerHealth();
      expect(lab.calls,2,reason:'New network requires a new protocol handshake');
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('verified HTTPS health cache survives restart only on the same network', () async {
    final profiles = MemoryProfiles();
    final firstEngine = ProxyLabEngine();
    final firstLab = HealthLabFixture(firstEngine);
    final first = VpnViewModel(firstEngine, profiles, ServerMonitor(),
      healthLabFactory: (_) => firstLab, networkAnalyzer: CountingNetworkAnalyzer(),
      baselineMonitor: IdleBaselineMonitor(),
      catalogLoader: () async => const PublicCatalogResult([], false, 0),
      networkReader: () async => 'wifi');
    try {
      await first.initialize();
      await first.checkServerHealth();
      expect(firstLab.calls, 1);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(profiles.protocolHealth, contains('"networkKey"'));
      expect(profiles.protocolHealth, contains('"HTTPS через сервер"'));
    } finally { first.dispose(); await firstEngine.dispose(); }

    final secondEngine = ProxyLabEngine();
    final secondLab = HealthLabFixture(secondEngine);
    final second = VpnViewModel(secondEngine, profiles, ServerMonitor(),
      healthLabFactory: (_) => secondLab, networkAnalyzer: CountingNetworkAnalyzer(),
      baselineMonitor: IdleBaselineMonitor(),
      catalogLoader: () async => const PublicCatalogResult([], false, 0),
      networkReader: () async => 'wifi');
    try {
      await second.initialize();
      await second.checkServerHealth();
      expect(secondLab.calls, 0, reason: 'Fresh HTTPS evidence should be restored from encrypted storage');
      expect(second.serverHealth(server)?.protocolVerified, isTrue);
    } finally { second.dispose(); await secondEngine.dispose(); }

    final changedEngine = ProxyLabEngine();
    final changedLab = HealthLabFixture(changedEngine);
    final changed = VpnViewModel(changedEngine, profiles, ServerMonitor(),
      healthLabFactory: (_) => changedLab, networkAnalyzer: CountingNetworkAnalyzer(),
      baselineMonitor: IdleBaselineMonitor(),
      catalogLoader: () async => const PublicCatalogResult([], false, 0),
      networkReader: () async => 'mobile');
    try {
      await changed.initialize();
      await changed.checkServerHealth();
      expect(changedLab.calls, 1, reason: 'A different physical network must be measured again');
    } finally { changed.dispose(); await changedEngine.dispose(); }
  });
  test('background probe budget exhaustion is unmeasured, not unreachable', () async {
    final engine = ProxyLabEngine();
    final lab = EmptyHealthLabFixture(engine);
    final vm = VpnViewModel(engine, MemoryProfiles(), ServerMonitor(),
      healthLabFactory: (_) => lab, networkAnalyzer: CountingNetworkAnalyzer(),
      baselineMonitor: IdleBaselineMonitor(),
      catalogLoader: () async => const PublicCatalogResult([], false, 0),
      networkReader: () async => 'wifi');
    try {
      await vm.initialize();
      await vm.checkServerHealth();
      expect(lab.calls, 1);
      expect(vm.serverHealth(server)?.state, Reachability.notMeasured);
      expect(vm.serverHealth(server)?.protocolVerified, isFalse);
      await vm.checkServerHealth();
      expect(lab.calls, 1, reason: 'Interrupted checks have a short retry cooldown');
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('contextual ranking can roll back and persists its setting', () async {
    final profile = MemoryProfiles();
    final engine = MeasuredEngine();
    final vm = VpnViewModel(engine, profile, ServerMonitor(),
      networkReader: () async => 'wifi',
      catalogLoader: () async => const PublicCatalogResult([], false, 0),
      baselineMonitor: IdleBaselineMonitor());
    try {
      await vm.initialize();
      expect(vm.adaptiveRankingEnabled, isTrue);
      expect(vm.quickSuccessRate, isNull,
        reason:'No online counterfactual improvement is claimed without trials');
      await vm.setAdaptiveRankingEnabled(false);
      expect(vm.adaptiveRankingEnabled, isFalse);
      expect(profile.networkLab, contains('"adaptiveRankingEnabled":false'));
    } finally { vm.dispose(); await engine.dispose(); }
    final other = MeasuredEngine();
    final restored = VpnViewModel(other, profile, ServerMonitor(),
      networkReader: () async => 'wifi',
      catalogLoader: () async => const PublicCatalogResult([], false, 0),
      baselineMonitor: IdleBaselineMonitor());
    try {
      await restored.initialize();
      expect(restored.adaptiveRankingEnabled, isFalse);
      await restored.setAdaptiveRankingEnabled(true);
      expect(restored.adaptiveRankingEnabled, isTrue);
    } finally { restored.dispose(); await other.dispose(); }
  });
  test('server lists rank only fresh authenticated HTTPS RTT above unknown ping', () async {
    final engine = MeasuredEngine();
    final vm = VpnViewModel(engine, MemoryProfiles(), ServerMonitor(),
      networkReader: () async => 'wifi',
      catalogLoader: () async => const PublicCatalogResult([], false, 0));
    final fast = VpnServer.fromJson({...server.toJson(), 'id':'fast',
      'host':'9.9.9.9','profile':server.profile.replaceAll('8.8.8.8','9.9.9.9')});
    final slow = VpnServer.fromJson({...server.toJson(), 'id':'slow',
      'host':'1.1.1.1','profile':server.profile.replaceAll('8.8.8.8','1.1.1.1')});
    final unknown = VpnServer.fromJson({...server.toJson(), 'id':'unknown',
      'host':'4.4.4.4','profile':server.profile.replaceAll('8.8.8.8','4.4.4.4')});
    try {
      await vm.initialize();
      vm.health[fast.id] = HealthResult(Reachability.reachable, 45, 'HTTPS через сервер', DateTime.now());
      vm.health[slow.id] = HealthResult(Reachability.reachable, 210, 'HTTPS через VPN', DateTime.now());
      vm.health[unknown.id] = const HealthResult(Reachability.reachable, 2, 'TCP');
      expect(vm.sortedServers([unknown, slow, fast]).map((s)=>s.id),
        ['fast','slow','unknown']);
      vm.toggleServerSort();
      expect(vm.sortedServers([unknown, slow, fast]).map((s)=>s.id),
        ['unknown','slow','fast']);
      vm.toggleServerSort();
      vm.health[fast.id] = HealthResult(Reachability.reachable, 1, 'HTTPS через сервер',
          DateTime.now().subtract(const Duration(minutes:16)));
      expect(vm.sortedServers([unknown, slow, fast]).map((s)=>s.id),
        ['slow','unknown','fast']);
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('manually confirmed tunnel trains without multiple duplicate entries', () async {
    final engine = MeasuredEngine();
    final vm = VpnViewModel(engine, MemoryProfiles(), ServerMonitor(),
      networkReader: () async => 'wifi',
      catalogLoader: () async => const PublicCatalogResult([], false, 0),
      baselineMonitor: IdleBaselineMonitor());
    try {
      await vm.initialize();
      await vm.connect(null);
      await Future<void>.delayed(Duration.zero);
      expect(vm.internetVerified, isTrue);
      expect(vm.learningSamples, 1);
      expect(vm.learningJournal.single['outcome'], 'usable');
      await vm.disconnect();
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('quick selection keeps the first measured slow connection without reconnecting', () async {
    final engine = SlowOnlyEngine();
    final vm = VpnViewModel(engine, MemoryProfiles(), ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
      catalogLoader: () async => const PublicCatalogResult([], false, 0), networkReader: () async => 'wifi',
      autoMonitor: ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
    try {
      await vm.initialize(); await vm.autoConnect();
      expect(engine.connects, 1);
      expect(vm.state, ConnectionState.connected);
      expect(vm.connectionVerified, false); // Do not relabel a slow path as high quality.
      expect(vm.autoStatus, contains('первый рабочий'));
      expect(vm.autoAttemptReports.join('\n'), contains('работает, ниже цели'));
      expect(vm.learningJournal.single['outcome'], 'usable');
      await vm.disconnect();
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('quick search exhausts distinct same-source candidates across two rounds', () async {
    final engine = FailedEngine();
    final pool = [for (var n = 1; n <= 7; n++) VpnServer.fromJson({...server.toJson(),
      'id': 'node-$n', 'host': '9.9.9.$n', 'profile': server.profile.replaceAll('8.8.8.8', '9.9.9.$n')})];
    final vm = VpnViewModel(engine, MemoryProfiles(), ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
      catalogLoader: () async => PublicCatalogResult(pool, false, 0), networkReader: () async => 'wifi',
      autoMonitor: ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
    try {
      await vm.initialize(); await vm.autoConnect();
      expect(engine.connects, 8);
      expect(vm.state, ConnectionState.error);
      expect(vm.canDisconnect, false);
      expect(vm.learningSamples, 0,
        reason: 'Unconfirmed tunnel starts are censored and must not train server reliability');
      expect(vm.learningJournal.length, 8);
      expect(vm.learningJournal.every((row) => row['outcome'] == 'unconfirmed'), isTrue);
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('deep selection expands beyond eight servers without another click', () async {
    final engine = FailedEngine();
    final pool = [for (var n = 1; n <= 10; n++) VpnServer.fromJson({...server.toJson(),
      'id': 'node-$n', 'host': '9.9.9.$n', 'profile': server.profile.replaceAll('8.8.8.8', '9.9.9.$n')})];
    final vm = VpnViewModel(engine, EmptyProfiles(), ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
      catalogLoader: () async => PublicCatalogResult(pool, false, 0), networkReader: () async => 'wifi',
      autoMonitor: ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
    try {
      await vm.initialize(); await vm.autoConnect(deep: true);
      expect(engine.connects, 10);
      expect(vm.autoStatus, contains('Проверено 10 вариантов'));
      expect(vm.autoAttemptReports.join('\n'), isNot(contains('пропуск после двух')));
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('quick selection keeps first measured success without repeated probes or reconnect', () async {
    final engine = MeasuredEngine();
    final other = VpnServer.fromJson({...server.toJson(), 'id': 'other', 'host': '9.9.9.9',
      'profile': server.profile.replaceAll('8.8.8.8', '9.9.9.9')});
    var repeatProbes = 0;
    const channel = MethodChannel('quietvpn/xray-state');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel,
      (call) async { repeatProbes++; return null; });
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
      catalogLoader: () async => PublicCatalogResult([other], false, 0), networkReader: () async => 'wifi',
      autoMonitor: ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
    try {
      await vm.initialize(); await vm.autoConnect();
      expect(engine.connects, 1); expect(engine.disconnects, 0);
      expect(repeatProbes, 0); expect(vm.connectionVerified, true);
      expect(vm.learningSamples, 1);
      await vm.disconnect();
    } finally {
      vm.dispose(); await engine.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    }
  });
  test('next quick search tries the saved verified profile before the failed one', () async {
    final profiles = MemoryProfiles();
    final other = VpnServer.fromJson({...server.toJson(), 'id': 'other', 'host': '9.9.9.9',
      'profile': server.profile.replaceAll('8.8.8.8', '9.9.9.9')});
    for (var round = 0; round < 2; round++) {
      final engine = RetryEngine();
      final vm = VpnViewModel(engine, profiles,
        ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
        catalogLoader: () async => PublicCatalogResult([other], false, 0), networkReader: () async => 'wifi',
        autoMonitor: ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
      try {
        await vm.initialize();
        if (round == 1) expect(vm.autoAttemptReports.join(), contains('Предыдущий подбор'));
        await vm.autoConnect();
        expect(vm.connectionVerified, true);
        expect(engine.chosen, round == 0 ? ['8.8.8.8', '9.9.9.9'] : ['9.9.9.9']);
        await vm.disconnect();
      } finally { vm.dispose(); await engine.dispose(); }
    }
  });
  testWidgets('network analysis starts automatically and refreshes after network change', (tester) async {
    final engine=ProxyLabEngine(), analyzer=CountingNetworkAnalyzer();
    final access=CountingAccessMonitor();
    var network='wifi';
    final vm=VpnViewModel(engine,EmptyProfiles(),
      ServerMonitor(probe:(_) async=>const HealthResult(Reachability.reachable,1)),
      accessMonitor:access,networkAnalyzer:analyzer,baselineMonitor:IdleBaselineMonitor(),networkReader:()async=>network,
      catalogLoader:()async=>const PublicCatalogResult([],false,0));
    await tester.pumpWidget(MaterialApp(home:HomePage(vm)));
    await tester.pump();
    expect(find.text('Исследовать Wi-Fi / LTE / Ethernet'),findsNothing);
    await tester.pump(const Duration(seconds:1));
    await tester.pump();
    expect(analyzer.contexts.map((c)=>c.type),['wifi']);
    network='mobile';
    await tester.pump(const Duration(seconds:30));
    await tester.pump();
    expect(analyzer.contexts.map((c)=>c.type),['wifi','mobile']);
    expect(vm.networkAnalysis!.key,contains('mobile'));
    expect(access.contexts.map((c)=>c.type),['wifi','mobile']);
    expect(vm.networkAnalysisReport,contains('Возможны ограничения сети'));
    await tester.pumpWidget(const SizedBox.shrink());await engine.dispose();
  });
  testWidgets('automatic search with no imports never asks for a manual server', (tester) async {
    final engine=AutoEngine(),catalog=Completer<PublicCatalogResult>();
    final vm=VpnViewModel(engine,EmptyProfiles(),
      ServerMonitor(probe:(_) async=>const HealthResult(Reachability.reachable,1)),
      catalogLoader:()=>catalog.future,networkReader:()async=>'wifi');
    await tester.pumpWidget(MaterialApp(home:HomePage(vm)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1100));
    await tester.pump();
    final search=vm.autoConnect();await tester.pump();
    expect(vm.autoSelecting,true);
    expect(find.text('ИИ поиск…'),findsOneWidget);
    expect(find.text('Выберите сервер'),findsNothing);
    expect(find.text('Автоподбор или свой сервер'),findsNothing);
    final fill = find.byKey(const ValueKey('search-button-progress'));
    expect(fill, findsOneWidget);
    final before = tester.widget<FractionallySizedBox>(fill).widthFactor!;
    vm.searchProgress.startedAt = DateTime.now().subtract(const Duration(seconds: 2));
    await tester.pump(const Duration(seconds: 1));
    expect(tester.widget<FractionallySizedBox>(fill).widthFactor, greaterThan(before));
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.byType(FloatingActionButton),findsNothing);
    await vm.cancelAutoSelection();
    catalog.complete(const PublicCatalogResult([],false,0));
    await tester.pump();await search;
    await tester.pumpWidget(const SizedBox.shrink());await engine.dispose();
  });
  test('foreground keep-alive is acquired once and released after deep search', () async {
    final engine = SearchKeepAliveEngine(), catalog = Completer<PublicCatalogResult>();
    final vm = VpnViewModel(engine, EmptyProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
      catalogLoader: () => catalog.future, networkReader: () async => 'wifi',
      baselineMonitor: IdleBaselineMonitor());
    try {
      await vm.initialize();
      final search = vm.autoConnect(deep:true);
      for (var i=0; i<15 && engine.starts==0; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(engine.starts,1);
      expect(engine.lastDeep,isTrue);
      vm.setForeground(false);
      expect(vm.autoSelecting,isTrue);
      expect(engine.stops,0);
      vm.setForeground(true);
      catalog.complete(const PublicCatalogResult([], false, 0));
      await search;
      expect(engine.stops,1);
      expect(vm.autoSelecting,isFalse);
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('notification Stop cancels a search while the UI is backgrounded', () async {
    final engine = SearchKeepAliveEngine(), catalog = Completer<PublicCatalogResult>();
    final vm = VpnViewModel(engine, EmptyProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
      catalogLoader: () => catalog.future, networkReader: () async => 'wifi',
      baselineMonitor: IdleBaselineMonitor());
    try {
      await vm.initialize();
      final search = vm.autoConnect(deep: true);
      for (var i = 0; i < 15 && engine.starts == 0; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(engine.starts, 1);
      vm.setForeground(false);
      expect(vm.autoSelecting, isTrue);
      engine.cancelFromNotification();
      for (var i = 0; i < 15 && vm.autoStatus != 'Подбор остановлен пользователем'; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(vm.autoStatus, 'Подбор остановлен пользователем');
      catalog.complete(const PublicCatalogResult([], false, 0));
      await search;
      expect(vm.autoSelecting, isFalse);
      expect(engine.stops, 1);
      expect(engine.connects, 0);
    } finally { vm.dispose(); await engine.dispose(); }
  });
  testWidgets('notification shade and screen lock preserve active AI search', (tester) async {
    final engine = AutoEngine(), catalog = Completer<PublicCatalogResult>();
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
      catalogLoader: () => catalog.future, networkReader: () async => 'wifi');
    await tester.pumpWidget(MaterialApp(home: HomePage(vm)));
    await tester.pump();
    expect(vm.ready, true);
    final search = vm.autoConnect(deep: true);
    await tester.pump();
    expect(vm.autoSelecting, true);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(vm.autoStatus, isNot('Подбор остановлен'));
    expect(vm.autoSelecting, true);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(vm.autoStatus, isNot('Подбор остановлен'));
    expect(engine.disconnects, 0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(vm.autoSelecting, isTrue);
    expect(engine.disconnects, 0);
    // A task removed from Recents detaches its Activity. The retained
    // FlutterEngine must not interpret this as a user-initiated Stop.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.detached);
    await tester.pump();
    expect(vm.autoSelecting, isTrue);
    expect(engine.disconnects, 0);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(vm.autoSelecting, isTrue);
    await vm.cancelAutoSelection();
    catalog.complete(const PublicCatalogResult([], false, 0));
    await tester.pump(); await search;
    expect(engine.connects, 0);
    expect(vm.autoStatus, 'Подбор остановлен пользователем');
    await tester.pumpWidget(const SizedBox.shrink());
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await engine.dispose();
  });

  for(final reject in [false,true]) {
    test('automatic idle handover switches once, with rollback on failed verification: $reject',() async {
      final engine=Platform.isWindows ? WindowsReserveEngine(rejectReserve:reject) : ReserveEngine(rejectReserve:reject);
      final other=VpnServer.fromJson({...server.toJson(),'id':'reserve','host':'9.9.9.9',
        'profile':server.profile.replaceAll('8.8.8.8','9.9.9.9')});
      final lab=ReserveLabFixture(engine);
      final vm=VpnViewModel(engine,MemoryProfiles(),ServerMonitor(),
        catalogLoader:()async=>PublicCatalogResult([other],false,0),
        reserveLabFactory:(_)=>lab,
        smartIdlePolicy:SmartIdlePolicy(idleAfter:Duration.zero,measurementWindow:Duration.zero));
      try {
        await vm.initialize();await vm.connect(null);await Future<void>.delayed(Duration.zero);
        vm.setReserveEnabled(true);
        if (Platform.isWindows) {
          final expectedSwitches = reject ? 3 : 2;
          for(var i=0;i<500 && (engine.chosen.length<expectedSwitches || vm.autoSelecting);i++) {
            await Future<void>.delayed(const Duration(milliseconds:10));
          }
          expect(engine.connects,expectedSwitches,reason:'Windows handover must run through the WFP-gated native path');
          expect(engine.disconnects,reject ? 2 : 1);
          expect(vm.state,ConnectionState.connected);
          expect(vm.connectionVerified,true);
          expect(vm.reserveStatus,contains(reject ? 'восстановлен' : 'переключён'));
          expect((engine as TrafficGateHost).trafficGateActive,isFalse,reason:'WFP gate must release only after verified candidate or rollback');
        } else {
          final expectedConnects=reject?3:2;
          for(var i=0;i<500 && engine.connects<expectedConnects;i++) {
            await Future<void>.delayed(const Duration(milliseconds:10));
          }
          expect(engine.connects,expectedConnects,reason:'idle monitor should trigger a candidate check');
          expect(engine.disconnects,reject?2:1);
          expect(vm.state,ConnectionState.connected);
          expect(vm.connectionVerified,true);
          expect(vm.reserveStatus,contains(reject?'Возврат подтверждён':'Переход подтверждён'));
        }
        await vm.disconnect();
      } finally {vm.dispose();await engine.dispose();}
    });
  }
  for (final event in [ConnectionState.error, ConnectionState.disconnected]) {
    test('hard drop activates saved reserve while desktop window is hidden: $event', () async {
      final engine = ReserveEngine();
      final other = VpnServer.fromJson({...server.toJson(), 'id':'reserve', 'host':'9.9.9.9',
        'profile':server.profile.replaceAll('8.8.8.8','9.9.9.9')});
      final lab = ReserveLabFixture(engine);
      final vm = VpnViewModel(engine, MemoryProfiles(), ServerMonitor(), baselineMonitor: IdleBaselineMonitor(),
        catalogLoader:() async => PublicCatalogResult([other], false, 0), reserveLabFactory:(_) => lab);
      try {
        await vm.initialize(); await vm.connect(null); await Future<void>.delayed(Duration.zero);
        vm.setReserveEnabled(true); await vm.checkReserve();
        vm.setForeground(false);
        engine.controller.add(EngineEvent(event, 'lost transport'));
        for (var i=0; i<100 && (engine.connects<2 || vm.autoSelecting); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(engine.connects, 2);
        expect(engine.chosen.last, '9.9.9.9');
        expect(vm.connectionVerified, true);
        expect(vm.reserveStatus, contains('Связь восстановлена'));
        await vm.disconnect();
      } finally { vm.dispose(); await engine.dispose(); }
    });
  }
  test('saved reserve is not activated after physical network changes', () async {
    if (Platform.isWindows) return; // Native WFP handover does not use CandidateLab.
    final engine = ReserveEngine(); var network = 'wifi';
    final gate = Completer<void>();
    final lab = ReserveLabFixture(engine, gate:gate);
    final other = VpnServer.fromJson({...server.toJson(), 'id':'reserve', 'host':'9.9.9.9',
      'profile':server.profile.replaceAll('8.8.8.8','9.9.9.9')});
    final vm = VpnViewModel(engine, MemoryProfiles(), ServerMonitor(), networkReader:() async => network,
      baselineMonitor: IdleBaselineMonitor(), catalogLoader:() async => PublicCatalogResult([other], false, 0),
      reserveLabFactory:(_) => lab);
    try {
      await vm.initialize(); await vm.connect(null); await Future<void>.delayed(Duration.zero);
      vm.setReserveEnabled(true);
      final checking = vm.checkReserve();
      await lab.entered.future.timeout(const Duration(seconds: 2));
      network = 'mobile';
      gate.complete();
      await checking;
      engine.controller.add(const EngineEvent(ConnectionState.error, 'lost'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(engine.connects, 1); expect(vm.connectionVerified, false);
      expect(vm.reserveStatus, contains('Сеть изменилась'));
    } finally { if (!gate.isCompleted) gate.complete(); vm.dispose(); await engine.dispose(); }
  });
  test('manual disconnect during reserve activation stops the late connection', () async {
    final engine = Platform.isWindows ? WindowsDelayedRecoveryEngine() : DelayedRecoveryEngine();
    final other = VpnServer.fromJson({...server.toJson(), 'id':'reserve', 'host':'9.9.9.9',
      'profile':server.profile.replaceAll('8.8.8.8','9.9.9.9')});
    final vm = VpnViewModel(engine, MemoryProfiles(), ServerMonitor(), baselineMonitor: IdleBaselineMonitor(),
      catalogLoader:() async => PublicCatalogResult([other], false, 0),
      reserveLabFactory:(_) => ReserveLabFixture(engine));
    try {
      await vm.initialize(); await vm.connect(null); await Future<void>.delayed(Duration.zero);
      vm.setReserveEnabled(true);
      if (Platform.isWindows) {
        // Windows validates a reserve by entering the native WFP handover
        // directly from checkReserve. Start it without awaiting so manual
        // disconnect can cancel the in-flight native switch.
        final checking = vm.checkReserve();
        await engine.recoveryStarted.future.timeout(const Duration(seconds: 2));
        final disconnecting = vm.disconnect();
        engine.releaseRecovery.complete();
        await Future.wait([checking, disconnecting]);
        expect(vm.state, ConnectionState.disconnected);
        expect(vm.connectionVerified, false);
        expect(engine.connects, 1, reason: 'Cancelled WFP handover must not start the candidate tunnel');
        expect(engine.disconnects, 1);
      } else {
        await vm.checkReserve();
        engine.controller.add(const EngineEvent(ConnectionState.error, 'lost'));
        await engine.recoveryStarted.future.timeout(const Duration(seconds: 2));
        final disconnecting = vm.disconnect();
        engine.releaseRecovery.complete();
        await disconnecting;
        for (var i=0; i<100 && vm.autoSelecting; i++) { await Future<void>.delayed(const Duration(milliseconds: 10)); }
        expect(vm.state, ConnectionState.disconnected); expect(vm.connectionVerified, false);
        expect(engine.connects, 2); expect(engine.disconnects, 2);
      }
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('slow reserve after hard drop is stopped without reconnect loop', () async {
    final engine = ReserveEngine(rejectReserve: true);
    final other = VpnServer.fromJson({...server.toJson(), 'id':'reserve', 'host':'9.9.9.9',
      'profile':server.profile.replaceAll('8.8.8.8','9.9.9.9')});
    final vm = VpnViewModel(engine, MemoryProfiles(), ServerMonitor(), baselineMonitor: IdleBaselineMonitor(),
      catalogLoader:() async => PublicCatalogResult([other], false, 0),
      reserveLabFactory:(_) => ReserveLabFixture(engine));
    try {
      await vm.initialize(); await vm.connect(null); await Future<void>.delayed(Duration.zero);
      vm.setReserveEnabled(true); await vm.checkReserve();
      engine.controller.add(const EngineEvent(ConnectionState.error, 'lost'));
      for (var i=0; i<100 && (engine.connects<2 || vm.autoSelecting); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(engine.connects, 2); expect(vm.canDisconnect, false);
      expect(vm.connectionVerified, false); expect(vm.reserveStatus, contains('Резерв не подтвердился'));
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('manual disconnect during reserve search cannot reconnect',() async {
    final engine=ReserveEngine(),gate=Completer<void>();
    final other=VpnServer.fromJson({...server.toJson(),'id':'reserve','host':'9.9.9.9',
      'profile':server.profile.replaceAll('8.8.8.8','9.9.9.9')});
    final lab=ReserveLabFixture(engine,gate:gate);
    final vm=VpnViewModel(engine,MemoryProfiles(),ServerMonitor(),
      catalogLoader:()async=>PublicCatalogResult([other],false,0),reserveLabFactory:(_)=>lab);
    try {
      await vm.initialize();await vm.connect(null);await Future<void>.delayed(Duration.zero);
      vm.setReserveEnabled(true);
      final pending=vm.checkReserve();await lab.entered.future;
      await vm.disconnect();gate.complete();await pending;
      expect(engine.connects,1);expect(vm.state,ConnectionState.disconnected);
    } finally {vm.dispose();await engine.dispose();}
  });

  test('deep desktop search preserves a session that meets the goal three times', () async {
    final engine = StableGoalEngine();
    final other = VpnServer.fromJson({...server.toJson(), 'id': 'other', 'host': '9.9.9.9',
      'profile': server.profile.replaceAll('8.8.8.8', '9.9.9.9')});
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
      catalogLoader: () async => PublicCatalogResult([other], false, 0),
      autoMonitor: ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
    try {
      await vm.initialize();
      vm.baseline = NetworkBaseline('', 'ethernet', DateTime.now(), 2375000, 350);
      await vm.autoConnect(deep: true);
      expect(engine.connects, 1);
      expect(engine.disconnects, 0);
      expect(vm.state, ConnectionState.connected);
      expect(vm.connectionVerified, true);
      expect(vm.measuredBytesPerSecond, 4000000);
      expect(vm.autoStatus, contains('3 замерах'));
      await vm.disconnect();
    } finally { vm.dispose(); await engine.dispose(); }
  });

  test('deep selection keeps the fastest live finalist without reconnecting', () async {
    final engine = MeasuredEngine();
    const channel = MethodChannel('quietvpn/xray-state');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel,
      (call) async => {'delay': 100, 'quality': true, 'bytesPerSecond': engine.currentSpeed});
    final other = VpnServer.fromJson({...server.toJson(), 'id': 'fast', 'host': '9.9.9.9',
      'profile': server.profile.replaceAll('8.8.8.8', '9.9.9.9')});
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
      catalogLoader: () async => PublicCatalogResult([other], false, 0), networkReader: () async => 'wifi',
      autoMonitor: ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
    try {
      await vm.initialize(); await vm.autoConnect(deep: true);
      expect(engine.connects, 2);
      expect(engine.disconnects, 1);
      expect(engine.chosen.last, '9.9.9.9');
      expect(vm.learningSamples, 2);
      expect(vm.learningJournal.length, 2);
      expect(vm.connectionVerified, true);
      await vm.disconnect();
    } finally {
      vm.dispose(); await engine.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    }
  });
  for (final permanent in [false, true]) {
    test('finalist restoration reports failures and retries: permanent=$permanent', () async {
      final engine = RestoreEngine(permanent: permanent);
      const channel = MethodChannel('quietvpn/xray-state');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel,
        (call) async => {'delay': 100, 'quality': true, 'bytesPerSecond': engine.currentSpeed});
      final other = VpnServer.fromJson({...server.toJson(), 'id': 'other', 'host': '9.9.9.9',
        'profile': server.profile.replaceAll('8.8.8.8', '9.9.9.9')});
      final store = MemoryProfiles();
      final vm = VpnViewModel(engine, store,
        ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
        catalogLoader: () async => PublicCatalogResult([other], false, 0), networkReader: () async => 'wifi',
        autoMonitor: ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
      try {
        await vm.initialize(); await vm.autoConnect(deep: true);
        expect(engine.connects, permanent ? 6 : 5);
        expect(store.attempts, contains('Восстановление 1'));
        expect(store.attempts, contains('restore fixture failure'));
        if (permanent) {
          expect(vm.state, ConnectionState.error);
          expect(vm.connectionVerified, false);
          expect(vm.measuredBytesPerSecond, isNull);
          expect(vm.autoStatus, contains('повторное подключение не прошло'));
        } else {
          expect(vm.state, ConnectionState.connected);
          expect(engine.chosen.last, '8.8.8.8');
          expect(vm.connectionVerified, true);
          await vm.disconnect();
          expect(vm.connectionVerified, false);
          expect(vm.measuredBytesPerSecond, isNull);
          expect(vm.connectionStage, isNull);
        }
      } finally {
        vm.dispose(); await engine.dispose();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      }
    });
  }
  test('cancellation during repeated measurement neither trains nor reconnects', () async {
    final engine = MeasuredEngine(), probe = Completer<Map<String, dynamic>>();
    final probing = Completer<void>();
    const channel = MethodChannel('quietvpn/xray-state');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel,
      (call) { probing.complete(); return probe.future; });
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
      catalogLoader: () async => const PublicCatalogResult([], false, 0), networkReader: () async => 'wifi',
      autoMonitor: ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
    try {
      await vm.initialize(); final task = vm.autoConnect(deep: true);
      await probing.future; await vm.cancelAutoSelection();
      probe.complete({'delay': 100, 'quality': true, 'bytesPerSecond': 900000});
      await task;
      expect(vm.learningSamples, 0);
      expect(vm.learningJournal, isEmpty);
      expect(engine.connects, 1);
      expect(vm.canDisconnect, false);
    } finally {
      vm.dispose(); await engine.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    }
  });
  test('VPN metadata change after a failed candidate does not cancel the next attempt', () async {
    final engine = NetworkMetadataEngine();
    final other = VpnServer.fromJson({...server.toJson(), 'id': 'second', 'host': '9.9.9.9',
      'profile': server.profile.replaceAll('8.8.8.8', '9.9.9.9')});
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
      catalogLoader: () async => PublicCatalogResult([other], false, 0),
      networkReader: () async => engine.tunnel && engine.connects == 1 ? 'other' : 'wifi',
      autoMonitor: ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
    try {
      await vm.initialize(); vm.filterProtocol('wireguard'); await vm.autoConnect();
      expect(engine.connects, 2);
      expect(vm.connectionVerified, true);
      expect(vm.protocolFilter, isNull);
      expect(vm.autoPlan, contains('vless'));
      await vm.disconnect();
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('auto selection retries a failed tunnel then stops on verified HTTPS', () async {
    final engine = AutoEngine();
    final other = VpnServer.fromJson({...server.toJson(), 'id': 'second', 'host': '9.9.9.9',
      'profile': server.profile.replaceAll('8.8.8.8', '9.9.9.9')});
    final monitor = ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1));
    final vm = VpnViewModel(engine, MemoryProfiles(), monitor,
      catalogLoader: () async => PublicCatalogResult([other], false, 0), networkReader: () async => 'wifi',
      autoMonitor: ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
    try {
      await vm.initialize(); await vm.autoConnect();
      expect(engine.connects, 2);
      expect(engine.disconnects, 1);
      expect(vm.connectionVerified, true);
      expect(vm.state, ConnectionState.connected);
      expect(vm.autoSelecting, false);
      await vm.disconnect();
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('auto selection skips a connected server whose transfer quality is insufficient', () async {
    final engine = SlowFirstEngine();
    final other = VpnServer.fromJson({...server.toJson(), 'id': 'fast', 'host': '9.9.9.9',
      'profile': server.profile.replaceAll('8.8.8.8', '9.9.9.9')});
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
      catalogLoader: () async => PublicCatalogResult([other], false, 0), networkReader: () async => 'wifi',
      autoMonitor: ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
    try {
      await vm.initialize(); await vm.autoConnect();
      expect(engine.connects, 2);
      expect(engine.disconnects, 1);
      expect(vm.connectionVerified, true);
      await vm.disconnect();
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('cancelling while loading the catalog never starts a VPN', () async {
    final engine = AutoEngine(), catalog = Completer<PublicCatalogResult>();
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)),
      catalogLoader: () => catalog.future, networkReader: () async => 'wifi');
    try {
      await vm.initialize(); final task = vm.autoConnect();
      await Future<void>.delayed(Duration.zero);
      await vm.cancelAutoSelection(); catalog.complete(const PublicCatalogResult([], false, 0));
      await task;
      expect(engine.connects, 0);
      expect(vm.autoSelecting, false);
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('native permission errors retain an actionable message', () async {
    final engine = ControlledEngine();
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
    try {
      await vm.initialize();
      final attempt = vm.connect(null);
      await engine.started.future;
      engine.release.completeError(PlatformException(code: 'permission', message: 'Разрешение VPN отклонено'));
      await attempt;
      expect(vm.state, ConnectionState.error);
      expect(vm.message, 'Разрешение VPN отклонено');
      expect(engine.disconnects, 1);
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('double connect is dropped while the native start is in progress', () async {
    final engine = ControlledEngine();
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
    try {
      await vm.initialize();
      final first = vm.connect(null);
      await engine.started.future;
      await vm.connect(null);
      expect(engine.connects, 1);
      engine.release.complete(); await first;
      await vm.disconnect();
      expect(vm.state, ConnectionState.disconnected);
      expect(vm.canDisconnect, isFalse);
    } finally { vm.dispose(); await engine.dispose(); }
  });
  test('native error during start is cleaned up after start returns, not concurrently', () async {
    final engine = ControlledEngine();
    final vm = VpnViewModel(engine, MemoryProfiles(),
      ServerMonitor(probe: (_) async => const HealthResult(Reachability.reachable, 1)));
    try {
      await vm.initialize();
      final attempt = vm.connect(null);
      await engine.started.future;
      engine.controller.add(const EngineEvent(ConnectionState.error, 'fixture failure'));
      await Future<void>.delayed(Duration.zero);
      expect(engine.disconnects, 0);
      engine.release.complete(); await attempt;
      expect(engine.disconnects, 1);
      expect(vm.state, ConnectionState.error);
      expect(vm.canDisconnect, isFalse);
    } finally { vm.dispose(); await engine.dispose(); }
  });
}

