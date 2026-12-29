import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import '../platform/candidate_host.dart';
import 'models.dart';
import 'speed_policy.dart';
import 'network_analysis.dart';
import 'proxy_profile.dart';
import 'resolve_cache.dart';
import 'selection_policy.dart';

class CandidateResult {
  const CandidateResult(this.server, this.latencyMs, this.speeds, this.error, {this.terminalFailure = false});
  /// Only malformed profiles are terminal. Resolver failures are inconclusive:
  /// the native tunnel engine may resolve the hostname through another path.
  /// HTTPS failures are also inconclusive and remain fallback candidates.
  final bool terminalFailure;
  final VpnServer server;
  final int? latencyMs;
  final List<int> speeds;
  final String? error;
  bool get usable => error == null && speeds.length >= 2 && speeds.every((s)=>s>0);
  int get speed => speeds.isEmpty ? 0 : speeds.reduce(min);
  double get consistency => speeds.isEmpty ? 0 : speed/max(1,speeds.reduce(max));
  String get report => '${server.protocol} · ${server.source} · '
    '${usable ? "HTTPS подтверждён · минимум ${(speed*8/1000000).toStringAsFixed(1)} Мбит/с · ${speeds.length} замера · стабильность ${(consistency*100).round()}%" : error ?? (latencyMs != null ? "HTTPS подтверждён · скорость не измерена" : "не проверен")}';
}

class CandidateConfig {
  static Map<String,dynamic> build(List<({String profile,String endpoint,int port})> entries) {
    if(entries.isEmpty || entries.length>12 || entries.map((e)=>e.port).toSet().length!=entries.length) throw const FormatException('Некорректная группа проверки');
    return {
      'log':{'loglevel':'none'},
      'inbounds':[for(var i=0;i<entries.length;i++) {'tag':'lab-$i','listen':'127.0.0.1',
        'port':entries[i].port,'protocol':'http','settings':<String,dynamic>{}}],
      'outbounds':[
        for(var i=0;i<entries.length;i++) _outbound(entries[i].profile,entries[i].endpoint,'candidate-$i'),
        {'tag':'block','protocol':'blackhole','settings':<String,dynamic>{}},
      ],
      'routing':{'domainStrategy':'AsIs','rules':[
        for(var i=0;i<entries.length;i++) {'type':'field','inboundTag':['lab-$i'],'outboundTag':'candidate-$i'},
      ]},
    };
  }
  static Map<String,dynamic> _outbound(String profile,String endpoint,String tag) {
    final parsed=ProxyProfile.parse(profile);
    final out=jsonDecode(jsonEncode(parsed.outbound)) as Map<String,dynamic>;
    out['tag']=tag;
    final entries=out['settings'][parsed.protocol=='vless'?'vnext':'servers'] as List;
    entries.first['address']=endpoint;
    return out;
  }
}

/// Why both HTTPS controls failed for one candidate.
class _RaceFailure implements Exception {
  _RaceFailure(this.kinds);
  final List<String> kinds;
  @override String toString() => 'HTTPS controls failed: ${kinds.join('/')}';
}
String _kind(Object error) => error is _RaceFailure ? error.kinds.join('/') : '${error.runtimeType}';

/// Handshakes (a few bytes each) run for a whole group at once through one core;
/// Thirty-two per group, sixteen on metered networks. Speed transfers stay
/// strictly sequential, so a server is never graded against traffic from others.
class CandidateLab {
  CandidateLab(this.host, {NetworkAnalyzer? probe, this.recovery = false, this.resolveCache, this.resolveScope = ''}) : _probe=probe??NetworkAnalyzer();
  static const handshakeGroup = 32, meteredHandshakeGroup = 16;
  /// After the first candidate passes in first-wins mode, others get this long to
  /// answer too, so the tunnel queue starts with a few verified servers, not one.
  static const firstWinsGrace = Duration(milliseconds:1200);
  final bool recovery;
  /// Optional: reuse recent resolutions of the same host on the same network.
  final ResolveCache? resolveCache;
  final String resolveScope;
  final CandidateHost host;
  final NetworkAnalyzer _probe;
  int _epoch=0;
  Future<void>? _pending;
  /// Quick mode checks a small, diverse HTTPS control set in parallel. This
  /// helps distinguish a dead proxy from a network that permits only a subset
  /// of destinations. It is a compatibility probe, not a way to tunnel through
  /// an allowlist: the VPN endpoint itself must still be reachable.
  static const quickControlUrls = <String>[
    'https://www.gstatic.com/generate_204',
    'https://cp.cloudflare.com/generate_204',
    'https://www.google.com/generate_204',
    'https://www.apple.com/library/test/success.html',
  ];

