import '../core/presentation_state.dart';
import '../core/handover_policy.dart';
import '../core/search_rotation.dart';
import '../core/search_trace.dart';
import '../core/dpi_probe.dart';
import '../core/feature_stats.dart';
import '../core/resolve_cache.dart';
import '../core/endpoint_limiter.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import '../core/models.dart';
import '../core/traffic.dart';
import '../core/smart_idle_policy.dart';
import '../core/profile_policy.dart';
import '../core/server_monitor.dart';
import '../data/profile_store.dart';
import '../data/public_catalog.dart';
import '../core/adaptive_selector.dart';
import '../core/contextual_search.dart';
import '../core/connection_strategy.dart';
import '../core/network_analysis.dart';
import '../core/network_access.dart';
import '../core/recovery_search.dart';
import '../core/candidate_lab.dart';
import '../core/selection_policy.dart';
import '../platform/candidate_host.dart';
import '../core/network_context.dart';
import '../core/network_baseline.dart';
import '../core/speed_policy.dart';
import '../platform/vpn_engine.dart';
import '../platform/desktop_capabilities.dart';
import '../core/site_bypass.dart';
import '../core/xray_failure.dart';

class VpnViewModel extends ChangeNotifier {
  // Keep the quick search bounded; engine startup failures must be surfaced
  // promptly instead of extending the user-visible wait.
  static const Duration quickSearchBudget = Duration(seconds: 15);
  static const Duration quickCandidateAttempt = Duration(seconds: 5);
  VpnViewModel(this.engine, this.store, this.monitor, {
    Future<PublicCatalogResult> Function()? catalogLoader, NetworkAccessMonitor? accessMonitor, NetworkAnalyzer? networkAnalyzer, BaselineMonitor? baselineMonitor,
    CandidateLab Function(CandidateHost)? healthLabFactory, CandidateLab Function(ReserveCandidateHost)? reserveLabFactory, DateTime Function()? reserveClock,
    Future<String> Function()? networkReader, ServerMonitor? autoMonitor, ServerMonitor? backgroundMonitor, DpiProbe? dpiProbe,
    SmartIdlePolicy? smartIdlePolicy,
  }) : _idlePolicy=smartIdlePolicy??SmartIdlePolicy(), _dpiProbe=dpiProbe??DpiProbe(), _accessMonitor=accessMonitor??NetworkAccessMonitor(), _healthLabFactory=healthLabFactory, _baselineMonitor=baselineMonitor??BaselineMonitor(), _networkAnalyzer=networkAnalyzer??NetworkAnalyzer(), _reserveLabFactory=reserveLabFactory, _reserveNow=reserveClock??DateTime.now,
       _catalogLoader = catalogLoader ?? PublicCatalog.shared.load,
       _autoRefreshCatalog = catalogLoader == null,
       _quickCatalogLoader = catalogLoader ?? PublicCatalog.shared.local,
       _networkReader = networkReader, _autoMonitor = autoMonitor ?? ServerMonitor(tcpOnly: true, icmpForUdp: Platform.isAndroid),
       _backgroundMonitor = backgroundMonitor ?? ServerMonitor(tcpOnly: true, icmpForUdp: Platform.isAndroid);
  final Future<PublicCatalogResult> Function() _catalogLoader;
  final bool _autoRefreshCatalog;
  Future<void> _refreshRecoveryCatalog() async {
    if (!_autoRefreshCatalog || _disposed || autoSelecting || busy) return;
    try {
      await PublicCatalog.shared.refreshRecovery();
      if (_disposed) return;
      _healthCatalog = (await PublicCatalog.shared.local()).servers;
    } catch (_) { /* Validated snapshots and bundled feed remain available. */ }
  }
  final Future<PublicCatalogResult> Function() _quickCatalogLoader;
  bool _quickDraining = false, _quickAutoSearch = false;
  StreamSubscription<void>? _searchCancelSubscription;
  StreamSubscription<void>? _smartIdleStopSubscription;
  bool _smartIdleKeepAliveState = false;
  final Future<String> Function()? _networkReader;
  final VpnEngine engine;
  final ProfileStore store;
  final ServerMonitor monitor;
  List<VpnServer> _imports = [];
  List<VpnServer> get servers => _imports;
  bool fastestFirst = true;
  List<VpnServer>? _filteredCache;
  void _invalidateServerList() { _filteredCache = null; }
  List<VpnServer> get filtered => _filteredCache ??= sortedServers(servers.where((s) =>
      (country == null || s.country == country) &&
      (protocolFilter == null || s.protocol == protocolFilter)));

  /// Only verified, fresh HTTPS responses are sorted as latency values.
  /// Unknown, TCP-only, expired and WireGuard-unprobed profiles stay below
  /// measured servers, in their original order (no fictional ping).
  List<VpnServer> sortedServers(Iterable<VpnServer> input) {
    final indexed = input.toList().asMap().entries.toList();
    if (!fastestFirst) return indexed.map((e) => e.value).toList();
    int? ms(VpnServer server) {
      final result = serverHealth(server);
      if (result?.protocolVerified == true) return result?.milliseconds;
      if (server.protocol == 'wireguard' && result?.state == Reachability.reachable && result?.method.startsWith('ICMP до узла') == true) return result?.milliseconds;
      return null;
    }
    indexed.sort((a, b) {
      final left = ms(a.value), right = ms(b.value);
      if (left == null && right == null) return a.key.compareTo(b.key);
      if (left == null) return 1;
      if (right == null) return -1;
      final cmp = left.compareTo(right);
      return cmp == 0 ? a.key.compareTo(b.key) : cmp;
    });
    return indexed.map((e) => e.value).toList();
  }
  void toggleServerSort() { fastestFirst = !fastestFirst; _invalidateServerList(); _notify(); }
  Map<String, HealthResult> health = {};
  ConnectionState state = ConnectionState.disconnected;
  String? selectedId, country, message, protocolFilter;
  VpnServer? activeServer;
  bool busy = false, ready = false;
  bool autoSelecting = false, connectionVerified = false, internetVerified = false;
  bool get disconnectInProgress => _stopping || _quickDraining;
  final sessionClock = SessionClock();
  final searchProgress = SearchProgress();
  final List<ConnectionMessage> _messages = [];
  List<ConnectionMessage> get messages => List.unmodifiable(_messages);
  int _messageId = 0;
  String? _lastActivity, _lastAdvice;
  ConnectionState? _lastState;
  void postMessage(String text, {bool error = false}) {
    _appendMessage(text, error: error);
    _notify();
  }
  void _appendMessage(String text, {bool error = false}) {
    if (_messages.isNotEmpty && _messages.last.text == text) return;
    _messages.add(ConnectionMessage(++_messageId, text, error: error));
    if (_messages.length > 100) _messages.removeAt(0);
  }
  String? autoStatus;
  int _autoEpoch = 0;
  AdaptiveSelector _selector = AdaptiveSelector();
  bool adaptiveRankingEnabled = true;
  int get learnedSources => _selector.sourceReliability.learnedSources;
  Future<void> setAdaptiveRankingEnabled(bool enabled) async {
    if (autoSelecting || busy) return;
    adaptiveRankingEnabled = enabled;
    _labStorage['adaptiveRankingEnabled'] = enabled;
    await _saveLab();
    _notify();
  }
  /// Descriptive metrics only: policies were NOT randomized, so these are
  /// not unbiased counterfactual estimates of which selector is better.
  List<Map<String,dynamic>> get searchMetrics => List.unmodifiable(
    (_labStorage['searchMetrics'] as List? ?? [])
      .whereType<Map>().map((e) => Map<String,dynamic>.from(e)));
  double? get quickSuccessRate {
    final done = searchMetrics.where((e)=>e['deep'] == false && e['attempted'] == true).toList();
    if (done.isEmpty) return null;
    return done.where((e)=>e['verifiedWithin15Seconds'] == true).length / done.length;
  }
  /// Descriptive, not an unbiased comparison: connection opportunities
  /// differ and we cannot know the outcome of servers we did not try.
  String get quickPolicyReport {
    final parts = <String>[];
    for (final mode in ['contextual', 'legacy']) {
      final records = searchMetrics.where((e) => e['deep'] == false &&
          e['policy'] == mode && e['attempted'] == true).toList();
      final label = mode == 'contextual' ? 'Контекстный' : 'Прежний';
      if (records.isEmpty) {
        parts.add('$label: нет измерений');
      } else {
        final verified = records.where((e) => e['verifiedWithin15Seconds'] == true).length;
        final durations = records.map((e) => (e['elapsedMs'] as num?)?.toInt() ?? 0).toList()
          ..sort();
        parts.add('$label: $verified/${records.length} быстрых подключений · '
          'медиана ${(durations[durations.length ~/ 2] / 1000).toStringAsFixed(1)} с');
      }
    }
    return parts.join('\n');
  }
  final ServerMonitor _autoMonitor;
  /// Funnel diagnostics of the latest search round (stage in/out counts and ms).
  final SearchTrace searchTrace = SearchTrace();
  /// host:port endpoints that refused TCP on the current network. Only a
  /// 10-minute ordering hint (never a veto) and never written to the journal.
  final Map<String, DateTime> _endpointDown = {};
  String? _endpointDownNetwork;
  final ServerMonitor _backgroundMonitor;
  final Map<String, HealthResult> _backgroundHealth = {};
  DateTime? _backgroundMeasuredAt;
  NetworkContext? _backgroundContext;
  Timer? _backgroundTimer;
  int _backgroundEpoch = 0;
  String? backgroundStatus;
  final CandidateLab Function(CandidateHost)? _healthLabFactory;
  CandidateLab? _healthLab;
  Future<void>? _healthPending, _healthStopping;
  List<VpnServer>? _healthCatalog;
  final Map<String, HealthResult> _protocolHealth = {};
  NetworkContext? _healthContext;
  int backgroundChecked = 0, backgroundTotal = 0;
  bool _healthQueueIdle = false;
  HealthResult? serverHealth(VpnServer server) => _protocolHealth[ConnectionStrategy.profileKey(server)] ?? health[server.id];
  void registerHealthCatalog(List<VpnServer> catalog) {
    _healthCatalog = catalog;
    _scheduleBackgroundPreflight(immediate: true);
  }
  Future<void> _stopHealthChecks() {
    if (_healthStopping != null) return _healthStopping!;
    _backgroundTimer?.cancel(); _backgroundEpoch++;
    final lab = _healthLab, pending = _healthPending;
    if (lab == null || pending == null) return Future<void>.value();
    return _healthStopping = (() async {
      await lab.cancel();
      await pending;
    })().whenComplete(() { _healthStopping = null; });
  }
  final BaselineMonitor _baselineMonitor;
  Timer? _baselineTimer;
  NetworkBaseline? baseline;
  String baselineStatus = 'Наблюдение за вашей сетью: ожидание замера без VPN';
  int? _selectionTarget;
  final NetworkAnalyzer _networkAnalyzer;
  final NetworkAccessMonitor _accessMonitor;
  NetworkAccessSnapshot? networkAccess, _searchAccess;
  bool _searchRecovery = false;
  int _accessEpoch = 0;
  void _cancelAccess() { _accessEpoch++; _accessMonitor.cancel(); }
  Future<NetworkAccessSnapshot?> _checkAccess(NetworkContext context, {bool selection = false}) async {
    if (context.vpnPresent || context.ambiguous || context.type == 'offline') return null;
    if (!selection && networkAccess?.fresh(context, DateTime.now()) == true) return networkAccess;
    _cancelAccess();
    final token = _accessEpoch;
    try {
      final result = await _accessMonitor.check(context, timeout: selection && _quickAutoSearch
          ? const Duration(milliseconds: 1500) : const Duration(seconds: 3));
      final current = await _network();
      if (_disposed || token != _accessEpoch || _nativeNeedsStop ||
          !result.fresh(current, DateTime.now()) || (!selection && autoSelecting)) { return null; }
      networkAccess = result;
      _notify();
      return result;
    } catch (_) { return null; }
  }
  final DpiProbe _dpiProbe;
  DpiSnapshot? _dpi;
  Future<DpiSnapshot?>? _dpiPending;
  /// Verdict for this exact network (in memory, or restored from the saved lab data).
  DpiSnapshot? _knownDpi(NetworkContext context) {
    final now = DateTime.now();
    if (_dpi?.fresh(context, now) == true) return _dpi;
    final dpi = _labStorage['dpi'] as Map? ?? const {};
    final stored = dpi[context.persistedEnvironmentKey] ?? dpi[context.environmentKey];
    if (stored is Map) {
      try {
        // Restore the raw key only in memory; persisted JSON contains its hash.
        final normalized = Map<String, dynamic>.from(stored)
          ..['key'] = context.environmentKey;
        final parsed = DpiSnapshot.fromJson(normalized);
        if (parsed.fresh(context, now)) return _dpi = parsed;
      } catch (_) { /* Ignore a damaged saved verdict and measure again. */ }
    }
    return null;
  }
  /// Never throws; null means no usable verdict. Concurrent callers share one probe.
  Future<DpiSnapshot?> _checkDpi(NetworkContext context, {bool quick = false}) {
    if (context.vpnPresent || context.ambiguous || context.type == 'offline') return Future.value(null);
    final known = _knownDpi(context);
    if (known != null) return Future.value(known);
    return _dpiPending ??= (() async {
      try {
        final result = await _dpiProbe.run(context,
            timeout: quick ? const Duration(milliseconds: 1500) : const Duration(seconds: 3));
        final current = await _network();
        if (_disposed || !result.fresh(current, DateTime.now())) return null;
        _dpi = result;
        final all = Map<String, dynamic>.from((_labStorage['dpi'] as Map?) ?? {});
        final storedKey = context.persistedEnvironmentKey;
        all.remove(context.environmentKey); // legacy raw key
        all.remove(storedKey);
        all[storedKey] = Map<String, dynamic>.from(result.toJson())..['key'] = storedKey;
        while (all.length > 20) { all.remove(all.keys.first); }
        _labStorage['dpi'] = all;
        await _saveLab();
        _notify();
        return result;
      } catch (_) { return null; }
    })().whenComplete(() { _dpiPending = null; });
  }
  CandidateLab? _candidateLab;
  NetworkAnalysis? networkAnalysis;
  bool analyzingNetwork = false;
  String analysisStatus = 'Автоанализ сети: ожидание прямого маршрута';
  Map<String,dynamic> _labStorage = {};
  FeatureStats? _featureStats;
  /// Migrate legacy raw environment keys in persisted DPI/analysis caches.
  /// The raw key is restored only in memory when the current network matches.
  bool _migrateNetworkLabKeys() {
    var changed = false;
    final rawDpi = _labStorage['dpi'];
    if (rawDpi is Map) {
      final migrated = <String,dynamic>{};
      for (final entry in rawDpi.entries) {
        final rawKey = entry.key.toString();
        final storedKey = NetworkContext.persistedKey(rawKey);
        if (entry.value is! Map) continue;
        final value = Map<String,dynamic>.from(entry.value as Map);
        final innerKey = value['key']?.toString() ?? rawKey;
        final storedInnerKey = NetworkContext.persistedKey(innerKey);
        if (rawKey != storedKey || innerKey != storedInnerKey) changed = true;
        value['key'] = storedInnerKey;
        migrated[storedKey] = value;
      }
      if (changed || migrated.length != rawDpi.length) _labStorage['dpi'] = migrated;
    }
    final rawAnalyses = _labStorage['analyses'];
    if (rawAnalyses is List) {
      final migrated = <Map<String,dynamic>>[];
      for (final entry in rawAnalyses) {
        if (entry is! Map) continue;
        final value = Map<String,dynamic>.from(entry);
        final rawKey = value['key']?.toString();
        if (rawKey != null) {
          final storedKey = NetworkContext.persistedKey(rawKey);
          if (rawKey != storedKey) changed = true;
          value['key'] = storedKey;
        }
        migrated.add(value);
      }
      _labStorage['analyses'] = migrated;
    }
    return changed;
  }

