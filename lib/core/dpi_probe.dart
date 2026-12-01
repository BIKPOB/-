import 'dart:async';
import 'dart:io';
import 'network_context.dart';

/// Result of one TLS ClientHello with a chosen SNI sent to a fixed anycast IP.
enum SniOutcome { passed, reset, timeout, unreachable }

enum DpiVerdict { unknown, notDetected, partial, detected }

String dpiVerdictLabel(DpiVerdict value) => switch (value) {
  DpiVerdict.notDetected => 'фильтрация по SNI не обнаружена (сеть без DPI или обход на роутере, например zapret — по этому тесту не отличить)',
  DpiVerdict.partial => 'фильтрация по SNI частичная: часть проверочных имён проходит (возможен обход на роутере с неполным списком)',
  DpiVerdict.detected => 'обнаружена фильтрация по SNI: проверочные имена не проходят при рабочих контролях',
  DpiVerdict.unknown => 'проверка SNI неинформативна: контрольный адрес недоступен или не принимает чужие имена',
};

typedef SniAttempt = Future<SniOutcome> Function(String sni, Duration timeout);

class DpiSnapshot {
  DpiSnapshot(this.key, this.time, this.verdict, Map<String, SniOutcome> outcomes)
      : outcomes = Map.unmodifiable(outcomes);
  final String key;
  final DateTime time;
  final DpiVerdict verdict;
  final Map<String, SniOutcome> outcomes;
  /// A property of the physical network, so it stays valid while the VPN is up;
  /// it is only re-measured with the VPN off.
  bool fresh(NetworkContext current, DateTime now, {Duration maxAge = const Duration(hours: 6)}) =>
      !current.ambiguous && current.type != 'offline' && key == current.environmentKey &&
      !now.difference(time).isNegative && now.difference(time) < maxAge;
  String get label => dpiVerdictLabel(verdict);
  String get report => 'Проверка SNI без VPN: $label.\n'
      '${outcomes.entries.map((e) => "${e.key}: ${_outcomeLabel(e.value)}").join("; ")}\n'
      'Сравнение нескольких имён через один контрольный адрес; это не доказательство блокировки или обхода.';
  static String _outcomeLabel(SniOutcome value) => switch (value) {
    SniOutcome.passed => 'прошло',
    SniOutcome.reset => 'сброс/ошибка TLS',
    SniOutcome.timeout => 'таймаут',
    SniOutcome.unreachable => 'нет соединения',
  };
  Map<String, dynamic> toJson() => {'key': key, 'time': time.millisecondsSinceEpoch,
    'verdict': verdict.name, 'outcomes': {for (final e in outcomes.entries) e.key: e.value.name}};
  factory DpiSnapshot.fromJson(Map<String, dynamic> m) => DpiSnapshot(
    m['key'] as String, DateTime.fromMillisecondsSinceEpoch(m['time'] as int),
    DpiVerdict.values.byName(m['verdict'] as String),
    {for (final e in Map<String, dynamic>.from(m['outcomes'] as Map).entries)
      e.key: SniOutcome.values.byName(e.value as String)});
}

/// SNI-differential probe. The same IP gets the same ClientHello with different
/// server names. If the control names pass and the test names are reset or
/// silently dropped, the path filters by SNI. It cannot separate a clean network
/// from a router that already bypasses the filter, and it says nothing about
/// IP blocks, UDP/QUIC, throttling or whitelist modes.
class DpiProbe {
  DpiProbe({SniAttempt? attempt}) : _attempt = attempt;
  final SniAttempt? _attempt;
  static const target = '1.1.1.1';
  /// The name the target legitimately serves.
  static const controlName = 'one.one.one.one';
  /// A harmless foreign name: proves the target completes TLS for names it does
  /// not serve. Without it the differential would blame the network for a server policy.
  static const neutralName = 'example.org';
  /// Names commonly subject to SNI filtering. Not a claim about any operator's
  /// current list: names that are not filtered simply pass.
  static const testNames = ['discord.com', 'www.youtube.com', 'www.instagram.com', 'x.com'];
  final _sockets = <Socket>{};
  int _epoch = 0;
  void cancel() {
    _epoch++;
    for (final socket in _sockets.toList()) { socket.destroy(); }
    _sockets.clear();
  }

  static DpiVerdict classify(SniOutcome control, SniOutcome neutral, Iterable<SniOutcome> tests) {
    if (control != SniOutcome.passed || neutral != SniOutcome.passed) return DpiVerdict.unknown;
    // A failed TCP connect says nothing about SNI: leave it out of the evidence.
    final evidence = tests.where((o) => o != SniOutcome.unreachable).toList();
    if (evidence.isEmpty) return DpiVerdict.unknown;
    final failed = evidence.where((o) => o != SniOutcome.passed).length;
    if (failed == 0) return DpiVerdict.notDetected;
    return failed * 2 >= evidence.length ? DpiVerdict.detected : DpiVerdict.partial;
  }

  Future<DpiSnapshot> run(NetworkContext context,
      {Duration timeout = const Duration(seconds: 3), List<String> tests = testNames}) async {
    if (context.vpnPresent || context.ambiguous || context.type == 'offline') {
      throw StateError('Нет однозначного прямого маршрута');
    }
    final epoch = _epoch;
    final names = [controlName, neutralName, ...tests];
    final attempt = _attempt ?? _connect;
    final results = await Future.wait(names.map((name) => attempt(name, timeout)));
    if (epoch != _epoch) throw StateError('Проверка отменена');
    final outcomes = {for (var i = 0; i < names.length; i++) names[i]: results[i]};
    return DpiSnapshot(context.environmentKey, DateTime.now(),
        classify(outcomes[controlName]!, outcomes[neutralName]!, tests.map((n) => outcomes[n]!)), outcomes);
  }

  Future<SniOutcome> _connect(String sni, Duration timeout) async {
    Socket? raw;
    try {
      raw = await Socket.connect(InternetAddress(target), 443, timeout: timeout);
      _sockets.add(raw);
      // Certificates are irrelevant here: only whether the handshake completes.
      final tls = await SecureSocket.secure(raw, host: sni, onBadCertificate: (_) => true)
          .timeout(timeout);
      tls.destroy();
      return SniOutcome.passed;
    } on TimeoutException {
      return SniOutcome.timeout;
    } on TlsException {
      return SniOutcome.reset;
    } on SocketException {
      return raw == null ? SniOutcome.unreachable : SniOutcome.reset;
    } catch (_) {
      return SniOutcome.unreachable;
    } finally {
      if (raw != null) {
        _sockets.remove(raw);
        try { raw.destroy(); } catch (_) { }
      }
    }
  }
}