  Future<int> _raceHttps(int port, Duration timeout, {bool expanded = false}) async {
    final result=Completer<int>();
    final kinds=<String>[];
    final addresses = expanded
        ? quickControlUrls
        : quickControlUrls.take(2);
    for (final address in addresses) {
      unawaited(() async {
        try {
          final latency=await _probe.https(Uri.parse(address),proxyPort:port,timeout:timeout);
          if (!result.isCompleted) result.complete(latency);
        } catch (e) {
          kinds.add('${e.runtimeType}');
          // The expanded race has four independent controls. Do not declare
          // failure after only the first two: later destinations may be reachable.
          if (kinds.length == addresses.length && !result.isCompleted) {
            result.completeError(_RaceFailure(kinds));
          }
        }
      }());
    }
    return result.future.timeout(timeout);
  }
  /// Background health sweeps keep the old cheap behaviour (second control only after
  /// the first fails) so metered networks do not pay for two handshakes per server.
  Future<int> _sequentialHttps(int port, Duration timeout) async {
    try {
      return await _probe.https(Uri.parse('https://www.gstatic.com/generate_204'),proxyPort:port,timeout:timeout);
    } catch (first) {
      try {
        return await _probe.https(Uri.parse('https://cp.cloudflare.com/generate_204'),proxyPort:port,timeout:timeout);
      } catch (second) {
        throw _RaceFailure(['${first.runtimeType}','${second.runtimeType}']);
      }
    }
  }
  Future<void> _stop() => host.stopCandidates().timeout(const Duration(seconds:5));
  Future<void> cancel() async {
    _epoch++;_probe.cancel();
    await _stop();
    final pending=_pending;
    if(pending!=null) await pending;
  }
  Future<List<CandidateResult>> run(List<VpnServer> candidates,{required bool deep,
      required bool metered, bool healthOnly=false, int target=131072, NetworkAnalysis? analysis, Map<String, int> latencyHints=const {}, SelectionPolicy policy=const SelectionPolicy(), required Future<bool> Function() routeValid,
      required void Function(String) status, void Function(CandidateResult)? onResult,
      Future<void> Function(List<VpnServer>)? onAttempt, bool firstWins=false}) async {
    final token=++_epoch;
    final done=Completer<void>();_pending=done.future;
    final results=<CandidateResult>[];
    void record(CandidateResult result) {results.add(result);onResult?.call(result);}
    var phase='Подготовка прокси';
    void update(String value) {phase=value;status(value);}
    Future<bool> validRoute() => routeValid().timeout(const Duration(seconds:5));
    final clock=Stopwatch()..start();
    // First-wins is a quick-search mode: HTTPS through the candidate proxy is the
    // only test. The first server that passes ends the search, no speed ranking.
    final fastFirst=firstWins && !deep && !healthOnly && !recovery;
    final budget=Duration(seconds:deep?policy.deepSeconds:policy.fastSeconds);
    final timer=Timer(budget,(){_epoch++;_probe.cancel();unawaited(_stop().catchError((Object _) {}));});
    final progressTimer=Timer.periodic(const Duration(seconds:1),(_) {
      if(token==_epoch) status('$phase · время ${clock.elapsed.inSeconds} из ${budget.inSeconds} с · ответов: ${results.length}');
    });
    var checkingRoute=false;
    final routeTimer=Timer.periodic(Duration(milliseconds:healthOnly?3000:500),(_) async {
      if(checkingRoute || token!=_epoch) return;
      checkingRoute=true;
      try {
        final valid=await validRoute();
        if(token==_epoch && !valid) {_epoch++;_probe.cancel();await _stop();}
      } catch(_) {if(token==_epoch) {_epoch++;_probe.cancel();}}
      finally {checkingRoute=false;}
    });
    bool live()=>token==_epoch && clock.elapsed<budget;
    try {
      if(!await validRoute()) throw StateError('Маршрут изменился до проверки');
      final pool=candidates.where((s)=>s.protocol!='wireguard').take(deep?policy.deepCandidates:policy.fastCandidates).toList();
      // Recovery is a latency-only health sweep: keep its first batch small,
      // so a successful batch stops the sweep without probing an oversized queue.
      final groupSize=recovery ? 6 : healthOnly ? (metered ? 6 : 12) : (metered ? meteredHandshakeGroup : handshakeGroup);
      final timeout=recovery ? const Duration(seconds:3) : analysis?.candidateTimeout??const Duration(seconds:6);
      Duration timeoutFor(VpnServer server) {
        final rtt = latencyHints[server.id] ?? 0;
        if (rtt < 500) return timeout;
        return Duration(milliseconds: max(timeout.inMilliseconds, min(12000, timeout.inMilliseconds + rtt * 3)));
      }
      final rounds=deep || analysis?.extraSpeedSample==true?3:2;
      var speedTests=0, qualified=0;
      final maxSpeedTests=deep?12:6;
      final size=metered?1048576:4194304;
      // Preserve the previous transfer budget while allowing failed downloads
      // to yield their unused rounds to later candidates.
      var remainingSamples=(deep?6:3)*rounds;
      bool comparisonDone() => qualified >= (deep?3:2);
      // Each small group is torn down before starting the next group. Invalid
      // configuration is retried individually so one bad profile cannot veto peers.
      Future<void> group(List<VpnServer> servers) async {
        if(!live() || !await validRoute()) return;
        // CandidateConfig deliberately caps one Xray instance at twelve inbounds.
        // Split before marking progress, otherwise cancellation in the first half
        // would incorrectly rotate past candidates that never reached the core.
        if(servers.length>12) {
          final middle=servers.length~/2;
          await group(servers.sublist(0,middle));
          if(live()) await group(servers.sublist(middle));
          return;
        }
        update('Разрешение адресов: ${servers.length} кандидата');
        final entries=<({VpnServer server,String endpoint,int port})>[];
        await Future.wait(servers.map((s) async {
          try {
            ProxyProfile.parse(s.profile);
          } catch(e) {
            // An unparsable profile is rejected here, before it can cost a core start.
            if(live()) record(CandidateResult(s,null,[], 'Профиль не разобран: ${e.runtimeType}', terminalFailure:true));
            return;
          }
          try {
            final literal = InternetAddress.tryParse(s.host);
            final dnsTimeoutSeconds = fastFirst ? 2 : recovery ? 2 : 5;
            final endpoint = literal?.address ?? await (resolveCache?.resolve(resolveScope, s.host, host.resolveCandidate) ?? host.resolveCandidate(s.host))
                .timeout(Duration(seconds:dnsTimeoutSeconds));
            final reservation=await ServerSocket.bind(InternetAddress.loopbackIPv4,0);
            final port=reservation.port;await reservation.close();
            if(live()) entries.add((server:s,endpoint:endpoint,port:port));
          } catch(e) {if(live()) record(CandidateResult(s,null,[], 'Разрешение адреса: ${e.runtimeType}'));}
        }));
        if(entries.isEmpty || !live() || !await validRoute()) return;
        // DNS/profile failures never reached the candidate core and must not
        // consume search rotation or be marked as attempted. Keep the original
        // queue order despite asynchronous address resolution.
        entries.sort((a,b) => servers.indexOf(a.server).compareTo(servers.indexOf(b.server)));
        try {
          update('Запуск проверочных прокси: ${entries.length} кандидата');
          final startupRemaining = budget - clock.elapsed;
          final startupTimeout = fastFirst
              ? (startupRemaining > Duration.zero ? startupRemaining : const Duration(milliseconds:1))
              : const Duration(seconds:8);
          await host.startCandidates(jsonEncode(CandidateConfig.build([
            for(final e in entries) (profile:e.server.profile,endpoint:e.endpoint,port:e.port)]))).timeout(startupTimeout);
          if(!live()) { await _stop(); return; }
          // Mark only after the core accepted the candidate configuration. A
          // local Xray startup failure is not a server attempt and must not
          // consume this profile's rotation slot.
          await onAttempt?.call(entries.map((entry) => entry.server).toList());
          if(!live()) return;
        } catch(e) {
          await _stop();
          if(e is TimeoutException) {
            // A candidate-proxy core timeout is a local screening failure,
            // not a reason to abort the entire VPN search. Let the caller
            // continue with the original ranked tunnel queue.
            if(live()) {
              for(final server in servers) {
                record(CandidateResult(server,null,[], 'Проверочный Xray не запустился вовремя'));
              }
            }
            return;
          }
          if(servers.length>1) {
            // A native rejection can still be isolated by halving the batch.
            final middle=servers.length~/2;
            if(live()) await group(servers.sublist(0,middle));
            if(live()) await group(servers.sublist(middle));
          }
          else if(live()) {record(CandidateResult(servers.single,null,[], 'Проверочный Xray не запущен: ${e is CandidateStartException ? e.code : e.runtimeType}'));}
          return;
        }
        try {
          update(fastFirst
              ? 'Параллельная проверка HTTPS: ${entries.length} кандидата · первый рабочий побеждает'
              : 'Параллельная проверка HTTPS: ${entries.length} кандидата · отдельный проверочный прокси');
          final passing=<({VpnServer server,int port,int latency})>[];
          final firstPassed=Completer<void>();
          var accepting=true;
          final probes=Future.wait(entries.map((e) async {
            try {
              // Domain request traverses HTTP CONNECT and resolves at the proxy,
              // not via the application's direct resolver. Both independent controls
              // race: a dead server no longer waits out one timeout before the second.
              final latency = recovery || !healthOnly
                  ? await _raceHttps(e.port,timeoutFor(e.server),expanded:fastFirst)
                  : await _sequentialHttps(e.port,timeoutFor(e.server));
              if(live() && accepting) {
                if (healthOnly) { record(CandidateResult(e.server,latency,[],null)); }
                else {
                  passing.add((server:e.server,port:e.port,latency:latency));
                  if(!firstPassed.isCompleted) firstPassed.complete();
                }
              }
            } catch(first) {
              if(!live() || !accepting) return;
              record(CandidateResult(e.server,null,[], 'HTTPS через прокси: ${_kind(first)}'));
            }
          }));
          if (fastFirst) {
            // Whoever has not answered by now is unknown, not failed: no result is
            // recorded for it, so it is neither penalised nor learned from.
            await Future.any(<Future<void>>[probes, firstPassed.future.then((_) => Future<void>.delayed(firstWinsGrace))]);
            accepting=false;
            passing.sort((a,b)=>a.latency.compareTo(b.latency));
            for (final e in passing) { if (live()) record(CandidateResult(e.server,e.latency,const [],null)); }
            return;
          }
          await probes;
          if (healthOnly) {
            for (final e in passing) { if (live()) record(CandidateResult(e.server,e.latency,[],null)); }
            return;
          }
          passing.sort((a,b)=>a.latency.compareTo(b.latency));
          for(final e in passing) {
            if(!live() || !await validRoute()) return;
            if(speedTests>=maxSpeedTests || remainingSamples<rounds || comparisonDone()) break;
            speedTests++;
            update('Сравнение скорости · ${e.server.protocol} · ${e.server.source}');
            final speeds=<int>[];
            String? error;
            for(var round=0;round<rounds&&live();round++) {
              try {
                remainingSamples--;
                speeds.add(await _probe.https(Uri.https('speed.cloudflare.com','/__down',{'bytes':'$size'}),
                  proxyPort:e.port,bytes:size,maxBytes:size,timeout:const Duration(seconds:8)));
              } catch(ex) {error='Загрузка через прокси: ${ex.runtimeType}';break;}
            }
            if(live()) {
              final value=CandidateResult(e.server,e.latency,speeds,error);
              record(value);
              if(value.usable && (deep ? SpeedPolicy.deepProgressiveSamples(value.speeds,target) : value.speed>=target)) qualified++;
            }
          }
        } finally {if (recovery || fastFirst) _probe.cancel(); await _stop();}
      }
      for(var i=0;i<pool.length && live();i+=groupSize) {
        await group(pool.sublist(i,min(i+groupSize,pool.length)));
        if (((recovery || fastFirst) && results.any((r) => r.error == null && r.latencyMs != null)) ||
            speedTests>=maxSpeedTests || remainingSamples<rounds || comparisonDone()) { break; }
      }
      if(token!=_epoch && clock.elapsed<budget) return [];
      if(!await validRoute()) throw StateError('Сеть изменилась: результаты отклонены');
      results.sort((a,b) {
        final aStable=SpeedPolicy.stableSamples(a.speeds,target);
        final bStable=SpeedPolicy.stableSamples(b.speeds,target);
        return aStable==bStable ? b.speed.compareTo(a.speed) : aStable ? -1 : 1;
      });
      return results;
    } finally {
      timer.cancel();routeTimer.cancel();progressTimer.cancel();
      if(token==_epoch) _epoch++;
      _probe.cancel();
      try {await _stop();}
      finally {done.complete();if(identical(_pending,done.future)) _pending=null;}
    }
  }
}