  /// Per-network property statistics (SNI, port, security, /24 ...), kept in the lab storage.
  FeatureStats get _features => _featureStats ??= FeatureStats(_labStorage['features']);
  final ResolveCache _resolveCache = ResolveCache();
  Timer? _labSaveTimer;
  Future<void>? _labWritePending;
  void _saveLabSoon() {
    _labSaveTimer?.cancel();
    _labSaveTimer = Timer(const Duration(seconds: 2), () { if (!_disposed) unawaited(_saveLab()); });
  }
  /// Only HTTPS-level outcomes teach the property statistics: a TCP refusal or an
  /// uncertain network says little about SNI, security or transport.
  void _recordFeatures(VpnServer server, NetworkContext context, String outcome, {double evidence = 1.0}) {
    final success = outcome == 'proxy_verified' || outcome == 'verified' || outcome == 'usable';
    final failure = outcome == 'proxy_unconfirmed' || outcome == 'unconfirmed' || outcome == 'slow_or_unstable';
    if ((!success && !failure) || context.type == 'offline') return;
    // Persist server-property evidence by durable learning scope, not the live
    // environment/session key: Wi-Fi bands stay isolated, while mobile carrier
    // evidence survives reconnects and radio/session changes.
    _features.record(context.sourceLearningScope, server, success, DateTime.now(), weight: success ? 1.0 : evidence);
    _labStorage['features'] = _features.toJson();
    _saveLabSoon();
  }
  Future<void>? _analysisPending;
  SelectionPolicy _policy = const SelectionPolicy();
  String get networkAnalysisReport => [
    if (networkAccess?.fresh(networkContext, DateTime.now()) == true) networkAccess!.report,
    if (_dpi?.fresh(networkContext, DateTime.now()) == true) _dpi!.report,
    networkAnalysis?.fresh(networkContext,DateTime.now())==true ? networkAnalysis!.report : analysisStatus,
  ].join('\n\n');
  Future<void> _saveLab() {
    // Serialize snapshots so a stale asynchronous write cannot land after a
    // user-requested reset and silently restore deleted learning data.
    final snapshot = jsonEncode(_labStorage);
    final previous = _labWritePending ?? Future<void>.value();
    final write = previous.then((_) async {
      try { await store.saveNetworkLab(snapshot); } catch (_) { }
    });
    _labWritePending = write;
    return write;
  }
  Future<void> analyzeNetwork({bool force=false}) async {
    if(engine is! CandidateHost || _nativeNeedsStop || _disposed || autoSelecting || busy || (!_foreground && !Platform.isWindows)) return;
    final context=await _network();networkContext=context;
    unawaited(_checkDpi(context)); // ready before the first search, no extra wait there
    await _checkAccess(context);
    if (!_disposed && !autoSelecting && !_nativeNeedsStop) await _analyzeNetwork(context,force:force);
  }
  Future<void> _analyzeNetwork(NetworkContext context,{bool force=false}) async {
    if(_analysisPending!=null) await _analysisPending;
    if (_disposed) return;
    if(context.vpnPresent || context.ambiguous || context.type=='offline') {
      analysisStatus='Анализ отложен: нет однозначного прямого маршрута без VPN';return;
    }
    final maxAge = force ? const Duration(seconds:30)
        : Duration(minutes:context.metered==false ? 2 : 5);
    if(networkAnalysis?.fresh(context,DateTime.now(),maxAge:maxAge)==true) return;
    final done=Completer<void>();_analysisPending=done.future;analyzingNetwork=true;_notify();
    try {
      final now=DateTime.now();final day=now.toUtc().toIso8601String().substring(0,10);
      final used=_labStorage['analysisDay']==day?(_labStorage['analysisCount'] as num?)?.toInt()??0:0;
      if(used >= (context.metered==false?720:288)) {analysisStatus='Достигнут суточный лимит коротких анализов сети';return;}
      _labStorage.addAll({'analysisDay':day,'analysisCount':used+1});await _saveLab();
      analysisStatus='Проверка системного DNS, DNS/UDP, HTTPS по IP и трёх HTTPS-ответов';_notify();
      final value=await _networkAnalyzer.analyze(context);
      final after=await _network();
      if(_disposed || after.vpnPresent || !context.sameConnection(after) || after.ambiguous) {
        analysisStatus='Сеть изменилась: прямые измерения отклонены';return;
      }
      networkAnalysis=value;analysisStatus=value.label;
      final storedKey = NetworkContext.persistedKey(value.key);
      final entries=(_labStorage['analyses'] as List? ?? []).whereType<Map>()
        .where((m)=>m['key']!=storedKey && m['key']!=value.key).take(7).toList();
      final storedAnalysis = Map<String,dynamic>.from(value.toJson())..['key']=storedKey;
      _labStorage['analyses']=[storedAnalysis,...entries];await _saveLab();
    } catch(e) {analysisStatus='Анализ сети не завершён: ${e.runtimeType}';}
    finally {analyzingNetwork=false;done.complete();_analysisPending=null;if(!_disposed)_notify();}
  }
  Future<void> _refreshPolicy() async {
    final last=DateTime.fromMillisecondsSinceEpoch((_labStorage['policyTime'] as num?)?.toInt()??0);
    if(_policy.version >= 2 && DateTime.now().difference(last)<const Duration(hours:6)) return;
    _labStorage['policyTime']=DateTime.now().millisecondsSinceEpoch;
    try {
      final text=await SelectionPolicy.fetch();final next=SelectionPolicy.parse(text);
      if(next.version>=_policy.version) {_policy=next;_labStorage['policy']=text;}
    } catch(_) { /* Offline rules remain available. */ }
    await _saveLab();
  }
  bool get _desktop => engine is DesktopCapabilities;
  bool get _requiresSpeed => _desktop || engine is CandidateHost;
  int get targetBytesPerSecond => _requiresSpeed ? SpeedPolicy.networkTarget(_selectionTarget) : _selectionTarget ?? 131072;
  void _scheduleBaseline({bool immediate = false, bool forceAnalysis = false}) {
    _baselineTimer?.cancel();
    if (_disposed || !ready || (!Platform.isWindows && !_foreground)) return;
    _baselineTimer = Timer(Duration(seconds: immediate ? 1 : 30), () async {
      try {
        if (!autoSelecting && !_nativeNeedsStop && !busy) {
          await _stopHealthChecks();
          final context = await _network();
          if (_disposed || (!_desktop && !_foreground) || autoSelecting || _nativeNeedsStop || busy) return;
          if (_healthContext != null && !_healthContext!.sameConnection(context)) {
            _protocolHealth.clear(); _backgroundHealth.clear(); health.clear();
          }
          networkContext = context;
          if (context.type != 'offline' && !context.ambiguous) unawaited(_refreshRecoveryCatalog());
          if (networkAnalysis?.fresh(context,DateTime.now()) != true) {
            networkAnalysis = null;
            analysisStatus = 'Автоанализ текущей сети: обновление';
          }
          if (baseline?.fresh(context,DateTime.now()) != true) baseline = null;
          if(engine is CandidateHost) {
            if (Platform.isAndroid || Platform.isWindows) unawaited(_refreshPolicy());
            await _checkAccess(context);
            if (_disposed || autoSelecting || _nativeNeedsStop || busy) return;
            await _analyzeNetwork(context,force:forceAnalysis);
          }
          if (_disposed || (!_desktop && !_foreground) || autoSelecting || _nativeNeedsStop || busy) return;
          await _baselineMonitor.pause(false);
          final result = await _baselineMonitor.tick(context, readNetwork: _network);
          if (_disposed) return;
          final current = await _network();
          if (context.sameConnection(current) && result?.fresh(current, DateTime.now()) == true) {
            baseline = result;
            baselineStatus = '${result!.label} · цель VPN ${(SpeedPolicy.networkTarget(result.target) * 8 / 1000000).toStringAsFixed(1)} Мбит/с (60%, не выше 1 МБ/с)';
          } else {
            baseline = null;
            baselineStatus = 'Ваша сеть: ${current.label} · ${_baselineMonitor.status}';
          }
        }
      } catch (_) { baselineStatus = 'Прямой замер временно недоступен; наблюдение продолжается'; }
      finally { if (!_disposed) { _notify(); _scheduleBaseline(); _scheduleBackgroundPreflight(); } }
    });
  }
  static const _networkChannel = MethodChannel('quietvpn/catalog-cache');
  NetworkContext networkContext = const NetworkContext();
  final List<String> autoAttemptReports = [];
  String autoPlan = '';
  bool extendedNetwork = false, requestingNetworkPermission = false;
  int? measuredBytesPerSecond;
  int _lastManualTrainingEpoch = -1;
  int get learningSamples => _selector.samples;
  List<Map<String, dynamic>> get learningJournal => List.unmodifiable(_selector.journal);
  int get previouslyWorkingServers => servers.where((s) =>
      _selector.workedBefore(s, networkContext)).length;
  Future<void> enableNetworkAnalysis({bool refresh = true}) async {
    if (requestingNetworkPermission || autoSelecting) return;
    requestingNetworkPermission = true;
    try {
      final context = await _network();
      // Wi-Fi signal and frequency use a normal manifest permission. No location is collected.
      if (context.type == 'mobile' && Platform.isAndroid) await Permission.phone.request();
      extendedNetwork = true;
      networkContext = await _network();
      if (refresh) await analyzeNetwork();
    } finally { requestingNetworkPermission = false; _notify(); }
  }
  Future<void> resetLearning() async {
    // Do not race a search, a tunnel transition, or an active write to the lab.
    if (autoSelecting || busy || _nativeNeedsStop || _stopping || _disposed) return;
    _labSaveTimer?.cancel();
    _baselineTimer?.cancel();
    await _stopHealthChecks();
    _networkAnalyzer.cancel();
    _dpiProbe.cancel();
    final pendingAnalysis = _analysisPending;
    final pendingDpi = _dpiPending;
    if (pendingAnalysis != null) await pendingAnalysis;
    if (pendingDpi != null) await pendingDpi;
    final pendingLabWrite = _labWritePending;
    if (pendingLabWrite != null) await pendingLabWrite;
    if (_disposed) return;

    // Keep user preferences and the validated remote policy, not learned data.
    final retained = <String, dynamic>{};
    if (_labStorage.containsKey('adaptiveRankingEnabled')) {
      retained['adaptiveRankingEnabled'] = _labStorage['adaptiveRankingEnabled'];
    }
    if (_labStorage['policy'] is String) retained['policy'] = _labStorage['policy'];
    adaptiveRankingEnabled = retained['adaptiveRankingEnabled'] != false;

    _selector = AdaptiveSelector();
    await store.clearLearningData();
    _labStorage = retained;
    _featureStats = null;
    if (_labStorage.isNotEmpty) await _saveLab();

    // Drop in-memory copies too, otherwise this process could keep using the
    // old model/cache until restart even though encrypted storage was cleared.
    _protocolHealth.clear();
    _backgroundHealth.clear();
    health.clear();
    _backgroundMeasuredAt = null;
    _backgroundContext = null;
    _healthContext = networkContext;
    _endpointDown.clear();
    _endpointDownNetwork = null;
    backgroundChecked = 0;
    backgroundTotal = 0;
    backgroundStatus = null;
    networkAnalysis = null;
    _dpi = null;
    _dpiPending = null;
    networkAccess = null;
    _searchAccess = null;
    baseline = null;
    baselineStatus = 'Наблюдение за вашей сетью: ожидание нового замера без VPN';
    autoAttemptReports.clear();
    _searchVisited.clear();
    _lastManualTrainingEpoch = -1;
    analysisStatus = 'Автоанализ сети: ожидание нового измерения';
    _notify();
  }
  Future<void> _remember(VpnServer server, NetworkContext context, int? latency,
      String outcome, {int? speed, double? reward, double evidence = 1.0}) async {
    // Genuine HTTPS confirmation is useful even without a speed download.
    // Never turn an interrupted/failed preflight into a negative training label.
    final proved = outcome == 'verified' || outcome == 'usable';
    // A common network failure must not condemn a subscription/server.
    final recorded = _searchRecovery && !proved &&
        (outcome == 'unconfirmed' || outcome == 'slow_or_unstable')
        ? 'recovery_unconfirmed'
        : _searchAccess?.learningOutcome(outcome, context, DateTime.now()) ?? outcome;
    // Train both sides of the on-device model, but only on outcomes classified
    // as server-specific VPN evidence. Proxy-only, interrupted and ambiguous
    // network observations never become negative labels.
    final confirmedFailure = !proved && !context.ambiguous &&
        (recorded == 'unconfirmed' || recorded == 'slow_or_unstable');
    if (proved || confirmedFailure) {
      _selector.observe(server, context.type, latency, success:proved,
        context:context, reward:proved ? (reward ?? .65) : 0.0);
    }
    _recordFeatures(server, context, recorded, evidence: evidence);
    if (_searchRecovery && proved) {
      final history = RecoveryHistory(_labStorage['recoveryHistory']);
      history.remember(server,context,DateTime.now());
      _labStorage['recoveryHistory'] = history.entries;
      await _saveLab();
    }
    _selector.record(server, context, recorded, speed: speed, verifiedLatencyMs: latency);
    try { await store.saveSelector(_selector.encode()); } catch (_) { }
  }

  Future<NetworkContext> _network() async {
    if (_networkReader != null) return NetworkContext(type: await _networkReader());
    if (engine is DesktopCapabilities) return (engine as DesktopCapabilities).readNetwork();
    try {
      final data = await _networkChannel.invokeMapMethod<dynamic, dynamic>('networkContext', {'extended': extendedNetwork});
      return NetworkContext.fromMap(data ?? {});
    } catch (_) { return const NetworkContext(); }
  }
  Future<void> cancelAutoSelection({String reason = 'Подбор остановлен пользователем'}) async {
    _cancelReserve();
    _autoEpoch++; _autoMonitor.cancel(); _networkAnalyzer.cancel(); _cancelAccess(); _dpiProbe.cancel();
    try { await _candidateLab?.cancel().timeout(const Duration(seconds: 3)); }
    catch (_) { /* Epoch already invalidated; never lock the Stop button. */ }
    autoStatus = reason; _notify();
    if (!busy && _nativeNeedsStop) await disconnect();
  }
  final _searchVisited = <String>{};
  DateTime? _searchDeadline;
  bool get searching => _searchDeadline != null;
  PublicCatalogResult? _searchCatalog;
  bool _roundCanContinue = false;
  Future<void>? _stopInFlight;
  // The quick-search button must remain recoverable even when an old analyzer,
  // monitor, or plugin refuses to finish its cancellation request.
  Future<void> _prepareQuickConnection(Future<void> operation) =>
      _quickAutoSearch ? operation.timeout(const Duration(seconds: 3)) : operation;
  Future<void> _stopEngine() {
    if (_stopInFlight != null) return _stopInFlight!;
    // Never trap the power button indefinitely if a native MethodChannel
    // does not finish. A timeout is NOT proof that the VPN was stopped.
    final pending = (() async {
      await _stopHealthChecks();
      await engine.disconnect().timeout(const Duration(seconds: 12));
    })();
    return _stopInFlight = pending.whenComplete(() => _stopInFlight = null);
  }

  Future<void> _quickAttempt(Duration limit) async {
    final operation = (() async {
      await connect(null, automatic: true);
      while (!_disposed && autoSelecting && (state == ConnectionState.connecting || _stopping)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    })();
    try {
      await operation.timeout(limit);
    } on TimeoutException {
      _stopping = true; _nativeConnected = false; _connectionEpoch++;
      _connectTimeout?.cancel(); _connectTimeout = null;
      _clearConfirmation();
      try {
        // Invalidate the engine's start/probe and drain it before reusing it.
        await _stopEngine();
        _stopping = false;
        state = ConnectionState.error;
        // An unresponsive MethodChannel may never finish its original start.
        // Do not await it forever after a confirmed native stop.
        try { await operation.timeout(const Duration(seconds: 2)); }
        on TimeoutException {
          _autoEpoch++; // Abort this round instead of overlapping native starts.
          _quickDraining = true;
          final pending = operation.timeout(const Duration(seconds: 12),
              onTimeout: () {});
          unawaited(pending.whenComplete(() async {
            if (engine is SearchSessionHost && !autoSelecting) {
              try { await (engine as SearchSessionHost).endSearchSession()
                .timeout(const Duration(seconds: 2)); } catch (_) {}
            }
            _quickDraining = false;
            if (!_disposed) _notify();
          }).catchError((Object _) {}));
        } catch (_) {}
        _nativeNeedsStop = false; activeServer = null;
        message = 'Кандидат не подтвердил соединение за ${limit.inMilliseconds / 1000} с';
      } finally { _stopping = false; }
    }
  }
  Future<bool> _externalVpnBlocksConnection() async {
    if (_nativeNeedsStop || canDisconnect) return false;
    final current = await _network();
    networkContext = current;
    if (!current.hasForeignVpn) return false;
    postMessage('Отключите сторонний VPN, затем повторите подключение в Quiet VPN.', error: true);
    return true;
  }
  Future<void> autoConnect({bool deep = false}) async {
    if (!ready || busy || autoSelecting || _nativeNeedsStop || _stopping || _quickDraining) return;
    if (await _externalVpnBlocksConnection()) return;
    if (_disposed || busy || autoSelecting || _nativeNeedsStop) return;
    autoSelecting = true;
    _cancelAccess();
    _searchAccess = null;
    _searchRecovery = false;
    _quickAutoSearch = !deep;
    if (engine is QuickProbeSupport) {
      (engine as QuickProbeSupport).setQuickProbe(!deep);
    }
    searchProgress.start(deep, DateTime.now());
    _searchVisited.clear();
    _searchCatalog = null;
    _searchDeadline = DateTime.now().add(deep ? const Duration(minutes:12) : quickSearchBudget);
    final reports = <String>[];
    final rounds = deep ? 4 : 2;
    final startedEpoch = _autoEpoch;
    final startedAt = DateTime.now();
    final searchPolicy = adaptiveRankingEnabled;
    final sessionHost = engine is SearchSessionHost ? engine as SearchSessionHost : null;
    try {
      // This starts while the app is visible, before the user locks the screen.
      // A bounded native service keeps the search alive; background monitor
      // jobs never hold a wake lock.
      if (sessionHost != null) {
        try {
          await sessionHost.beginSearchSession(deep:deep)
              .timeout(const Duration(seconds: 3));
        } catch (_) {
          _appendMessage('Android не разрешил фоновую службу ИИ. '
            'Поиск продолжается, но при блокировке экрана может быть приостановлен.', error:true);
          _notify();
        }
      }
      if (_disposed || startedEpoch != _autoEpoch) return;
      for (var round=1; round<=rounds; round++) {
        if (_disposed || !DateTime.now().isBefore(_searchDeadline!)) break;
        reports.add('Раунд $round/$rounds · ${deep ? "глубокий" : "быстрый"} подбор');
        searchProgress.beginRound(round);
        _roundCanContinue = false;
        final visited = _searchVisited.length;
        final expectedEpoch = _autoEpoch + 1;
        final work = _autoConnectRound(deep:deep);
        if (deep) {
          await work;
        } else {
          try {
            await work.timeout(_searchDeadline!.difference(DateTime.now()));
          } on TimeoutException {
            _autoEpoch++; _networkAnalyzer.cancel(); _cancelAccess(); _autoMonitor.cancel(); _dpiProbe.cancel();
            _roundCanContinue = false;
            _connectTimeout?.cancel(); _connectTimeout = null;
            _quickDraining = true;
            _stopping = true;
            _connectionEpoch++; _nativeConnected = false;
            _clearConfirmation();
            autoStatus = 'За 15 секунд рабочее соединение не подтверждено. Остановка попытки…';
            _notify();
            // Never reuse the engine until the old operation and stop both finish.
            final stop = _stopEngine().then((_) {
              _nativeNeedsStop = false; activeServer = null;
              state = ConnectionState.disconnected;
            }).catchError((Object _) {
              state = ConnectionState.error;
              message = 'Отключение не подтверждено. Повторите отключение.';
            });
            // The underlying Android plugin may never complete its start
            // MethodChannel call. Bound bookkeeping even when that old Future
            // cannot be cancelled; its epoch was already invalidated above.
            final boundedWork = work.timeout(const Duration(seconds: 12),
                onTimeout: () {});
            unawaited(Future.wait<void>([boundedWork, stop]).whenComplete(() async {
              // Do not drop the foreground service while an old VPN stop is
              // still draining after the quick-search deadline.
              if (sessionHost != null) {
                try { await sessionHost.endSearchSession().timeout(const Duration(seconds: 2)); }
                catch (_) { }
              }
              _quickDraining = false; _stopping = false;
              if (!_disposed) {
                _scheduleProbe(); _scheduleBackgroundPreflight(); _scheduleBaseline(immediate:true); _notify();
              }
            }).then<void>((_) {}).catchError((Object _) {}));
            autoStatus = 'За 15 секунд рабочее соединение не подтверждено. Попробуйте снова или используйте глубокий подбор.';
            reports.addAll(autoAttemptReports);
            reports.add(autoStatus!);
            break;
          }
        }
        reports.addAll(autoAttemptReports);
        if (_disposed || _autoEpoch != expectedEpoch || !_roundCanContinue ||
            _nativeNeedsStop || _searchVisited.length == visited) { break; }
      }
    } finally {
      if (_roundCanContinue && !_nativeNeedsStop && !connectionVerified) {
        final total = reports.where((r)=>r.startsWith('Попытка ')).length;
        autoStatus = reports.any((r)=>r.startsWith('Восстановление '))
            ? 'Проверено $total вариантов: повторное подключение не прошло проверку. Подробности в диагностике.'
            : 'Проверено $total вариантов: подходящая скорость не подтверждена. Медленный VPN автоматически не сохранён.';
      }
      autoAttemptReports..clear()..addAll(reports);
      try { await store.saveAttempts('${DateTime.now().toIso8601String()}\n${reports.join('\n\n')}'); } catch (_) { }
      final elapsedMs = DateTime.now().difference(startedAt).inMilliseconds;
      final attempted = reports.any((r) => r.startsWith('Попытка '));
      if (attempted && !(autoStatus?.contains('остановлен пользователем') ?? false)) {
        final record = <String,dynamic>{
          'time': DateTime.now().toUtc().toIso8601String(),
          'policy': searchPolicy ? 'contextual' : 'legacy',
          'network': networkContext.type,
          'deep': deep,
          'attempted':true,
          'elapsedMs': elapsedMs,
          'vpnHttpsVerified': state == ConnectionState.connected && internetVerified,
          'verifiedWithin15Seconds': !deep && elapsedMs <= 15000 &&
            state == ConnectionState.connected && internetVerified,
        };
        final previous = (_labStorage['searchMetrics'] as List? ?? [])
            .whereType<Map>().map((e) => Map<String,dynamic>.from(e)).toList();
        _labStorage['searchMetrics'] = [...previous, record].skip(
            max(0, previous.length + 1 - 80)).toList();
        await _saveLab();
      }
      _searchDeadline = null;
      _searchAccess = null;
      _searchRecovery = false;
      _cancelAccess();
      _searchCatalog = null;
      _searchVisited.clear();
      autoSelecting = false;
      _quickAutoSearch = false;
      if (engine is QuickProbeSupport) {
        (engine as QuickProbeSupport).setQuickProbe(false);
      }
      if (sessionHost != null && !_quickDraining) {
        try { await sessionHost.endSearchSession().timeout(const Duration(seconds: 2)); }
        catch (_) { }
      }
      if (!_disposed) {
        if (!_quickDraining) { _scheduleProbe(); _scheduleBackgroundPreflight(); _scheduleBaseline(immediate:true); }
        _notify();
      }
    }
  }
  Future<void> _autoConnectRound({required bool deep}) async {

    if (!ready || busy || _nativeNeedsStop || _stopping) return;
    _cancelReserve();
    autoSelecting = true; final token = ++_autoEpoch;
    autoAttemptReports.clear();
    autoPlan = ''; protocolFilter = null; country = null;
    autoStatus = 'Локальная нейросеть: обновление базы'; _notify();
    _poll?.cancel(); _probeEpoch++; monitor.cancel();
    _backgroundTimer?.cancel(); _backgroundEpoch++; _backgroundMonitor.cancel();
    bool cancelled() => token != _autoEpoch || _disposed;
    try {
      await _stopHealthChecks();
      await _reserveLab?.cancel();
      if (cancelled()) return;
      final context = await _network();
      networkContext = context;
      _networkAnalyzer.cancel(); _cancelAccess();
      await _analysisPending;
      if (cancelled()) return;
      _selectionTarget = baseline?.fresh(context, DateTime.now()) == true ? baseline!.target : null;
      await _baselineMonitor.pause(true);
      if (deep && engine is CandidateHost) {
        autoAttemptReports.add(networkAnalysis?.fresh(context, DateTime.now()) == true
          ? networkAnalysis!.report : 'Свежего фонового анализа нет; поиск использует локальные правила без ожидания замеров.');
      }
      final network = context.type;
      if (cancelled()) return;
      if (network == 'offline') { autoStatus = 'Нет доступной сети'; return; }
      if(engine is CandidateHost && (context.vpnPresent || context.ambiguous)) {
        autoStatus=context.hasForeignVpn ? 'Отключите сторонний VPN перед подбором.' : context.ownVpn ? 'Системный маршрут Quiet VPN ещё отключается. Повторите подбор через несколько секунд.' : 'Подбор остановлен: базовая сеть неоднозначна';
        return;
      }
      if (engine is CandidateHost) {
        final dpiFuture = _checkDpi(context, quick: _quickAutoSearch); // runs alongside the access check
        if (_searchAccess?.fresh(context, DateTime.now()) != true) {
          autoStatus = 'Уточнение доступности сети перед подбором'; _notify();
          _searchAccess = await _checkAccess(context, selection:true);
        }
        if (cancelled()) return;
        // A route change during controls invalidates the whole round.
        final current = await _network();
        if (!context.sameConnection(current) || context.environmentKey != current.environmentKey ||
            current.vpnPresent || current.ambiguous || current.type == 'offline') {
          autoStatus = 'Сеть изменилась во время проверки. Запустите подбор в текущей сети.';
          return;
        }
        autoAttemptReports.add(_searchAccess?.report ?? 'Проверка доступности сети не завершена; ограничения не предполагаются.');
        final dpi = await dpiFuture;
        if (cancelled()) return;
        if (dpi != null) autoAttemptReports.add(dpi.report);
      }
      _searchRecovery = _searchRecovery ||
          (_searchAccess?.fresh(context,DateTime.now()) == true &&
              _searchAccess!.domestic > 0 && _searchAccess!.external == 0) ||
          (deep && _searchVisited.length >= 8);
      if (deep && _searchRecovery && engine is QuickProbeSupport) {
        (engine as QuickProbeSupport).setQuickProbe(true);
      }
      if (_searchRecovery) {
        autoAttemptReports.add('Режим восстановления: разнообразные адреса и транспорты, '
          'параллельный HTTPS без предварительных загрузок скорости; первый подтверждённый VPN сохраняется. '
          'Причина ограничений не установлена.');
      }
      final catalog = _searchCatalog ??= await _quickCatalogLoader();
      if (cancelled()) return;
      final pool = [..._imports, ...catalog.servers].where((s) =>
        !_searchVisited.contains(ConnectionStrategy.profileKey(s)) &&
        !(engine is SiteBypassHost && (engine as SiteBypassHost).bypassSites.isNotEmpty && s.protocol == 'wireguard') &&
        (!_desktop || s.protocol != 'vless' || ConnectionStrategy.protectedVless(s))).toList();
      final sourceGroupCounts = <String,int>{};
      for (final server in pool) {
        sourceGroupCounts.update(PublicCatalog.sourceGroup(server), (count) => count + 1, ifAbsent: () => 1);
      }
      autoAttemptReports.add('База: ${catalog.status}\n'
        '${['wireguard', 'vless', 'shadowsocks'].map((p) => '$p: ${pool.where((s) => s.protocol == p).length} профилей').join('; ')}\n'
        'Группы источников: ${sourceGroupCounts.entries.map((entry) => '${entry.key}: ${entry.value}').join('; ')}');
      final rotationData = Map<String,dynamic>.from((_labStorage['rotation'] as Map?) ?? {});
      final rotation = SearchRotation(rotationData);
      final rotationNetwork = crypto.sha256.convert(utf8.encode(context.environmentKey)).toString();
      String rotationKey(VpnServer s) => crypto.sha256.convert(utf8.encode(ConnectionStrategy.profileKey(s))).toString();
      List<VpnServer> rotate(List<VpnServer> servers) => rotation.order(
        servers, rotationNetwork, rotationKey, DateTime.now());
      Future<void> attempted(List<VpnServer> servers) async {
        _searchVisited.addAll(servers.map(ConnectionStrategy.profileKey));
        rotation.mark(rotationNetwork, servers.map(rotationKey), DateTime.now());
        _labStorage['rotation'] = rotationData;
        await _saveLab();
      }
      final rankingTime = DateTime.now();
      final recoveryHistory = RecoveryHistory(_labStorage['recoveryHistory']);
      int priorityRaw(VpnServer server) {
        if (_searchRecovery && recoveryHistory.worked(server,context,rankingTime)) return 1;
        if (_healthContext?.sameConnection(context) == true && serverHealth(server)?.protocolVerified == true) return 1;
        final forecast = _selector.speedForecast(server, context, now:rankingTime);
        if (!_searchRecovery && _requiresSpeed && forecast.samples >= 2 &&
            forecast.lowerBound < targetBytesPerSecond) {
          return -1;
        }
        return _selector.recentPriority(server, context, now:rankingTime);
      }
      // Inside one round these values are constant per server. Computing them per
      // sort comparison hashed the profile and scanned the journal thousands of times.
      final priorityCache = <String, int>{};
      final experienceCache = <String, double>{};
      final speedCache = <String, int>{};
      final forecastCache = <String, ({int median, int lowerBound, double stability, double confidence, int samples})>{};
      final sourceCache = <String, double>{};
      final modelCache = <String, double>{};
      final featureCache = <String, int>{};
      final favourReality = _dpi?.fresh(context, rankingTime) == true && _dpi!.verdict == DpiVerdict.detected;
      void clearRankCaches() {
        priorityCache.clear(); experienceCache.clear(); speedCache.clear(); forecastCache.clear();
        sourceCache.clear(); modelCache.clear(); featureCache.clear();
      }
      // Learned property score in 2% steps, so near-equal scores fall through to later tie-breakers.
      int featureBucket(VpnServer s) => featureCache.putIfAbsent(s.id,
          () => (_features.score(context.sourceLearningScope, s, rankingTime, favourReality: favourReality) * 50).round());
      int priority(VpnServer s) => priorityCache.putIfAbsent(s.id, () => priorityRaw(s));
      double experienceOf(VpnServer s) => experienceCache.putIfAbsent(s.id,
          () => _selector.experienceScore(s, context, now:rankingTime));
      ({int median, int lowerBound, double stability, double confidence, int samples})
          forecastOf(VpnServer s) => forecastCache.putIfAbsent(s.id,
            () => _selector.speedForecast(s, context, now:rankingTime));
      int speedOf(VpnServer s) => speedCache.putIfAbsent(s.id, () {
        final forecast = forecastOf(s);
        return forecast.samples >= 2 ? forecast.lowerBound :
            _selector.recentSpeed(s, context, now:rankingTime);
      });
      double forecastScore(VpnServer s) {
        final forecast = forecastOf(s);
        if (forecast.samples < 2) return .5; // no predictive evidence: keep exploring
        final throughput = min(1.25,
            forecast.lowerBound / max(1, targetBytesPerSecond));
        return (.65 * throughput.clamp(0.0, 1.0) +
            .25 * forecast.stability + .10 * forecast.confidence).toDouble();
      }
      double sourceScore(VpnServer s) => sourceCache.putIfAbsent(s.id,
          () => _selector.sourceReliability.estimate(s, context, now:rankingTime).optimistic);
      double modelScore(VpnServer s, int? rtt) => modelCache.putIfAbsent('${s.id}|${rtt ?? -1}',
          () => _selector.score(s, network, rtt, context: context));
      int rank(VpnServer a, VpnServer b, Map<String, HealthResult>? latency) {
        final recent = priority(b).compareTo(priority(a));
        if (recent != 0) return recent;
        if(networkAnalysis?.fresh(context,DateTime.now())==true && networkAnalysis!.preferLiteralEndpoint) {
          final literal=(InternetAddress.tryParse(b.host)!=null?1:0).compareTo(InternetAddress.tryParse(a.host)!=null?1:0);
          if(literal!=0) return literal;
        }
        int reachability(VpnServer server) => latency?[server.id]?.state == Reachability.reachable ? 1
          : latency?[server.id]?.state == Reachability.unreachable ? -1 : 0;
        final reachable = reachability(b).compareTo(reachability(a));
        if (reachable != 0) return reachable;
        if (adaptiveRankingEnabled) {
          final sourceRank = sourceScore(b).compareTo(sourceScore(a));
          if (sourceRank != 0) return sourceRank;
          // Prefer the conservative lower-bound forecast only when both the
          // profile and current network have repeated real-TUN measurements.
          final predicted = forecastScore(b).compareTo(forecastScore(a));
          if (predicted != 0) return predicted;
        }
        // Once the on-device model has real VPN-confirmed samples, let its
        // network/protocol/latency prediction participate before generic
        // property priors. A cold model must never steer the first searches.
        if (adaptiveRankingEnabled && _selector.samples >= 3) {
          final rightHealth = latency?[b.id], leftHealth = latency?[a.id];
          final rightRtt = rightHealth != null && rightHealth.protocolVerified
              ? rightHealth.milliseconds : null;
          final leftRtt = leftHealth != null && leftHealth.protocolVerified
              ? leftHealth.milliseconds : null;
          final learnedModel = modelScore(b, rightRtt).compareTo(modelScore(a, leftRtt));
          if (learnedModel != 0) return learnedModel;
        }
        final experience = experienceOf(b).compareTo(experienceOf(a));
        if (experience != 0) return experience;
        final speed = speedOf(b).compareTo(speedOf(a));
        if (speed != 0) return speed;
        if (adaptiveRankingEnabled) {
          final learned = featureBucket(b).compareTo(featureBucket(a));
          if (learned != 0) return learned;
        }
        // TCP timing is a cheap tie-breaker for preflight order only.
        // It is never stored or displayed as authenticated VPN ping.
        if (latency?[a.id]?.state == Reachability.reachable &&
            latency?[b.id]?.state == Reachability.reachable) {
          final leftTcp = latency?[a.id]?.milliseconds, rightTcp = latency?[b.id]?.milliseconds;
          if (leftTcp != null && rightTcp != null && leftTcp != rightTcp) {
            return leftTcp.compareTo(rightTcp);
          }
        }
        final rightHealth = latency?[b.id], leftHealth = latency?[a.id];
        final rightRtt = rightHealth != null && rightHealth.protocolVerified
            ? rightHealth.milliseconds : null;
        final leftRtt = leftHealth != null && leftHealth.protocolVerified
            ? leftHealth.milliseconds : null;
        // A cold model is deliberately excluded from every ranking tier.
        // Its initial weights are only an initialization prior, not evidence;
        // allowing them into this final tie-breaker made first-run ordering
        // depend on arbitrary feature hashes before any confirmed VPN sample.
        if (_selector.samples >= 3) {
          final score = modelScore(b, rightRtt).compareTo(modelScore(a, leftRtt));
          if (score != 0) return score;
        }
        // Protocol fairness is handled by ConnectionStrategy; never penalize WireGuard globally.
        return 0;
      }
      // Wide funnel: cheap TCP probes narrow a larger, endpoint-deduplicated slice
      // before the expensive Xray stage, which only ever sees the survivors.
      final funnelClock = Stopwatch()..start();
      searchTrace.clear();
      final widePrefilter = engine is CandidateHost && !_searchRecovery;
      int capFor(String protocol) => protocol == 'wireguard' ? 8 : 24;
      final downNow = DateTime.now();
      if (_endpointDownNetwork != context.environmentKey) {
        _endpointDown.clear(); _endpointDownNetwork = context.environmentKey;
      }
      _endpointDown.removeWhere((_, at) => downNow.difference(at) >= const Duration(minutes: 10));
      bool knownDown(VpnServer s) => _endpointDown.containsKey(EndpointLimiter.endpointKey(s));
      final candidates = <VpnServer>[];
      final wideByProtocol = <String, List<VpnServer>>{};
      final hosts = <String>{};
      final limiter = EndpointLimiter();
      for (final protocol in ['wireguard', 'vless', 'shadowsocks']) {
        final group = pool.where((s) => s.protocol == protocol).toList()
          ..sort((a, b) => rank(a, b, null));
        final wideCap = widePrefilter && protocol != 'wireguard' ? capFor(protocol) * 6 : capFor(protocol);
        final diverse = [for (final tier in [1, 0, -1])
          ...PublicCatalog.diverse(group.where((server) => priority(server) == tier).toList())];
        final rotated = rotate(diverse);
        // Endpoints that just refused TCP go last: ordering hint, not a veto.
        final sequence = [...rotated.where((s) => !knownDown(s)), ...rotated.where(knownDown)];
        final picked = <VpnServer>[];
        for (final server in sequence) {
          if (picked.length >= wideCap) break;
          if (!hosts.add(crypto.sha256.convert(utf8.encode(server.profile)).toString())) continue;
          if (!limiter.tryAdd(server)) continue;
          picked.add(server);
        }
        wideByProtocol[protocol] = picked;
        candidates.addAll(picked);
      }
      searchTrace.add('Пул → выборка', input: pool.length, output: candidates.length, elapsed: funnelClock.elapsed);
      autoStatus = 'Сеть: ${context.label} · оценка ${candidates.length} адресов · опыт: ${_selector.samples}'; _notify();
      final cacheFresh = _backgroundMeasuredAt != null && _backgroundContext?.sameConnection(context) == true &&
        DateTime.now().difference(_backgroundMeasuredAt!) < const Duration(minutes: 3);
      final latency = <String, HealthResult>{
        if (cacheFresh) for (final server in candidates)
          if (_backgroundHealth[server.id] case final value?)
            if (value.checkedAt == null || DateTime.now().difference(value.checkedAt!) < const Duration(minutes:15)) server.id: value,
      };
      final missing = candidates.where((server) => !latency.containsKey(server.id)).toList();
      if (missing.isNotEmpty && (widePrefilter || (deep && engine is! CandidateHost))) {
        final tcpClock = Stopwatch()..start();
        // A stuck sweep must not eat the whole quick-search budget: cut it off at 5 s.
        final probed = await _autoMonitor.sample(missing,
          parallel: widePrefilter ? 200 : null,
          connectTimeout: widePrefilter ? const Duration(milliseconds: 1000) : null)
          .timeout(const Duration(seconds: 5), onTimeout: () {
            _autoMonitor.cancel();
            return <String, HealthResult>{};
          });
        latency.addAll(probed);
        searchTrace.add('TCP-предфильтр', input: missing.length,
          output: probed.values.where((r) => r.state != Reachability.unreachable).length,
          elapsed: tcpClock.elapsed);
        if (widePrefilter) {
          final stamp = DateTime.now();
          var learned = false;
          for (final server in missing) {
            final state = probed[server.id]?.state;
            if (state == Reachability.unreachable) {
              _endpointDown[EndpointLimiter.endpointKey(server)] = stamp;
            }
            // Hundreds of address-level observations per search; they teach only the /24 and domain rows.
            if (!context.ambiguous && (state == Reachability.reachable || state == Reachability.unreachable)) {
              _features.recordEndpoint(context.sourceLearningScope, server, state == Reachability.reachable, stamp);
              learned = true;
            }
          }
          if (_endpointDown.length > 3000) _endpointDown.remove(_endpointDown.keys.first);
          if (learned) { _labStorage['features'] = _features.toJson(); _saveLabSoon(); }
        }
      }
      if (cancelled()) return;
      if (widePrefilter) {
        // Keep the earlier rotation/diversity order; move TCP-refusing endpoints behind the rest.
        final wideTotal = candidates.length;
        candidates.clear();
        for (final protocol in ['wireguard', 'vless', 'shadowsocks']) {
          final wide = wideByProtocol[protocol] ?? const <VpnServer>[];
          bool down(VpnServer s) => latency[s.id]?.state == Reachability.unreachable;
          candidates.addAll([...wide.where((s) => !down(s)), ...wide.where(down)].take(capFor(protocol)));
        }
        searchTrace.add('Отбор для Xray', input: wideTotal, output: candidates.length, elapsed: Duration.zero);
      }
      // Recheck negatives once, including cached negatives, before lowering
      // their scheduling priority. Do not persist this as a failed protocol handshake.
      final unavailable = candidates.where((s) => latency[s.id]?.state == Reachability.unreachable).toList();
      if (deep && engine is! CandidateHost && unavailable.isNotEmpty) {
        latency.addAll(await _autoMonitor.sample(unavailable));
        if (cancelled()) return;
      }
      final afterPreflight = await _network();
      if (!context.sameConnection(afterPreflight)) {
        final reason = context.connectionChangeSummary(afterPreflight);
        autoStatus = 'Сеть изменилась — запустите подбор заново · $reason';
        autoAttemptReports.add('Контроль сети после предварительной проверки: $reason');
        return;
      }
      if (cancelled()) return;
      final preflightRejected = widePrefilter
          ? ConnectionStrategy.tcpPreflightFailures(candidates, latency)
          : <String>{};
      final failedPreflight = candidates.where((s) =>
        preflightRejected.contains(ConnectionStrategy.profileKey(s))).toList();
      final skippedTcp = failedPreflight.length;
      for (final server in failedPreflight) {
        _selector.record(server, context, 'preflight_unreachable');
      }
      // A fresh TCP refusal is a hard stop for TCP profiles in this round.
      // UDP/WireGuard and non-TCP transports are never excluded by this test.
      if (preflightRejected.isNotEmpty) {
        candidates.removeWhere((s) => preflightRejected.contains(ConnectionStrategy.profileKey(s)));
      }
      clearRankCaches(); // the journal changed: recentPriority of these servers is now -1
      // Ten-minute scheduling cooldown, not a learning label or a permanent ban.
      if (failedPreflight.isNotEmpty) {
        try { await store.saveSelector(_selector.encode()); } catch (_) { }
        if (cancelled()) return;
      }
      if (skippedTcp > 0) autoAttemptReports.add('TCP-предпроверка: $skippedTcp TCP-профилей исключено из текущего поиска; повторная проверка после периода охлаждения. UDP и другие транспорты не затронуты.');
      candidates.sort((a, b) => rank(a, b, latency));
      final mixed = [for (final tier in [1, 0, -1])
        ...ConnectionStrategy.select(
          PublicCatalog.diverse(candidates.where((s) => priority(s) == tier).toList()),
          limit: candidates.length,
          priority: (_) => 0,
        )];
      // A fast search should test more than one VLESS transport/source.
      // Real, recent HTTPS health still gets first priority.
      final quickMix = ConnectionStrategy.select(
        mixed, limit: mixed.length, priority: priority);
      var ordered = ConnectionStrategy.select(deep ? mixed : quickMix,
        limit: deep ? 96 : 48, priority: priority);
      if (!deep && adaptiveRankingEnabled) {
        // Proven tunnel checks outrank predictions, with two reserved slots.
        // A bounded UCB-like source estimator ranks other source/protocol
        // pairs and one slot explores an under-observed source.
        final historical = pool.where((s) => _selector.workedBefore(s, context, now:rankingTime)).toList()
            ..sort((a, b) {
              final order = rank(a, b, null);
              return order != 0 ? order : experienceOf(b).compareTo(experienceOf(a));
            });
        final source = _selector.sourceReliability;
        ordered = ContextualSearchPlanner.quick(
          baseline: rotate(quickMix),
          historical: historical,
          desirability: (s) {
            final old = _selector.experienceScore(s, context, now:rankingTime);
            // Keep a cold neural model neutral; it must not steer the first searches.
            final model = _selector.samples >= 3
                ? _selector.score(s, network, null, context:context) : .5;
            final sourceValue = source.estimate(s, context, now:rankingTime).optimistic;
            return .50 * old + .35 * sourceValue + .15 * model;
          },
          sourceExposure: (s) => source.estimate(s, context, now:rankingTime).exposure,
          limit: 48,
        );
      }
      if (!deep && adaptiveRankingEnabled) {
        ordered = ConnectionStrategy.select(ordered, limit: 48, priority: priority);
      }
      final recoveryRanked = _searchRecovery
          ? RecoveryPlanner.order(pool,recoveryHistory,context,rankingTime) : mixed;
      if (_searchRecovery) ordered = recoveryRanked.take(deep ? 96 : 48).toList();
      // Quick search without a proven server: screen up to a whole group in parallel through
      // the candidate core and stop at the first that passes, instead of paying up to 5 s
      // per dead server in a sequential tunnel loop. A proven server still goes first, as before.
      final quickFirstWins = !deep && !_searchRecovery && engine is CandidateHost &&
          (Platform.isAndroid || !ordered.any((s) => priority(s) == 1));
      if(engine is CandidateHost && (_searchRecovery || quickFirstWins || (deep && !ordered.any((s) => priority(s) == 1)))) {
        final lab=_candidateLab = CandidateLab(engine as CandidateHost,recovery:_searchRecovery,
          resolveCache:_resolveCache,resolveScope:context.environmentKey);
        final proxyRanked=ContextualSearchPlanner.proxyQueue(ranked:ordered, limit:ordered.length, priority:priority);
        final limit=quickFirstWins ? min(48,_policy.fastCandidates)
            : _searchRecovery ? (deep ? 64 : 16) : min(96,_policy.deepCandidates);
        final known=proxyRanked.where((s)=>_selector.recentSpeed(s,context)>=targetBytesPerSecond).toList()
          ..sort((a,b)=>_selector.recentSpeed(b,context).compareTo(_selector.recentSpeed(a,context)));
        final benchmark=(quickFirstWins || known.isEmpty)?null:known.first;
        final proxyPool = _searchRecovery
            ? recoveryRanked.where((s)=>s.protocol!='wireguard').take(limit).toList()
            : [...rotate(proxyRanked.where((s)=>s!=benchmark).toList()).take(limit-(benchmark==null?0:1)),
                if(benchmark!=null) benchmark];
        autoAttemptReports.add('Ротация: сначала ещё не проверенные в этой сети; затем проверенные давно. До ${proxyPool.length} кандидатов, история до 7 дней.');
        Future<NetworkContext>? routeRead;
        NetworkContext? routeSnapshot;
        DateTime? routeReadAt;
        Future<bool> validRoute() async {
          if(cancelled()) return false;
          if(routeSnapshot==null || routeReadAt==null || DateTime.now().difference(routeReadAt!)>=const Duration(milliseconds:500)) {
            final pending=routeRead ??= _network();
            try {routeSnapshot=await pending;routeReadAt=DateTime.now();}
            finally {if(identical(routeRead,pending)) routeRead=null;}
          }
          final current=routeSnapshot!;
          return !cancelled() && !current.vpnPresent && !current.ambiguous && context.sameConnection(current);
        }
        final analysis=networkAnalysis?.fresh(context,DateTime.now())==true?networkAnalysis:null;
        autoAttemptReports.add('Профиль сети: таймаут HTTPS через прокси ${_searchRecovery ? 3 : analysis?.candidateTimeout.inSeconds??6} с; '
          '${analysis?.preferLiteralEndpoint==true?"IP-адреса серверов получают приоритет из-за неподтверждённого системного DNS":"имена и IP сохраняются в подборе"}; '
          'замеров скорости ${_searchRecovery || quickFirstWins ? 0 : deep || analysis?.extraSpeedSample==true?3:2}');
        searchProgress.stage = 'прокси-профили';
        searchProgress.total = proxyPool.length; searchProgress.completed = 0;
        final xrayClock = Stopwatch()..start();
        final quickScreenSeconds = Platform.isAndroid && proxyPool.any((server) => (latency[server.id]?.milliseconds ?? 0) >= 500) ? 4 : 3;
        autoAttemptReports.add('Предварительный скрининг: до ${proxyPool.length} прокси-профилей; это количество, не секунды. WireGuard здесь не фильтруется прокси-тестом и идёт в отдельную очередь реального туннеля.');
        final findings=await lab.run(proxyPool,deep:deep,healthOnly:_searchRecovery,metered:context.metered!=false,target:targetBytesPerSecond,analysis:analysis,
          latencyHints:Platform.isAndroid ? {for (final server in proxyPool) if (latency[server.id]?.milliseconds != null) server.id:latency[server.id]!.milliseconds!} : const {},policy:SelectionPolicy(
            fastCandidates:_policy.fastCandidates,deepCandidates:_policy.deepCandidates,
            fastSeconds:quickFirstWins ? (Platform.isAndroid
              ? min(quickScreenSeconds, max(1, _searchDeadline!.difference(DateTime.now()).inSeconds - 11))
              : SelectionPolicy.quickFirstWinsSeconds(_searchDeadline!.difference(DateTime.now()).inSeconds))
              : min(_searchRecovery ? 5 : _policy.fastSeconds,max(1,_searchDeadline!.difference(DateTime.now()).inSeconds)),
            deepSeconds:min(_searchRecovery ? 18 : _policy.deepSeconds,max(1,_searchDeadline!.difference(DateTime.now()).inSeconds))),
          onAttempt:attempted, firstWins:quickFirstWins, routeValid:validRoute, status:(value){autoStatus=value;_notify();},
          onResult:(finding){
            searchProgress.completed++;
            autoAttemptReports.add('Прокси-проверка: ${finding.report}');_notify();
          });
        searchTrace.add('Xray-проверка', input: proxyPool.length,
          output: findings.where((f)=>_searchRecovery || quickFirstWins ? f.error == null && f.latencyMs != null : f.usable).length,
          elapsed: xrayClock.elapsed);
        if(cancelled()) return;
        for(final f in findings) {
          if(f.usable) {
            await _remember(f.server,context,f.latencyMs,
              'proxy_verified',speed:f.speed,reward:.2+.8*(f.speed/(f.speed+targetBytesPerSecond))*f.consistency);
          }
          else if(quickFirstWins && f.error == null && f.latencyMs != null) {
            // Passed the proxy check without a speed test: a weak but real success.
            await _remember(f.server,context,f.latencyMs,'proxy_verified',reward:.2);
          }
          else if(f.error?.startsWith('HTTPS через прокси:')==true) {
            await _remember(f.server,context,null,'proxy_unconfirmed',evidence:FeatureStats.failureEvidence(f.error));
          }
        }
        clearRankCaches(); // proxy_verified results were just recorded and change priority()
        final usable=findings.where((f)=>_searchRecovery || quickFirstWins ? f.error == null && f.latencyMs != null : f.usable).toList();
        if (_searchRecovery || quickFirstWins) usable.sort((a,b)=>a.latencyMs!.compareTo(b.latencyMs!));
        final terminalRejected = findings.where((f)=>f.terminalFailure)
            .map((f)=>ConnectionStrategy.profileKey(f.server)).toSet();
        final rankedFallback = mixed.where((s)=>!terminalRejected.contains(ConnectionStrategy.profileKey(s))).toList();
        ordered=ConnectionStrategy.tunnelQueue(
          usable.map((f)=>f.server).toList(), _searchRecovery ? recoveryRanked : rankedFallback,
          deep:deep, priority:priority,
          screened: findings.where((f)=>quickFirstWins ? f.error != null : !f.usable).map((f)=>ConnectionStrategy.profileKey(f.server)).toSet(),
          excluded: terminalRejected);
        if (_searchRecovery) {
          final confirmed=usable.map((f)=>ConnectionStrategy.profileKey(f.server)).toSet();
          final failed=findings.where((f)=>f.error!=null).map((f)=>ConnectionStrategy.profileKey(f.server)).toSet();
          final seen=<String>{};
          ordered = [
            ...usable.map((f)=>f.server),
            ...recoveryRanked.where((s)=>!terminalRejected.contains(ConnectionStrategy.profileKey(s)) && !confirmed.contains(ConnectionStrategy.profileKey(s)) && !failed.contains(ConnectionStrategy.profileKey(s))),
            ...recoveryRanked.where((s)=>!terminalRejected.contains(ConnectionStrategy.profileKey(s)) && failed.contains(ConnectionStrategy.profileKey(s))),
          ].where((s)=>seen.add(ConnectionStrategy.profileKey(s))).take(deep ? 8 : 16).toList();
        }
        autoAttemptReports.add('Прокси: в выборке ${proxyPool.length}, результатов ${findings.length}, '
          'подтверждено ${usable.length}. Очередь VPN: ${ordered.length}/${deep ? ConnectionStrategy.deepTunnelLimit : ConnectionStrategy.quickTunnelLimit}; '
          'неподтверждённые кандидаты требуют проверки туннеля.');
        autoAttemptReports.add('Воронка: ${searchTrace.summary}');
        if(ordered.isEmpty) {
          _roundCanContinue=true;
          autoStatus='Прокси-проверка не нашла подтверждённого HTTPS и загрузки. VPN не включён; подробности в диагностике.';
          return;
        }
      }
      searchProgress.stage = 'VPN-попытки';
      searchProgress.total = ordered.length;
      searchProgress.completed = 0;
      final finalists = <({VpnServer server, double utility, int speed, bool qualified})>[];
      autoPlan = '${_selectionTarget == null && !_requiresSpeed ? '' : 'Цель скорости: ${(targetBytesPerSecond * 8 / 1000000).toStringAsFixed(1)} Мбит/с · '}${deep ? 'Глубокий' : 'Быстрый'} подбор · очередь: ${ordered.length} · план: ${ordered.map((s) => s.protocol).join(' → ')}';
      autoAttemptReports.add(autoPlan);
      // Keep a bounded per-candidate window after proxy screening; log actual queue size and elapsed time.
      final searchClock = Stopwatch()..start();
      final budget = Duration(seconds:min(deep ? 640 : 120,max(1,_searchDeadline!.difference(DateTime.now()).inSeconds)));
      var attempt = 0;
      var localRuntimeFailureStreak = 0;
      for (final server in ordered) {
        if (cancelled()) return;
        if (searchClock.elapsed >= budget) {
          autoAttemptReports.add('Лимит времени этапа VPN: проверено $attempt/${ordered.length}');
          break;
        }
        if (deep && finalists.where((candidate) => !_requiresSpeed || candidate.qualified).length >= 2) break;
        final beforeAttempt = await _network();
        if (!context.sameConnection(beforeAttempt)) {
          final reason = context.connectionChangeSummary(beforeAttempt);
          autoStatus = 'Сеть изменилась — запуск остановлен · $reason';
          autoAttemptReports.add('Контроль сети перед попыткой $attempt: $reason');
          return;
        }
        if (cancelled()) return;
        await attempted([server]);
        if (cancelled()) return;
        attempt++;
        final attemptClock = Stopwatch()..start();
        autoStatus = 'ИИ-подбор: попытка $attempt/${ordered.length} · ${server.protocol} · подключение и проверка'; _notify();
        await importProfile(server.profile, server.name, 'ИИ-подбор · ${server.source}', updateFilter: false);
        if (cancelled()) return;
        if (deep && _searchRecovery) {
          final available = _searchDeadline!.difference(DateTime.now());
          if (available <= Duration.zero) break;
          await _quickAttempt(Duration(milliseconds:min(15000,available.inMilliseconds)));
        } else if (deep) {
          await connect(null, automatic: true);
        } else {
          final available = _searchDeadline!.difference(DateTime.now());
          if (available <= Duration.zero) break;
          final endpointRtt = latency[server.id]?.milliseconds ?? 0;
          final attemptLimitMs = Platform.isAndroid
              ? (endpointRtt >= 500 ? 6000 : 4500)
              : 5000;
          await _quickAttempt(Duration(milliseconds:min(attemptLimitMs,available.inMilliseconds)));
        }
        if (_localNetworkFailure) {
          autoStatus = 'Подбор остановлен: ошибка выбора базовой сети, серверы не оценивались';
          autoAttemptReports.add('Подготовка подключения: ${message ?? "базовая сеть недоступна"}. Туннель не запускался; результат не записан как отказ сервера.');
          return;
        }
        final remaining=max(1,budget.inMilliseconds-searchClock.elapsedMilliseconds);
        final deadline = DateTime.now().add(Duration(milliseconds:min(70000,remaining)));
        while (!cancelled() && (state == ConnectionState.connecting || _stopping) && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
        autoAttemptReports.add('Время попытки $attempt: ${attemptClock.elapsed.inSeconds} с · остаток бюджета: ${max(0, budget.inSeconds - searchClock.elapsed.inSeconds)} с');
        if (cancelled()) { if (_nativeNeedsStop) await disconnect(); return; }
        final duringVpn = await _network();
        final sameNetwork = context.sameConnection(duringVpn);
        if (cancelled()) { if (_nativeNeedsStop) await disconnect(); return; }
        var success = state == ConnectionState.connected && connectionVerified;
        if (_selectionTarget != null || _requiresSpeed) {
          success = state == ConnectionState.connected && (measuredBytesPerSecond ?? 0) >= targetBytesPerSecond;
        }
        final speeds = <int>[];
        if (measuredBytesPerSecond != null) speeds.add(measuredBytesPerSecond!);
        var repeatFailed = false;
        if (deep && !_searchRecovery && state == ConnectionState.connected && measuredBytesPerSecond != null && sameNetwork) {
          for (var round = 0; round < 2; round++) {
            autoStatus = 'Сравнение $attempt/${ordered.length} · ${server.protocol} · замер ${round + 2}/3'; _notify();
            try {
              final result = await _probeTunnel();
              if (cancelled()) return;
              final current = await _network();
              if (!context.sameConnection(current)) {
                if (_nativeNeedsStop) await disconnect();
                autoStatus = 'Сеть изменилась — результаты не смешиваются'; return;
              }
              final speed = (result?['bytesPerSecond'] as num?)?.toInt();
              if ((result?['delay'] as num? ?? -1) < 0 || speed == null) { repeatFailed = true; break; }
              speeds.add(speed);
            } catch (_) { repeatFailed = true; break; }
          }
          if (cancelled()) return;
          speeds.sort();
          success = !repeatFailed && SpeedPolicy.stableSamples(speeds, targetBytesPerSecond);
        }
        final medianSpeed = speeds.isEmpty ? null : speeds[speeds.length ~/ 2];
        final usable = state == ConnectionState.connected && !repeatFailed &&
            (internetVerified || (medianSpeed != null && medianSpeed > 0)) &&
            speeds.every((speed) => speed > 0) && sameNetwork;
        // Short repeated downloads measure consistency, not long-session stability.
        final utility = medianSpeed == null ? 0.0 :
          (.75 * (medianSpeed / (medianSpeed + 524288)) +
           .25 * (speeds.first / max(1, speeds.last))).toDouble();
        searchProgress.completed = attempt;
        final attemptResult = success ? 'успех' : usable
          ? (medianSpeed == null ? 'HTTPS подтверждён · скорость измеряется' : 'работает, ниже цели')
          : 'не подтверждено';
        _appendMessage('Попытка $attempt/${ordered.length} · ${server.protocol} · $attemptResult', error: !success);
        _notify();
        autoAttemptReports.add('Попытка $attempt · ${server.protocol} · $attemptResult · ${server.source}\n${message ?? connectionStage ?? 'Нет подробностей'}');
        final localRuntimeFailure = !success && !usable &&
            XrayFailure.isLocalRuntimeFailure(message);
        if (localRuntimeFailure) {
          localRuntimeFailureStreak++;
          autoAttemptReports.add('Локальная ошибка запуска VPN: сервер не получил отрицательную оценку; проверка следующего кандидата будет отложена.');
        } else {
          localRuntimeFailureStreak = 0;
        }
        if (sameNetwork && !context.ambiguous && !duringVpn.ambiguous) {
          final verifiedRtt = serverHealth(server)?.protocolVerified == true
              ? serverHealth(server)?.milliseconds
              : latency[server.id]?.protocolVerified == true ? latency[server.id]?.milliseconds : null;
          final outcome = localRuntimeFailure ? 'network_uncertain' :
              success ? 'verified' : usable ? 'usable' :
              medianSpeed != null ? 'slow_or_unstable' : 'unconfirmed';
          await _remember(server, context, verifiedRtt, outcome,
            speed: medianSpeed, reward: medianSpeed == null || repeatFailed ? null : .2 + .8 * utility);
        }
        if (localRuntimeFailure) {
          // Give Windows time to release the fixed TUN adapter after Xray exits.
          await Future<void>.delayed(const Duration(milliseconds: 750));
          if (localRuntimeFailureStreak >= 2) {
            autoStatus = 'Подбор приостановлен: повторяется локальная ошибка Xray/TUN. Серверы не помечены неисправными; проверьте состояние VPN-адаптера Windows.';
            return;
          }
        }
        if (_searchRecovery && usable && !context.ambiguous && !duringVpn.ambiguous) {
          connectionVerified = success;
          autoStatus = 'Связь восстановлена: HTTPS через VPN подтверждён. '
              'Рабочий туннель сохранён; скорость ${medianSpeed == null ? "не измерена" : success ? "достигла цели" : "ниже цели"}.';
          return;
        }
        if (usable && !context.ambiguous && (!_requiresSpeed || success || deep)) {
          finalists.add((server: server, utility: utility,
            speed: speeds.isEmpty ? 0 : speeds.first, qualified: success));
          autoAttemptReports.add('${speeds.length} замер(а): ${speeds.map((n) => '${(n / 1024).round()} КиБ/с').join(', ')}');
        }
        if (cancelled()) { if (_nativeNeedsStop) await disconnect(); return; }
        if (!deep && sameNetwork && (success ||
            (usable && ((_selectionTarget == null && !_requiresSpeed) ||
                engine is QuickProbeSupport)))) {
          connectionVerified = success;
          autoStatus = success
            ? 'ИИ выбрал VPN: HTTPS и скорость подтверждены · опыт: ${_selector.samples}'
            : engine is QuickProbeSupport
              ? 'VPN подключён: HTTPS подтверждён; скорость ещё измеряется или ниже цели. Глубокий подбор может найти быстрее.'
              : 'ИИ сохранил первый рабочий VPN; скорость ниже цели. Глубокий подбор может найти быстрее.';
          return;
        }
        // Proxy candidates were compared before TUN activation. Once the live
        // tunnel meets the goal in all three samples, preserve this session:
        // disconnect/reconnect can yield a different route or fail entirely.
        if (deep && _requiresSpeed && success && usable &&
            !context.ambiguous && !duringVpn.ambiguous && speeds.length == 3) {
          connectionVerified = true;
          measuredBytesPerSecond = medianSpeed;
          autoStatus = 'Сохранён текущий VPN: цель скорости подтверждена в 3 замерах; дальнейшие переключения остановлены';
          return;
        }
        // Keep the best live tunnel when comparison is complete: reconnecting
        // a public endpoint can fail even immediately after a successful sample.
        final comparisonDone = finalists.where((candidate) => !_requiresSpeed || candidate.qualified).length >= 2 || server == ordered.last || searchClock.elapsed >= budget;
        if (deep && usable && !context.ambiguous && comparisonDone &&
            finalists.every((candidate) => _requiresSpeed ? candidate.speed <= speeds.first : candidate.utility <= utility)) {
          connectionVerified = success;
          measuredBytesPerSecond = medianSpeed;
          autoStatus = success ? 'Сохранён лучший из ${finalists.length} измеренных вариантов без переподключения'
            : 'Сохранён резервный VPN; скорость ниже цели или нестабильна.';
          return;
        }
        final failure = message;
        if (_nativeNeedsStop) await disconnect();
        message = failure;
        if (_nativeNeedsStop) { autoStatus = 'Подбор остановлен: отключение не подтверждено'; return; }
        // VPN transport metadata can hide the underlying Wi-Fi/cellular network.
        // For failed candidates compare after teardown, before starting the next one.
        final afterVpn = await _network();
        if (cancelled()) return;
        if (!context.sameConnection(afterVpn)) {
          final reason = context.connectionChangeSummary(afterVpn);
          autoStatus = 'Сеть изменилась — запуск остановлен · $reason';
          autoAttemptReports.add('Контроль сети после отключения кандидата $attempt: $reason');
          return;
        }
        // An unknown launch/probe failure is not a negative server training label.
        if (!sameNetwork) await _remember(server, context, null, 'network_uncertain');
      }
      if (finalists.isNotEmpty) {
        finalists.sort((a, b) => _requiresSpeed ? b.speed.compareTo(a.speed) : b.utility.compareTo(a.utility));
        var restoreAttempt = 0;
        // One bounded retry per finalist, after trying the other known-good paths.
        for (final finalist in [...finalists, ...finalists]) {
          restoreAttempt++;
          if (cancelled()) return;
          if (!context.sameConnection(await _network())) { autoStatus = 'Сеть изменилась — восстановление VPN остановлено'; return; }
          autoStatus = 'Повторное подключение лучшего из ${finalists.length} проверенных вариантов'; _notify();
          await importProfile(finalist.server.profile, finalist.server.name, 'ИИ · финал', updateFilter: false);
          if (cancelled()) return;
          await connect(null);
          if (_localNetworkFailure) {
            autoStatus = 'Восстановление остановлено: ошибка выбора базовой сети';
            autoAttemptReports.add('Подготовка восстановления: ${message ?? "базовая сеть недоступна"}. Туннель не запускался.');
            return;
          }
          final deadline = DateTime.now().add(const Duration(seconds: 70));
          while (!cancelled() && (state == ConnectionState.connecting || _stopping) && DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds: 200));
          }
          if (cancelled()) { if (_nativeNeedsStop) await disconnect(); return; }
          autoAttemptReports.add('Восстановление $restoreAttempt · ${finalist.server.protocol} · ${message ?? connectionStage ?? 'Нет подробностей'}');
          if (state == ConnectionState.connected && (connectionVerified || (measuredBytesPerSecond ?? 0) > 0) && context.sameConnection(await _network())) {
            if (_selectionTarget != null || _requiresSpeed) connectionVerified = finalist.qualified && (measuredBytesPerSecond ?? 0) >= targetBytesPerSecond;
            autoStatus = connectionVerified
                ? 'Выбран лучший из ${finalists.length} измеренных вариантов · опыт: ${_selector.samples}'
                : 'Сохранён резервный VPN; скорость ниже цели или нестабильна. Можно повторить подбор позже.'; return;
          }
          if (_nativeNeedsStop) await disconnect();
          if (_nativeNeedsStop) return;
        }
      }
      _roundCanContinue = true;
      autoStatus = finalists.isNotEmpty
        ? 'Найдено ${finalists.length} рабочих вариантов, но повторное подключение не прошло проверку. Причины восстановления — в диагностике.'
        : 'Проверено $attempt вариантов: соединение с подходящей загрузкой не найдено. Результаты всех попыток — в диагностике.';
    } catch (error) { if(!cancelled()) autoStatus = 'Подбор остановлен: ${error is StateError ? error.message : error.runtimeType}. Подробности в диагностике.'; }
    finally {
      try { await store.saveAttempts('${DateTime.now().toIso8601String()}\n${autoAttemptReports.join('\n\n')}'); } catch (_) { }
      if (!_disposed) _notify(); }
  }
  final CandidateLab Function(ReserveCandidateHost)? _reserveLabFactory;
  final DateTime Function() _reserveNow;
  Future<void> checkReserve() => _watchReserve(force: true);
  // Opt-in: retain the existing reserve toggle until native packet gating is available.
  bool reserveEnabled = false;
  String reserveStatus = 'Автоматический поиск резерва выключен';
  final _handoverPolicy = HandoverPolicy();
  Timer? _reserveTimer;
  CandidateLab? _reserveLab;
  bool _reserveBusy = false;
  bool _handoverInProgress = false;
  bool _trafficGateReleaseInProgress = false;
  DateTime? _trafficGateRetryAt;
  final SmartIdlePolicy _idlePolicy;
  bool get _reserveAllowed => _foreground || _desktop || Platform.isAndroid;
  int _reserveEpoch = 0, _reserveCursor = 0;
  CandidateResult? _reserve;
  DateTime? _reserveTime, _reserveAttempt;
  NetworkContext? _reserveNetwork;
  void _syncSmartIdleKeepAlive(bool enabled) {
    if (engine is! SmartIdleControlHost || _smartIdleKeepAliveState == enabled) return;
    _smartIdleKeepAliveState = enabled;
    unawaited((engine as SmartIdleControlHost).setSmartIdleMonitoring(enabled)
      .catchError((Object error) {
        if (enabled) _smartIdleKeepAliveState = false;
        if (enabled && reserveEnabled && state == ConnectionState.connected && !_disposed) {
          reserveEnabled = false;
          _cancelReserve();
          reserveStatus = 'Android не запустил фоновую службу Smart Idle; автоматический поиск выключен';
          _notify();
          if (engine is TrafficGateHost && (engine as TrafficGateHost).trafficGateActive) {
            unawaited(_releaseTrafficGate());
          }
          _scheduleTraffic();
        }
      }));
  }
  void setReserveEnabled(bool value) {
    reserveEnabled = value;
    _cancelReserve();
    reserveStatus = value ? 'Ожидание 20 секунд без пользовательского трафика' : 'Автоматический поиск резерва выключен';
    final gateActive = engine is TrafficGateHost && (engine as TrafficGateHost).trafficGateActive;
    if (value) {
      _syncSmartIdleKeepAlive(state == ConnectionState.connected);
    } else if (gateActive) {
      unawaited(_releaseTrafficGate());
    } else {
      _syncSmartIdleKeepAlive(false);
    }
    _notify();
    _scheduleTraffic();
  }
  void _cancelReserve() {
    _handoverPolicy.resetEvidence();
    _reserveEpoch++; _reserveTimer?.cancel(); _reserveTimer=null;
    _reserve=null; _reserveTime=null; _reserveNetwork=null; _reserveAttempt=null;
    unawaited(_reserveLab?.cancel().catchError((Object _) {}));
  }
  void _scheduleReserve() {
    if (!reserveEnabled || !_idlePolicy.isIdle || _disposed || !_reserveAllowed || autoSelecting || busy ||
        _reserveBusy || state != ConnectionState.connected || engine is! ReserveCandidateHost) {
      return;
    }
    _reserveTimer ??= Timer(_reserveAttempt == null ? const Duration(seconds: 1) : const Duration(minutes: 2), () {
      _reserveTimer=null; unawaited(_watchReserve());
    });
  }
  Future<void> _tryNativeReserve(List<VpnServer> candidates,
      NetworkContext context, int currentSpeed, bool Function() live) async {
    final previous = activeServer;
    if (previous == null || engine is! NativeHandoverHost) {
      reserveStatus = 'Нативное переключение недоступно на этом движке';
      return;
    }
    if (candidates.isEmpty) {
      reserveStatus = 'В каталоге нет другого профиля для проверки';
      return;
    }
    final start = _reserveCursor % candidates.length;
    final candidate = candidates[start];
    _reserveCursor++;
    if (candidate.profile == previous.profile) return;
    final host = engine as NativeHandoverHost;
    var candidateProved = false;
    _handoverInProgress = true;
    autoSelecting = true;
    reserveStatus = 'Проверка резервного ${candidate.protocol} через защищённый туннель · ${candidate.source}';
    _notify();

    Future<bool> waitForVerified({bool restoring = false}) async {
      final watch = Stopwatch()..start();
      while (!_disposed && (restoring || live()) &&
          watch.elapsed < const Duration(seconds: 25) &&
          (state != ConnectionState.connected || !internetVerified)) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      return !_disposed && (restoring || live()) &&
          state == ConnectionState.connected && internetVerified;
    }

    Future<void> restorePrevious() async {
      await importProfile(previous.profile, previous.name,
          'Восстановление · ${previous.source}', updateFilter: false);
      if (_disposed) throw StateError('Приложение закрывается');
      activeServer = previous;
      state = ConnectionState.connecting;
      connectionVerified = false;
      internetVerified = false;
      measuredBytesPerSecond = null;
      connectionStage = 'Возврат к предыдущему профилю ${previous.protocol}';
      _connectionEpoch++;
      _notify();
      if (engine is QuickProbeSupport) (engine as QuickProbeSupport).setQuickProbe(true);
      await host.switchTunnel(previous);
      if (!await waitForVerified(restoring: true)) {
        throw StateError('Предыдущий профиль не подтвердил HTTPS после отката');
      }
      measuredBytesPerSecond = currentSpeed > 0 ? currentSpeed : null;
      if (Platform.isWindows && engine is TrafficGateHost &&
          (engine as TrafficGateHost).trafficGateActive) {
        await (engine as TrafficGateHost).releaseTrafficGate();
      }
    }

    try {
      await importProfile(candidate.profile, candidate.name,
          'Резерв · ${candidate.source}', updateFilter: false);
      if (!live()) return;
      activeServer = candidate;
      state = ConnectionState.connecting;
      connectionVerified = false;
      internetVerified = false;
      measuredBytesPerSecond = null;
      connectionStage = Platform.isWindows ? 'Проверка нового профиля под WFP gate' : 'Проверка нового WireGuard/AWG peer без закрытия TUN';
      _connectionEpoch++;
      _notify();
      if (engine is QuickProbeSupport) (engine as QuickProbeSupport).setQuickProbe(true);
      await host.switchTunnel(candidate);
      if (!await waitForVerified()) {
        throw StateError('Новый профиль не прошёл HTTPS-проверку');
      }
      if (engine is QuickProbeSupport) (engine as QuickProbeSupport).setQuickProbe(false);
      final measured = await host.probeHandoverTunnel(quick: false)
          .timeout(const Duration(seconds: 40));
      final speed = (measured['bytesPerSecond'] as num?)?.toInt() ?? 0;
      final latency = (measured['latencyMs'] as num?)?.toInt() ??
          (measured['delay'] as num?)?.toInt();
      candidateProved = (measured['delay'] as num? ?? -1) >= 0 || measured['httpsVerified'] == true;
      if (!candidateProved || speed <= 0) {
        throw StateError('Новый профиль не подтвердил HTTPS и реальную скорость');
      }
      if (!live()) {
        reserveStatus = 'Поиск резерва отменён · возвращаем прежний профиль';
        await restorePrevious();
        return;
      }
      final now = _reserveNow();
      if (!_handoverPolicy.canSwitchIdle(profile: candidate.profile,
          speed: speed, current: currentSpeed, target: targetBytesPerSecond,
          measuredAt: now, now: now) ||
          !context.sameConnection(await _network()) || !live()) {
        reserveStatus = 'Резерв проверен, но преимущества недостаточно · возврат к прежнему профилю';
        await restorePrevious();
        reserveStatus = 'Прежний профиль восстановлен';
        return;
      }
      _handoverPolicy.beginSwitch(now);
      if (Platform.isWindows && engine is TrafficGateHost &&
          (engine as TrafficGateHost).trafficGateActive) {
        await (engine as TrafficGateHost).releaseTrafficGate();
      }
      measuredBytesPerSecond = speed;
      connectionVerified = true;
      internetVerified = true;
      await _remember(candidate, context, latency, 'verified', speed: speed,
          reward: .2 + .8 * (speed / (speed + targetBytesPerSecond)));
      reserveStatus = '${candidate.protocol} переключён · HTTPS подтверждён · ${(speed * 8 / 1000000).toStringAsFixed(1)} Мбит/с';
    } catch (error) {
      if (!candidateProved && reserveEnabled && !_disposed) {
        try {
          final currentNetwork = await _network();
          if (context.sameConnection(currentNetwork)) {
            _handoverPolicy.failed(candidate.profile, _reserveNow());
          }
        } catch (_) {}
      }
      if (_disposed || state == ConnectionState.disconnected || activeServer == null) {
        reserveStatus = 'Переключение отменено пользователем · VPN отключён';
        return;
      }
      try {
        if (!context.sameConnection(await _network())) {
          reserveStatus = 'Сеть изменилась · откат через прежнюю сеть отменён';
          return;
        }
      } catch (_) {
        reserveStatus = 'Физическая сеть не подтверждена · откат отменён';
        return;
      }
      reserveStatus = 'Резервный профиль не прошёл проверку · возвращаем прежний';
      _notify();
      try {
        await restorePrevious();
        reserveStatus = 'Прежний профиль восстановлен';
      } catch (_) {
        reserveEnabled = false;
        reserveStatus = 'Откат не подтверждён · автоматические переключения остановлены';
      }
    } finally {
      if (engine is QuickProbeSupport) (engine as QuickProbeSupport).setQuickProbe(false);
      autoSelecting = false;
      _handoverInProgress = false;
      _notify();
    }
  }

  Future<void> _watchReserve({bool force = false}) async {
    if (_reserveBusy || busy || autoSelecting || _disposed || !reserveEnabled || !_reserveAllowed ||
        (!force && !_idlePolicy.isIdle) || state != ConnectionState.connected || engine is! ReserveCandidateHost) {
      return;
    }
    _reserveBusy=true;
    final token=_reserveEpoch, session=_connectionEpoch;
    bool live() => !_disposed && reserveEnabled && _reserveAllowed && token==_reserveEpoch &&
      (session==_connectionEpoch || _handoverInProgress) &&
      (!autoSelecting || _handoverInProgress) && !busy &&
      (state==ConnectionState.connected || _handoverInProgress) &&
      (force || _idlePolicy.isIdle || _handoverInProgress);
    try {
      await _stopHealthChecks();
      if (!live()) return;
      final context=await _network();
      if (!live() || context.ambiguous || context.type=='offline') return;
      if (_reserveNetwork!=null && !_reserveNetwork!.sameConnection(context)) {
        _reserve=null; _reserveTime=null; _reserveAttempt=null; _handoverPolicy.resetEvidence();
      }
      _reserveNetwork=context;
      final metered=context.metered!=false;
      // Do not benchmark the live tunnel here: that would manufacture traffic and
      // defeat idle detection. Compare candidates with the last genuine tunnel sample.
      final currentSpeed=networkContext.sameConnection(context) && internetVerified
          ? measuredBytesPerSecond ?? 0 : 0;
      final needsReserve=_reserve==null || _reserveNetwork?.sameConnection(context)!=true ||
          _reserveTime==null || _reserveNow().difference(_reserveTime!)>=const Duration(minutes:2);
      final maySearch=_reserveAttempt==null || _reserveNow().difference(_reserveAttempt!)>=const Duration(minutes:10);
      if (needsReserve && maySearch && _handoverPolicy.reserveBytes(6291456,metered,_reserveNow())) {
        _reserveAttempt=_reserveNow();
        reserveStatus='Проверка запасного сервера; текущий VPN остаётся включён'; _notify();
        final catalog=await _catalogLoader();
        if (!live()) return;
        final rankAt=_reserveNow();
        final activeProtocol = activeServer?.protocol;
        final candidates=PublicCatalog.diverse([..._imports,...catalog.servers].where((s)=>
          (Platform.isWindows ? true :
            activeProtocol == 'wireguard' ? s.protocol == 'wireguard' : s.protocol != 'wireguard') &&
          s.profile!=activeServer?.profile && _handoverPolicy.eligible(s.profile,rankAt) &&
          (!_desktop || s.protocol!='vless' || ConnectionStrategy.protectedVless(s))).toList())
          ..sort((a,b) {
            final aWorked=_selector.workedBefore(a,context,now:rankAt);
            final bWorked=_selector.workedBefore(b,context,now:rankAt);
            if (aWorked!=bWorked) return aWorked ? -1 : 1;
            return _selector.experienceScore(b,context,now:rankAt)
                .compareTo(_selector.experienceScore(a,context,now:rankAt));
          });
        if (activeProtocol == 'wireguard' || (Platform.isWindows && engine is NativeHandoverHost)) {
          await _tryNativeReserve(candidates, context, currentSpeed, live);
          return;
        }
        if (candidates.isNotEmpty) {
          final start=_reserveCursor%candidates.length;
          final batch=[...candidates.skip(start),...candidates.take(start)].take(3).toList();
          _reserveCursor+=batch.length;
          final lab=_reserveLab ??= _reserveLabFactory?.call(engine as ReserveCandidateHost) ?? CandidateLab(ReserveHostAdapter(engine as ReserveCandidateHost));
          final results=await lab.run(batch,deep:false,metered:true,target:targetBytesPerSecond,
            policy:const SelectionPolicy(fastCandidates:3,fastSeconds:25),
            routeValid:() async {
              final current=await _network();
              return live() && !current.ambiguous && context.sameConnection(current);
            },status:(_){});
          if (!live()) return;
          for (final result in results) {
            if (!live()) return;
            if (result.usable) {
              await _remember(result.server,context,result.latencyMs,'proxy_verified',
                speed:result.speed,
                reward:.2+.8*(result.speed/(result.speed+targetBytesPerSecond))*result.consistency);
            } else if (result.error?.startsWith('HTTPS через прокси:')==true) {
              await _remember(result.server,context,null,'proxy_unconfirmed',
                evidence:FeatureStats.failureEvidence(result.error));
            }
          }
          final good=results.where((r)=>r.usable && r.speed>=targetBytesPerSecond).toList();
          _reserve=good.isEmpty?null:good.first; _reserveTime=_reserveNow(); _reserveNetwork=context;
        }
      }
      if (!live()) return;
      final candidate=_reserve, time=_reserveTime;
      if (candidate==null || time==null) { reserveStatus='Подходящий резерв не найден; текущий VPN сохранён'; return; }
      final fresh = _reserveNow().difference(time) < const Duration(minutes: 2);
      reserveStatus = fresh
        ? 'Резерв проверен: ${(candidate.speed*8/1000000).toStringAsFixed(1)} Мбит/с; переключение возможно при преимуществе не менее 15%'
        : 'Резерв сохранён; замер устарел. При разрыве потребуется повторное подтверждение соединения';
      // Platforms without a native traffic gate may keep a reserve for diagnostics,
      // but must not perform an unattended disconnect/reconnect handover.
      if (Platform.isWindows && engine is DesktopCapabilities && engine is! TrafficGateHost) {
        reserveStatus = fresh
          ? 'Резерв проверен: ${(candidate.speed*8/1000000).toStringAsFixed(1)} Мбит/с; автопереключение ожидает защиту трафика'
          : 'Резерв сохранён; автопереключение Windows ожидает защиту WFP';
        return;
      }
      if (_idlePolicy.isIdle && _handoverPolicy.canSwitchIdle(profile:candidate.server.profile,speed:candidate.speed,current:currentSpeed,
          target:targetBytesPerSecond,measuredAt:time,now:_reserveNow()) && context.sameConnection(await _network()) && live()) {
        final previous=activeServer;
        if (previous==null) return;
        _handoverPolicy.beginSwitch(_reserveNow());
        _handoverInProgress=true;
        autoSelecting=true;
        final watch=Stopwatch()..start();
        bool allowed()=>!_disposed && reserveEnabled && token==_reserveEpoch;
        Future<bool> activate(VpnServer server) async {
          try {
          if (!allowed() || !context.sameConnection(await _network())) return false;
          if (engine is NativeHandoverHost &&
              (Platform.isWindows || previous.protocol == server.protocol)) {
            await importProfile(server.profile,server.name,'Резерв · ${server.source}',updateFilter:false);
            if (!allowed()) return false;
            activeServer=server;
            state=ConnectionState.connecting;
            connectionVerified=false; internetVerified=false; measuredBytesPerSecond=null;
            connectionStage=Platform.isWindows ? 'Защищённое переключение Windows через WFP' : 'Нативная замена профиля внутри действующего VPN';
            _connectionEpoch++; _notify();
            if (engine is QuickProbeSupport) (engine as QuickProbeSupport).setQuickProbe(true);
            try {
              await (engine as NativeHandoverHost).switchTunnel(server);
              final handoverDeadline=DateTime.now().add(const Duration(seconds:35));
              while (allowed() && state==ConnectionState.connecting &&
                  DateTime.now().isBefore(handoverDeadline)) {
                await Future<void>.delayed(const Duration(milliseconds:200));
              }
              return allowed() && state==ConnectionState.connected && internetVerified &&
                  context.sameConnection(await _network());
            } finally {
              if (engine is QuickProbeSupport) (engine as QuickProbeSupport).setQuickProbe(false);
            }
          }
          if (engine is QuickProbeSupport) (engine as QuickProbeSupport).setQuickProbe(true);
          await disconnect(automatic:true);
          if (!allowed() || _nativeNeedsStop) return false;
          await importProfile(server.profile,server.name,'Резерв · ${server.source}',updateFilter:false);
          if (!allowed()) return false;
          await connect(null,automatic:true);
          final deadline=DateTime.now().add(const Duration(seconds:60));
          while (allowed() && (busy || _stopping || state==ConnectionState.connecting) && DateTime.now().isBefore(deadline)) {
            await Future<void>.delayed(const Duration(milliseconds:200));
          }
          final hasSpeed = measuredBytesPerSecond != null && measuredBytesPerSecond! > 0;
          final speedAcceptable = !hasSpeed || measuredBytesPerSecond! >= targetBytesPerSecond * .8;
          return allowed() && state==ConnectionState.connected && internetVerified && speedAcceptable &&
            context.sameConnection(await _network());
          } catch (_) { return false; }
          finally { if (engine is QuickProbeSupport) (engine as QuickProbeSupport).setQuickProbe(false); }
        }
        try {
          reserveStatus='Переход на проверенный резерв'; _notify();
          final ok=await activate(candidate.server);
          if (!allowed()) return;
          if (ok) {
            if (Platform.isWindows && engine is TrafficGateHost &&
                (engine as TrafficGateHost).trafficGateActive) {
              try {
                await (engine as TrafficGateHost).releaseTrafficGate();
              } catch (_) {
                reserveStatus='Финальная проверка WFP не пройдена; возвращаем прежний сервер';
                _notify();
                var restored=await activate(previous);
                if (restored && engine is TrafficGateHost &&
                    (engine as TrafficGateHost).trafficGateActive) {
                  try { await (engine as TrafficGateHost).releaseTrafficGate(); }
                  catch (_) { restored=false; }
                }
                if (!restored) reserveEnabled=false;
                reserveStatus=restored
                    ? 'Прежний сервер восстановлен после ошибки WFP'
                    : 'Откат не подтверждён; WFP продолжает блокировать прямой выход';
                return;
              }
            }
            reserveStatus = engine is TrafficGateHost && (engine as TrafficGateHost).trafficGateActive
                ? 'Резерв проверен; трафик будет выпущен после быстрой проверки при первом обращении'
                : 'Переход подтверждён за ${watch.elapsed.inSeconds} с; пауза переключений 10 минут';
          }
          else {
            _handoverPolicy.failed(candidate.server.profile,_reserveNow());
            reserveStatus='Резерв не подтвердился; одна попытка возврата'; _notify();
            var restored=await activate(previous);
            if (restored && Platform.isWindows && engine is TrafficGateHost &&
                (engine as TrafficGateHost).trafficGateActive) {
              try { await (engine as TrafficGateHost).releaseTrafficGate(); }
              catch (_) { restored=false; }
            }
            if (!allowed()) return;
            reserveStatus=restored?'Возврат подтверждён; автоматические переходы на паузе':'Возврат не подтверждён; автоматические переходы остановлены';
            if (!restored) reserveEnabled=false;
          }
        } finally { autoSelecting=false; _handoverInProgress=false; _reserve=null; _reserveTime=null; }
      }
    } catch (_) { reserveStatus='Резерв не подтверждён; повтор позже, текущий VPN не переключается'; }
    finally { _reserveLab=null; _reserveBusy=false; if (!_disposed) {_notify(); _scheduleReserve(); _scheduleBackgroundPreflight();} }
  }

  String? reconnectAdvice;
  Timer? _healthTimer;
  void _scheduleHealthStatus() {
    _healthTimer?.cancel();
    if (_disposed || !_foreground || !Platform.isAndroid) return;
    _healthTimer = Timer(const Duration(seconds: 5), () async {
      try {
        final value = await const MethodChannel('quietvpn/quality-notification')
            .invokeMapMethod<String,dynamic>('status');
        if (_disposed) return;
        final text = value?['message'] as String?;
        reconnectAdvice = text == null || text.isEmpty ? null : text;
        if (reconnectAdvice != null) connectionVerified = false;
        _notify();
      } catch (_) { }
      if (!_disposed) _scheduleHealthStatus();
    });
  }
  Future<void> reconnectFromAdvice({bool findAnother = false}) async {
    if (busy || autoSelecting) return;
    await disconnect();
    if (_disposed || _nativeNeedsStop) return;
    if (findAnother) { await autoConnect(deep: true); }
    else { await connect(null); }
  }

  bool _foreground = true, _disposed = false, _nativeNeedsStop = false, _stopping = false;
  bool _localNetworkFailure = false;
  bool _verifying = false;
  bool _nativeConnected = false;
  String? _pendingFailure;
  bool get canDisconnect => _nativeNeedsStop;
  int _connectionEpoch = 0, _probeEpoch = 0;
  Timer? _poll, _connectTimeout, _trafficTimer;
  final traffic = TrafficMeter();
  final _clock = Stopwatch()..start();
  String? connectionStage;
  Future<void> _releaseTrafficGate() async {
    if (_trafficGateReleaseInProgress || _disposed || engine is! TrafficGateHost ||
        !(engine as TrafficGateHost).trafficGateActive) {
      return;
    }
    _trafficGateReleaseInProgress = true;
    try {
      await (engine as TrafficGateHost).releaseTrafficGate();
      _trafficGateRetryAt = null;
      _idlePolicy.reset();
      reserveStatus = 'Трафик разблокирован после повторной HTTPS-проверки';
      if (!reserveEnabled) {
        _syncSmartIdleKeepAlive(false);
      }
    } catch (error) {
      _trafficGateRetryAt = _reserveNow().add(const Duration(seconds: 10));
      reserveStatus = 'HTTPS-проверка при возобновлении не пройдена; трафик остаётся заблокирован. Повтор через 10 секунд';
    } finally {
      _trafficGateReleaseInProgress = false;
      _notify();
    }
  }

  void _scheduleTraffic() {
    _trafficTimer?.cancel();
    final source = engine is TrafficSource ? engine as TrafficSource : null;
    // Live throughput is a UI feature, independent of Smart Idle/reserve eligibility.
    // Keep sampling while connected on both desktop and Android; reserve policy
    // remains separately gated below by reserveEnabled / trafficGateActive.
    if (_disposed || state != ConnectionState.connected || source == null) {
      traffic.reset(); _idlePolicy.reset(); return;
    }
    final epoch = _connectionEpoch;
    _trafficTimer = Timer(const Duration(seconds: 1), () async {
      TrafficCounters? counters;
      try { counters = await source.readTraffic().timeout(const Duration(seconds: 2)); } catch (_) { }
      // Sampling also drives the always-visible throughput indicator. Do not
      // stop this loop when Smart Idle is disabled or reserve checks are ineligible.
      if (_disposed || epoch != _connectionEpoch || state != ConnectionState.connected) return;
      final gateActive = engine is TrafficGateHost && (engine as TrafficGateHost).trafficGateActive;
      final wasIdle = _idlePolicy.isIdle;
      if (counters == null) {
        traffic.reset();
        _idlePolicy.observe(null, _reserveNow(), strictActivity:gateActive);
      } else {
        traffic.sample(counters, _clock.elapsed);
        _idlePolicy.observe(counters, _reserveNow(), strictActivity:gateActive);
      }
      if (wasIdle && !_idlePolicy.isIdle) {
        _reserveTimer?.cancel(); _reserveTimer=null;
        if (_reserveBusy && !_handoverInProgress) {
          unawaited(_reserveLab?.cancel().catchError((Object _) {}));
          if (_reserve == null) _reserveAttempt = null;
          reserveStatus='Пользовательский трафик возобновился; поиск альтернатив остановлен';
        }
      }
      if (gateActive && (!_idlePolicy.isIdle || !reserveEnabled) &&
          (_trafficGateRetryAt == null || !_reserveNow().isBefore(_trafficGateRetryAt!))) {
        unawaited(_releaseTrafficGate());
      }
      if (_idlePolicy.isIdle && reserveEnabled) _scheduleReserve();
      _notify(); _scheduleTraffic();
    });
  }
  StreamSubscription<EngineEvent>? _subscription;
  VpnServer? get selected {
    for (final server in servers) { if (server.id == selectedId) return server; }
    return null;
  }
  String? _qualityNoticeKey;
  void _notify() {
    if (_disposed) return;
    if (state == ConnectionState.connected) sessionClock.connected();
    if (!_nativeNeedsStop && (state == ConnectionState.disconnected || state == ConnectionState.error)) sessionClock.stopped();
    if (autoStatus != null && autoStatus != _lastActivity) {
      _lastActivity = autoStatus;
      // Live search updates belong to one changing bubble, not chat history.
      if (!autoSelecting) _appendMessage(autoStatus!, error: !connectionVerified);
    }
    if (state != _lastState) {
      _lastState = state;
      if (state == ConnectionState.error && !autoSelecting) {
        _appendMessage(message ?? 'Не удалось подключиться', error: true);
      } else if (!autoSelecting && state == ConnectionState.connecting) {
        _appendMessage('Подключение…');
      } else if (!autoSelecting && state == ConnectionState.disconnected && _messages.isNotEmpty) {
        _appendMessage('VPN отключён');
      }
    }
    if (reconnectAdvice != null && reconnectAdvice != _lastAdvice) {
      _appendMessage(reconnectAdvice!, error: true);
    }
    _lastAdvice = reconnectAdvice;
    if (Platform.isAndroid) {
      final active = !autoSelecting && !_stopping && state == ConnectionState.connected;
      final speed = active ? measuredBytesPerSecond ?? 0 : 0;
      final key = '$active|$speed|$targetBytesPerSecond|$_connectionEpoch';
      if (key != _qualityNoticeKey) {
        _qualityNoticeKey = key;
        unawaited(const MethodChannel('quietvpn/quality-notification').invokeMethod<void>('update',
          {'active': active, 'speed': speed, 'target': targetBytesPerSecond}).catchError((Object _) { }));
      }
    }
    _scheduleReserve();
    notifyListeners();
  }

  Future<void> initialize() async {
    _subscription = engine.events.listen(_onEvent);
    try {
      _imports = await store.load();
      try { _selector = AdaptiveSelector.decode(await store.loadSelector()); } catch (_) { }
      try {
        final raw = await store.loadNetworkLab();
        if (raw != null) {
          _labStorage = Map<String,dynamic>.from(jsonDecode(raw) as Map); _featureStats = null;
          adaptiveRankingEnabled = _labStorage['adaptiveRankingEnabled'] != false;
        }
      } catch (_) { /* Use safe local defaults when the old file is absent. */ }
      try {
        final previous = await store.loadAttempts();
        if (previous != null && previous.isNotEmpty) autoAttemptReports.add('Предыдущий подбор (сохранённый отчёт):\n$previous');
      } catch (_) { }
      if(engine is CandidateHost) {
      try {
        final raw=await store.loadNetworkLab();
        if(raw!=null) { _labStorage=Map<String,dynamic>.from(jsonDecode(raw) as Map); _featureStats = null; }
        if(_labStorage['policy'] is String) { final saved=SelectionPolicy.parse(_labStorage['policy'] as String); if(saved.version >= 2) _policy=saved; }
        if (_migrateNetworkLabKeys()) await _saveLab();
        final context=await _network();
        for(final entry in _labStorage['analyses'] as List? ?? []) {
          final stored = Map<String,dynamic>.from(entry as Map);
          if (stored['key'] != context.persistedEnvironmentKey) continue;
          stored['key'] = context.environmentKey; // raw key exists only in memory
          final a=NetworkAnalysis.fromJson(stored);
          if(a.fresh(context,DateTime.now())) {networkAnalysis=a;analysisStatus=a.label;break;}
        }
      } catch(_) { }
      }
      if (engine is SearchCancelHost) {
        _searchCancelSubscription = (engine as SearchCancelHost).searchCancelRequests.listen((_) {
          if (autoSelecting) unawaited(cancelAutoSelection());
        });
      }
      if (engine is SmartIdleControlHost) {
        _smartIdleStopSubscription = (engine as SmartIdleControlHost).smartIdleStopRequests.listen((_) {
          setReserveEnabled(false);
          reserveStatus = 'Умный простой выключен из уведомления';
          _notify();
        });
      }
      await engine.initialize();
      try { networkContext = await _network(); } catch (_) { /* Metadata is optional. */ }
      // Seed the connection identity before restoring health. Otherwise the first
      // background sweep sees a null previous context and clears the valid cache.
      _healthContext = networkContext;
      // Restore only fresh HTTPS observations from the same network. The cache
      // lives in encrypted storage; profile keys never enter diagnostics or logs.
      try {
        final rawHealth = await store.loadProtocolHealth();
        if (rawHealth != null) {
          final cache = Map<String, dynamic>.from(jsonDecode(rawHealth) as Map);
          final rawNetworkKey = cache['networkKey']?.toString();
          final storedNetworkKey = rawNetworkKey == null
              ? null : NetworkContext.persistedKey(rawNetworkKey);
          if (storedNetworkKey != null && storedNetworkKey != rawNetworkKey) {
            // Migrate the previous raw environment key immediately.
            cache['networkKey'] = storedNetworkKey;
            await store.saveProtocolHealth(jsonEncode(cache));
          }
          if (storedNetworkKey == networkContext.persistedEnvironmentKey &&
              cache['entries'] is Map) {
            final entries = Map<String, dynamic>.from(cache['entries'] as Map);
            for (final entry in entries.entries) {
              final row = Map<String, dynamic>.from(entry.value as Map);
              final checkedAt = DateTime.tryParse(row['checkedAt']?.toString() ?? '');
              final stateName = row['state']?.toString();
              final matches = Reachability.values.where((value) => value.name == stateName);
              final state = matches.isEmpty ? null : matches.first;
              if (checkedAt == null || state == null ||
                  (state != Reachability.reachable && state != Reachability.unreachable)) {
                continue;
              }
              final result = HealthResult(state, (row['milliseconds'] as num?)?.toInt(),
                  row['method']?.toString() ?? '', checkedAt);
              if (!ProtocolHealthPolicy.needsProbe(result, DateTime.now())) {
                _protocolHealth[entry.key] = result;
              }
            }
          }
        }
      } catch (_) { /* Invalid or obsolete cache is ignored safely. */ }
      ready = true;
      // Warm every restored source group on Windows, where there is no Android JobScheduler.
      // The first quick
      // search still uses local snapshots immediately; completed refreshes are
      // then reused by subsequent searches without waiting on subscription hosts.
      if (_autoRefreshCatalog && Platform.isWindows && engine is CandidateHost &&
          networkContext.metered != true) {
        unawaited(() async {
          try {
            final refreshed = await PublicCatalog.shared.load();
            if (!_disposed) _healthCatalog = refreshed.servers;
          } catch (_) { /* Local validated snapshots remain the quick-search fallback. */ }
        }());
      }
    } catch (_) { message = 'Не удалось инициализировать VPN или защищённое хранилище. На Windows проверьте установку и запуск от администратора.'; state = ConnectionState.error; }
    if (servers.isNotEmpty) selectedId = servers.first.id;
    _scheduleProbe(immediate: true); _scheduleBackgroundPreflight(immediate: true); _scheduleBaseline(immediate: true); _scheduleHealthStatus(); _notify();
  }
  void refreshLatency() {
    if (engine is CandidateHost) {
      _protocolHealth.clear(); _backgroundHealth.clear(); health.clear();
      _scheduleBackgroundPreflight(immediate: true); _notify(); return;
    }
    _probeEpoch++; monitor.cancel();
    _scheduleProbe(immediate: true);
  }
  void select(String id) { if (autoSelecting) return; selectedId = id; _notify(); }
  void filterProtocol(String? value) {
    protocolFilter = value; country = null; _invalidateServerList();
    _probeEpoch++; monitor.cancel(); _scheduleProbe(immediate: true); _notify();
  }
  void filterCountry(String? value) {
    country = value; _invalidateServerList(); _probeEpoch++; monitor.cancel();
    _scheduleProbe(immediate: true); _notify();
  }
  void setForeground(bool visible) {
    if (_disposed || _foreground == visible) return;
    _foreground = visible;
    _scheduleHealthStatus();
    // The VPN foreground service keeps Android's tunnel counters available while
    // a bypassed app is in front. Do not cancel Smart Idle just because the UI hides.
    _baselineTimer?.cancel();
    if (visible) _scheduleBaseline(immediate: true);
    _backgroundTimer?.cancel(); _backgroundEpoch++; _backgroundMonitor.cancel();
    if (!visible && !autoSelecting) { _networkAnalyzer.cancel(); _cancelAccess(); }
    if (!visible) { unawaited(_stopHealthChecks().then((_) {
      if ((_foreground || _desktop) && !_disposed) _scheduleBackgroundPreflight(immediate:true);
    })); }
    // Screen lock is not a user cancellation. An explicitly started Android
    // foreground search session owns the work until completion or manual Stop.
    _scheduleTraffic();
    _probeEpoch++; monitor.cancel(); _poll?.cancel();
    if (visible) {
      if (!autoSelecting) {
        unawaited(engine.reconcile().catchError((Object _) {
          message = 'Не удалось сверить состояние VPN'; _notify();
        }));
      }
      _scheduleProbe(immediate: true);
      _scheduleBackgroundPreflight(immediate: true);
    } else {
      health = {for (final s in servers) s.id: const HealthResult(Reachability.paused)};
      _notify();
    }
    // Only a user-initiated AI search uses the bounded native search service
    // and CPU wake lock. Idle health sweeps remain foreground-app only.
  }
  bool get _healthCanUsePhysicalRoute => _nativeNeedsStop &&
      state == ConnectionState.connected && internetVerified &&
      engine is ReserveCandidateHost && activeServer?.protocol != 'wireguard' &&
      !_stopping;
  Future<void> _saveProtocolHealth() async {
    final networkKey = networkContext.persistedEnvironmentKey;
    if (networkContext.environmentKey.isEmpty) return;
    final entries = <String, dynamic>{};
    final recent = _protocolHealth.entries.where((entry) {
      final value = entry.value;
      return value.checkedAt != null &&
          (value.state == Reachability.reachable || value.state == Reachability.unreachable);
    }).toList()
      ..sort((a, b) => b.value.checkedAt!.compareTo(a.value.checkedAt!));
    // Keep the encrypted snapshot bounded even when a large public catalog is loaded.
    for (final entry in recent.take(256)) {
      final value = entry.value;
      entries[entry.key] = {
        'state': value.state.name,
        'milliseconds': value.milliseconds,
        'method': value.method,
        'checkedAt': value.checkedAt!.toUtc().toIso8601String(),
      };
    }
    try {
      await store.saveProtocolHealth(jsonEncode({
        'networkKey': networkKey,
        'savedAt': DateTime.now().toUtc().toIso8601String(),
        'entries': entries,
      }));
    } catch (_) { /* Health caching must never block a VPN connection. */ }
  }
  void _scheduleBackgroundPreflight({bool immediate = false}) {
    _backgroundTimer?.cancel();
    if ((!_foreground && !_desktop) || _disposed || !ready || autoSelecting || busy || _reserveBusy ||
        (_nativeNeedsStop && !_healthCanUsePhysicalRoute) || _healthStopping != null || engine is! CandidateHost) { return; }
    if (_healthPending != null) return;
    _backgroundTimer = Timer(Duration(milliseconds: immediate ? 200 : _healthQueueIdle ? 30000 : 1000),
      () => unawaited(checkServerHealth()));
  }
  Future<void> checkServerHealth() async {
    if (_disposed || !ready || busy || autoSelecting || _reserveBusy ||
        (_nativeNeedsStop && !_healthCanUsePhysicalRoute) ||
        (!_foreground && !_desktop) || engine is! CandidateHost || _healthStopping != null) { return; }
    if (_healthPending != null) { await _healthPending; return; }
    _backgroundTimer?.cancel();
    final token = ++_backgroundEpoch;
      _healthQueueIdle = false;
      final done = Completer<void>(); _healthPending = done.future;
      try {
        if (analyzingNetwork) return;
        final connected = _healthCanUsePhysicalRoute;
        final connectionEpoch = _connectionEpoch;
        final context = await _network();
        bool routeSafe(NetworkContext current) => !current.ambiguous && current.type != 'offline' &&
          (connected ? current.ownVpn && !current.hasForeignVpn : !current.vpnPresent);
        bool live() => token == _backgroundEpoch && !_disposed && !autoSelecting && !busy && !_stopping && connectionEpoch == _connectionEpoch &&
          (connected ? _healthCanUsePhysicalRoute : !_nativeNeedsStop) && (_foreground || _desktop);
        if (!live()) return;
        if (!routeSafe(context)) {
          _healthQueueIdle = true;
          _protocolHealth.clear(); _backgroundHealth.clear(); health.clear();
          backgroundStatus = 'Проверка серверов: ожидание прямого маршрута без VPN'; return;
        }
        if (_healthContext?.sameConnection(context) != true) {
          _protocolHealth.clear(); _backgroundHealth.clear(); health.clear();
        }
        _healthContext = context;
        networkContext = context;
        _healthCatalog ??= (await _quickCatalogLoader()).servers;
        if (!live()) return;
        final unique = <String,VpnServer>{};
        for (final server in [..._imports,..._healthCatalog!]) {
          unique.putIfAbsent(ConnectionStrategy.profileKey(server),()=>server);
        }
        // Rehydrate aliases from the encrypted cache so the first quick search
        // after an app restart can reuse still-fresh HTTPS observations.
        for (final server in unique.values) {
          final cached = _protocolHealth[ConnectionStrategy.profileKey(server)];
          if (cached != null && !ProtocolHealthPolicy.needsProbe(cached, DateTime.now())) {
            health[server.id] = cached;
            _backgroundHealth[server.id] = cached;
          }
        }
        _backgroundMeasuredAt = DateTime.now();
        _backgroundContext = context;
        final now = DateTime.now();
        final candidates = <VpnServer>[];
        for (final entry in unique.entries) {
          final server = entry.value;
          if (server.protocol == 'wireguard') {
            // No fake UDP ping: retain only a recent real HTTPS/TUN proof from
            // connecting this precise profile on the current physical network.
            if (_protocolHealth[entry.key]?.protocolVerified != true) {
              _protocolHealth[entry.key] = const HealthResult(Reachability.notMeasured,null,'WireGuard: требуется проверка туннеля');
            }
            continue;
          }
          final previous = _protocolHealth[entry.key];
          if (ProtocolHealthPolicy.needsProbe(previous, now)) candidates.add(server);
        }
        backgroundTotal = unique.values.where((s)=>s.protocol!='wireguard').length;
        backgroundChecked = backgroundTotal - candidates.length;
        if (candidates.isEmpty) {
          _healthQueueIdle = true;
          backgroundStatus = 'HTTPS через сервер: проверено $backgroundChecked/$backgroundTotal · обновление через 15 минут';
          return;
        }
        candidates.sort((a,b) {
          final at = _protocolHealth[ConnectionStrategy.profileKey(a)]?.checkedAt;
          final bt = _protocolHealth[ConnectionStrategy.profileKey(b)]?.checkedAt;
          if (at == null) return bt == null ? 0 : -1;
          if (bt == null) return 1;
          return at.compareTo(bt);
        });
        final batch = candidates.take(context.metered == false ? 12 : 6).toList();
        backgroundStatus = 'HTTPS через сервер: $backgroundChecked/$backgroundTotal · проверка ${batch.length}'; _notify();
        final host = connected ? ReserveHostAdapter(engine as ReserveCandidateHost) : engine as CandidateHost;
        final lab = _healthLabFactory?.call(host) ?? CandidateLab(host); _healthLab = lab;
        final publications = <Future<void>>[];
        Future<NetworkContext>? pendingRoute;
        Future<NetworkContext> readRoute() {
          // Simultaneous responses share one OS lookup (especially important
          // for Windows, where each lookup otherwise starts PowerShell).
          return pendingRoute ??= _network().whenComplete(() { pendingRoute = null; });
        }
        Future<void> publish(CandidateResult result) async {
          try {
            final current = await readRoute();
            if (!live() || !routeSafe(current) || !context.sameConnection(current)) return;
            final success = result.error == null && result.latencyMs != null;
            _protocolHealth[ConnectionStrategy.profileKey(result.server)] =
              HealthResult(success ? Reachability.reachable : Reachability.unreachable,
                result.latencyMs, success ? 'HTTPS через сервер' : result.error ?? 'HTTPS не подтверждён', DateTime.now());
            _notify();
          } catch (_) { /* Final route check controls the completed batch. */ }
        }
        final results = await lab.run(batch,deep:false,metered:context.metered != false,healthOnly:true,
          policy:const SelectionPolicy(fastCandidates:12,fastSeconds:30),
          onResult:(result) { publications.add(publish(result)); },
          routeValid:() async {
            if (!live()) return false;
            final current = await readRoute();
            return live() && routeSafe(current) && context.sameConnection(current);
          },status:(_) {});
        await Future.wait(publications);
        if (!live()) return;
        final current = await readRoute();
        if (!live()) return;
        if (!routeSafe(current) || !context.sameConnection(current)) {
          _protocolHealth.clear(); _backgroundHealth.clear(); health.clear(); return;
        }
        for (final server in batch) {
          final matches = results.where((result)=>result.server.id==server.id);
          final result = matches.isEmpty ? null : matches.first;
          final success = result != null && result.error == null && result.latencyMs != null;
          // A skipped candidate is not a failed server. Retain a short retry
          // cooldown, instead of falsely marking it unreachable for 15 minutes.
          final value = result == null
              ? HealthResult(Reachability.notMeasured, null, 'Проверка не завершена', DateTime.now())
              : HealthResult(success ? Reachability.reachable : Reachability.unreachable,
                  result.latencyMs, success ? 'HTTPS через сервер' : result.error ?? 'HTTPS не подтверждён',
                  DateTime.now());
          _protocolHealth[ConnectionStrategy.profileKey(server)] = value;
          // Publish aliases for imported copies as well as catalog profiles.
          for (final item in [..._imports,..._healthCatalog!].where((s)=>ConnectionStrategy.profileKey(s)==ConnectionStrategy.profileKey(server))) {
            health[item.id] = value; _backgroundHealth[item.id] = value;
          }
        }
        _backgroundContext = context; _backgroundMeasuredAt = DateTime.now();
        unawaited(_saveProtocolHealth());
        backgroundChecked += batch.length;
        backgroundStatus = 'HTTPS через сервер: $backgroundChecked/$backgroundTotal · подтверждено ${_protocolHealth.values.where((v)=>v.protocolVerified).length}';
      } catch (_) {
        if (token == _backgroundEpoch) {
          _healthQueueIdle = true;
          backgroundStatus = 'Проверка серверов отложена: движок или маршрут недоступен';
        }
      } finally {
        _healthLab = null; _healthPending = null; done.complete();
        if (!_disposed) { _notify(); if (token == _backgroundEpoch) _scheduleBackgroundPreflight(); }
      }
  }
  void _scheduleProbe({bool immediate = false}) {
    if (engine is CandidateHost) { _scheduleBackgroundPreflight(immediate: immediate); return; }
    _poll?.cancel();
    if (!_foreground || _disposed || autoSelecting) return;
    _poll = Timer(Duration(milliseconds: immediate ? 0 : 30000 + Random().nextInt(3000)), () async {
      final epoch = _probeEpoch;
      final results = await monitor.sample(servers, onResult: (id, result) {
        if (!_disposed && epoch == _probeEpoch && _foreground) {
          final previous = health[id];
          health[id] = result;
          if (previous?.protocolVerified != result.protocolVerified ||
              (result.protocolVerified && previous?.milliseconds != result.milliseconds)) {
            _invalidateServerList();
          }
          _notify();
        }
      });
      if (_disposed) return;
      if (epoch == _probeEpoch && _foreground) {
        var sortChanged = false;
        for (final entry in results.entries) {
          final previous = health[entry.key], next = entry.value;
          if (previous?.protocolVerified != next.protocolVerified ||
              (next.protocolVerified && previous?.milliseconds != next.milliseconds)) {
            sortChanged = true; break;
          }
        }
        health = {...health, ...results};
        if (sortChanged) _invalidateServerList();
        _notify();
      }
      if (epoch == _probeEpoch) _scheduleProbe();
    });
  }
  Future<void> importProfile(String text, String name, String region, {bool updateFilter = true}) async {
    final parsed = ProfilePolicy.parse(text);
    final id = 'local-${crypto.sha256.convert(utf8.encode(parsed.text)).toString().substring(0, 24)}';
    final server = VpnServer(id: id, name: name, country: region.isEmpty ? 'Мои профили' : region,
      countryCode: '--', host: parsed.host, port: parsed.port, transport: parsed.transport,
      profile: parsed.text, source: 'Импорт', protocol: parsed.protocol);
    final updated = [..._imports.where((s) => s.id != id), server];
    await store.save(updated);
    _imports = updated; selectedId = id; country = null; _invalidateServerList();
    if (updateFilter) protocolFilter = parsed.protocol;
    message = '${parsed.protocol} профиль импортирован'; _scheduleProbe(immediate: true); _notify();
  }
  Future<void> removeSelected() async {
    final server = selected;
    if (autoSelecting || server == null || server.source != 'Импорт' || activeServer?.id == server.id) return;
    final updated = _imports.where((s) => s.id != server.id).toList();
    await store.save(updated); await store.removeCredentials(server.id);
    _imports = updated; selectedId = servers.isEmpty ? null : servers.first.id; _invalidateServerList(); _notify();
  }
  Future<void> connect(Credentials? credentials, {bool automatic=false}) async {
    if (!automatic) _cancelReserve();
    final server = selected;
    if (!ready || busy || _stopping || _quickDraining || _nativeNeedsStop || server == null) return;
    if (!automatic && await _externalVpnBlocksConnection()) return;
    if (_disposed || busy || _nativeNeedsStop) return;
    final selectionEpoch = _autoEpoch;
    final selectedAutomatically = autoSelecting;
    _backgroundTimer?.cancel(); _backgroundEpoch++; _backgroundMonitor.cancel();
    backgroundStatus = null; busy = true; message = null; _localNetworkFailure = false; _notify();
    try {
      await _prepareQuickConnection(_stopHealthChecks());
      if(!autoSelecting && engine is CandidateHost) {
        final context=await _network();networkContext=context;
        _selectionTarget=baseline?.fresh(context,DateTime.now())==true?baseline!.target:null;
      }
      _networkAnalyzer.cancel(); _cancelAccess();
      final pendingAnalysis = _analysisPending;
      if (pendingAnalysis != null) await _prepareQuickConnection(pendingAnalysis);
      final pendingLab = _candidateLab;
      if (pendingLab != null) await _prepareQuickConnection(pendingLab.cancel());
      await _prepareQuickConnection(_baselineMonitor.pause(true));
      final parsed = ProfilePolicy.parse(server.profile);
      final auth = credentials ?? await store.credentials(server.id);
      if (parsed.needsAuth && auth == null) throw StateError('Укажите логин и пароль профиля');
      if (credentials != null) await store.saveCredentials(server.id, credentials);
      if (_disposed || _stopping || (selectedAutomatically && selectionEpoch != _autoEpoch)) return;
      sessionClock.stopped();
      _nativeNeedsStop = true; activeServer = server;
      state = ConnectionState.connecting;
      connectionVerified = false; internetVerified = false; measuredBytesPerSecond = null;
      traffic.reset(); connectionStage = 'Запуск VPN';
      _connectionEpoch++;
      _idlePolicy.reset();
      _connectTimeout?.cancel();
      _connectTimeout = Timer(Duration(seconds: autoSelecting ? (activeServer?.protocol == 'wireguard' ? 20 : 60) : (activeServer?.protocol == 'wireguard' ? 50 : 100)), () {
        if (state == ConnectionState.connecting) {
          unawaited(_fail('Таймаут: ${connectionStage ?? 'нет ответа'}. Попробуйте другой сервер или транспорт.'));
        }
      });
      _notify();
      // A native start call cannot hold the entire UI indefinitely.
      await engine.connect(server, auth).timeout(
        _quickAutoSearch && automatic ? const Duration(seconds: 10)
            : Duration(seconds: automatic ? 70 : 100));
    } catch (error) {
      if (selectedAutomatically && selectionEpoch != _autoEpoch) return;
      _localNetworkFailure = error is PlatformException && error.code == 'BASE_NETWORK';
      await _fail(error is StateError ? error.message.toString()
        : error is PlatformException ? (error.message ?? 'Не удалось запустить VPN')
        : 'Не удалось запустить VPN');
    } finally {
      busy = false;
      final failure = _pendingFailure;
      _pendingFailure = null;
      if (failure != null && (!selectedAutomatically || selectionEpoch == _autoEpoch)) await _fail(failure);
      _scheduleBackgroundPreflight(); _notify();
    }
  }
  void _onEvent(EngineEvent event) {
    if (_disposed || _stopping) return;
    // A delayed native CONNECTED event from an attempt cancelled by the user
    // must not resurrect a VPN that the view model already stopped.
    if ((event.state == ConnectionState.connected ||
        event.state == ConnectionState.connecting) &&
        !_nativeNeedsStop && activeServer == null) { return; }
    switch (event.state) {
      case ConnectionState.connected:
        _connectTimeout?.cancel(); _connectTimeout = null;
        _nativeConnected = true;
        _nativeNeedsStop = true;
        if (engine is DesktopCapabilities || activeServer?.protocol == 'vless' || activeServer?.protocol == 'shadowsocks') {
          internetVerified = event.httpsVerified || event.quality || (event.bytesPerSecond ?? 0) > 0;
          connectionVerified = _requiresSpeed ? (event.bytesPerSecond ?? 0) >= targetBytesPerSecond : event.quality;
          measuredBytesPerSecond = event.bytesPerSecond;
          state = ConnectionState.connected; message = event.message ?? 'Xray: ответ через сервер получен';
          if (internetVerified && event.latencyMs != null &&
              event.latencyMs! >= 0) { _rememberVerifiedHealth(event.latencyMs!); }
          if (!autoSelecting && internetVerified) { _learnManualConnection(); }
          if (engine is TrafficGateHost && (engine as TrafficGateHost).trafficGateActive) {
            _idlePolicy.armTrafficGate(_reserveNow());
          }
          _scheduleTraffic(); _scheduleBackgroundPreflight();
          if (reserveEnabled) _syncSmartIdleKeepAlive(true);
          _notify();
          // Windows already measured HTTPS through this VPN before emitting
          // connected. Reuse that proof; never run an expensive second probe.
          if (engine is DesktopCapabilities && event.latencyMs != null &&
              event.latencyMs! >= 0) {
            _rememberWireGuardHealth(event.latencyMs!);
          }
        } else if (!_verifying && state != ConnectionState.connected) { unawaited(_verifyInternet()); }
      case ConnectionState.connecting:
        connectionVerified = false; internetVerified = false; measuredBytesPerSecond = null;
        _nativeConnected = false;
        connectionStage = event.message ?? connectionStage;
        message = connectionStage; traffic.reset(); _trafficTimer?.cancel();
        _nativeNeedsStop = true;
        if (state == ConnectionState.connected || _verifying) {
          _connectionEpoch++;
        }
        state = ConnectionState.connecting;
        _connectTimeout ??= Timer(Duration(seconds: autoSelecting ? (activeServer?.protocol == 'wireguard' ? 20 : 60) : (activeServer?.protocol == 'wireguard' ? 50 : 100)), () { unawaited(_fail('Таймаут VPN')); });
        _notify();
      case ConnectionState.disconnected:
        _nativeConnected = false;
        if (busy && _nativeNeedsStop) {
          _pendingFailure = 'Система закрыла VPN-соединение'; return;
        }
        final wasActive = _nativeNeedsStop;
        if (wasActive) {
          unawaited(_fail('Система закрыла VPN-соединение'));
          return;
        }
        _nativeNeedsStop = false; activeServer = null;
        _connectionEpoch++; _connectTimeout?.cancel(); _connectTimeout = null;
        state = ConnectionState.disconnected; _clearConfirmation();
        _syncSmartIdleKeepAlive(false);
        _notify();
      case ConnectionState.error:
        unawaited(_fail(event.message ?? 'Ошибка VPN'));
    }
  }

  Future<Map<String, dynamic>?> _probeTunnel() => engine is DesktopCapabilities
    ? (engine as DesktopCapabilities).probeTunnel().timeout(const Duration(seconds: 35))
    : const MethodChannel('quietvpn/xray-state').invokeMapMethod<String, dynamic>('tunnelProbe').timeout(const Duration(seconds: 30));

  void _rememberVerifiedHealth(int delayMs) {
    final server = activeServer;
    if (server == null || delayMs < 0 || !_nativeNeedsStop) return;
    // Only actual HTTPS through the system VPN is a confirmed latency.
    final proof = HealthResult(Reachability.reachable, delayMs, 'HTTPS через VPN', DateTime.now());
    _protocolHealth[ConnectionStrategy.profileKey(server)] = proof;
    health[server.id] = proof; _invalidateServerList();
    if (_healthContext == null && !networkContext.vpnPresent &&
        !networkContext.ambiguous && networkContext.type != 'offline') {
      _healthContext = networkContext;
    }
  }

  void _rememberWireGuardHealth(int delayMs) {
    if (activeServer?.protocol == 'wireguard') { _rememberVerifiedHealth(delayMs); }
  }
  void _learnManualConnection() {
    final server = activeServer;
    if (server == null || _lastManualTrainingEpoch == _connectionEpoch ||
        networkContext.ambiguous || networkContext.type == 'offline') { return; }
    _lastManualTrainingEpoch = _connectionEpoch;
    unawaited(_remember(server, networkContext, serverHealth(server)?.milliseconds,
      'usable', speed: measuredBytesPerSecond,
      reward: measuredBytesPerSecond == null ? .65 : .75).catchError((Object _) {}));
  }

  Future<void> _verifyInternet() async {
    _verifying = true;
    final epoch = _connectionEpoch;
    try {
      final result = await _probeTunnel();
      if ((result?['delay'] as num? ?? -1) < 0) throw const HttpException('System VPN check failed');
      if (!_disposed && epoch == _connectionEpoch && _nativeNeedsStop) {
        _connectTimeout?.cancel(); _connectTimeout = null; state = ConnectionState.connected;
        measuredBytesPerSecond = (result?['bytesPerSecond'] as num?)?.toInt();
        internetVerified = true;
        if (!autoSelecting) _learnManualConnection();
        connectionVerified = _requiresSpeed ? (measuredBytesPerSecond ?? 0)>=targetBytesPerSecond : result?['quality'] == true;
        // 'delay' includes the subsequent speed transfer. Use only the
        // separate HTTPS-first-response RTT for health; do not invent a ping.
        final latencyMs = (result?['latencyMs'] as num?)?.toInt();
        if (latencyMs != null) _rememberWireGuardHealth(latencyMs);
        message = '${result?['detail'] ?? 'HTTPS-проверка пройдена'}'; _scheduleTraffic(); _notify();
      }
    } catch (_) {
      if (!_disposed && epoch == _connectionEpoch && !_stopping && _nativeConnected && _nativeNeedsStop) {
        _connectTimeout?.cancel(); _connectTimeout = null; state = ConnectionState.connected;
        message = 'Туннель подключён. Доступ в интернет не подтверждён: HTTPS-проверка не прошла.';
        _scheduleTraffic(); _notify();
      }
    } finally {
      _verifying = false;
      if (!_disposed && !_stopping && _nativeConnected && _nativeNeedsStop &&
          epoch != _connectionEpoch && state == ConnectionState.connecting) {
        unawaited(_verifyInternet());
      }
    }
  }
  void _clearConfirmation() {
    connectionVerified = false; internetVerified = false;
    measuredBytesPerSecond = null; connectionStage = null;
  }
  Future<void> _recoverReserve(CandidateResult candidate, NetworkContext network, int token) async {
    bool allowed() => !_disposed && reserveEnabled && token == _reserveEpoch && _reserveAllowed;
    if (!allowed() || _nativeNeedsStop || busy || autoSelecting) return;
    autoSelecting = true;
    _handoverPolicy.beginSwitch(_reserveNow());
    _reserve = null; _reserveTime = null; _reserveAttempt = null;
    reserveStatus = 'Соединение потеряно. Подключение резерва и повторная проверка интернета';
    _notify();
    try {
      final current = await _network();
      if (!allowed() || current.ambiguous || current.type == 'offline' || !network.sameConnection(current)) {
        reserveStatus = 'Сеть изменилась или недоступна; резерв прежней сети не подключён';
        return;
      }
      await importProfile(candidate.server.profile, candidate.server.name,
        'Резерв · ${candidate.server.source}', updateFilter: false);
      if (!allowed()) return;
      await connect(null, automatic: true);
      final deadline = DateTime.now().add(const Duration(seconds: 60));
      while (allowed() && (busy || _stopping || state == ConnectionState.connecting) && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      if (!allowed()) return;
      if (state == ConnectionState.connected && connectionVerified && network.sameConnection(await _network())) {
        reconnectAdvice = null;
        reserveStatus = 'Связь восстановлена через резерв; интернет и скорость подтверждены';
      } else {
        _handoverPolicy.failed(candidate.server.profile, _reserveNow());
        if (_nativeNeedsStop) await disconnect(automatic: true);
        reserveStatus = 'Резерв не подтвердился. Нужен новый подбор';
        reconnectAdvice = 'Восстановление не удалось. Запустите подбор другого сервера.';
      }
    } catch (_) {
      if (allowed()) {
        if (_nativeNeedsStop) await disconnect(automatic: true);
        reserveStatus = 'Восстановление не удалось; запустите новый подбор';
      }
    } finally {
      if (!allowed() && !_disposed && _nativeNeedsStop && !busy && !_stopping) {
        await disconnect(automatic: true);
      }
      autoSelecting = false;
      if (!_disposed) _notify();
    }
  }
  Future<void> _fail(String reason) async {
    if (_stopping || _disposed) return;
    if (busy) { _pendingFailure = reason; return; }
    final recovery = !autoSelecting && state == ConnectionState.connected && reserveEnabled &&
        _reserveAllowed ? _reserve : null;
    final recoveryNetwork = _reserveNetwork;
    final recoveryTime = _reserveTime;
    final recoveryToken = _reserveEpoch;
    if (!autoSelecting && state == ConnectionState.connected) {
      reconnectAdvice = 'Соединение потеряно. Переподключитесь или подберите другой сервер.';
      if (Platform.isAndroid) {
        unawaited(const MethodChannel('quietvpn/quality-notification')
            .invokeMethod<void>('reportDrop').catchError((Object _) {}));
      }
    }
    sessionClock.stopped();
    _clearConfirmation();
    traffic.reset(); _trafficTimer?.cancel();
    _stopping = true; _nativeConnected = false; _connectionEpoch++; _connectTimeout?.cancel(); _connectTimeout = null;
    try {
      if (_nativeNeedsStop) await _stopEngine();
      _nativeNeedsStop = false; activeServer = null;
      if (!autoSelecting) await _baselineMonitor.pause(false);
      message = reason;
    } catch (_) { message = '$reason Отключение не подтверждено — повторите его.'; }
    finally { _stopping = false; state = ConnectionState.error; _notify(); }
    if (recovery != null && recoveryNetwork != null && recoveryTime != null && !_nativeNeedsStop &&
        _handoverPolicy.canRecover(recovery.server.profile, recoveryTime, _reserveNow())) {
      await _reserveLab?.cancel();
      await _recoverReserve(recovery, recoveryNetwork, recoveryToken);
    }
  }
  Future<void> disconnect({bool automatic=false}) async {
    if (!automatic) _cancelReserve();
    if (_stopping || (busy && !_nativeNeedsStop)) return;
    // Explicit manual stop is allowed even while connect() is waiting on a
    // native plugin. The Android engine invalidates its in-flight start token.
    reconnectAdvice = null;
    sessionClock.stopped();
    _clearConfirmation();
    traffic.reset(); _trafficTimer?.cancel();
    busy = true; _stopping = true; _nativeConnected = false; _connectionEpoch++;
    _connectTimeout?.cancel(); _connectTimeout = null; _notify();
    try {
      if (Platform.isAndroid) {
        try { await const MethodChannel('quietvpn/quality-notification').invokeMethod<void>('stop'); } catch (_) { }
      }
      await _stopEngine(); _nativeNeedsStop = false; activeServer = null;
      if (!autoSelecting) await _baselineMonitor.pause(false);
      state = ConnectionState.disconnected; message = null;
    } catch (_) {
      state = ConnectionState.error;
      message = 'Отключение не подтверждено. Кнопка отключения доступна для повтора; при необходимости отключите VPN в настройках системы.';
    }
    finally {
      busy = false; _stopping = false; _scheduleBackgroundPreflight(immediate: true);
      if(!autoSelecting && !_nativeNeedsStop) _scheduleBaseline(immediate:true,forceAnalysis:true);
      _notify();
    }
  }
  @override void dispose() {
    _cancelReserve();
    unawaited(_stopHealthChecks());
    _networkAnalyzer.cancel(); _cancelAccess();unawaited(_candidateLab?.cancel());
    _healthTimer?.cancel();
    _baselineTimer?.cancel(); _baselineMonitor.dispose();
    _disposed = true; _labSaveTimer?.cancel(); _autoEpoch++; _autoMonitor.cancel(); _dpiProbe.cancel(); _backgroundEpoch++; _backgroundMonitor.cancel();
    _backgroundTimer?.cancel(); _trafficTimer?.cancel(); _poll?.cancel(); _connectTimeout?.cancel();
    monitor.cancel();
    unawaited(_subscription?.cancel());
    unawaited(_searchCancelSubscription?.cancel());
    unawaited(_smartIdleStopSubscription?.cancel());
    _syncSmartIdleKeepAlive(false);
    super.dispose();
  }
}

