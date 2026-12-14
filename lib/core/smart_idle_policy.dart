import 'traffic.dart';

/// Detects a genuinely quiet VPN tunnel from monotonic TUN byte counters.
///
/// Small protocol keepalives and acknowledgements are tolerated. Missing or
/// resetting counters are never interpreted as an idle tunnel.
class SmartIdlePolicy {
  SmartIdlePolicy({
    this.idleAfter = const Duration(seconds: 20),
    this.maxPayloadBytesPerSecond = 256,
  });

  final Duration idleAfter;
  final double maxPayloadBytesPerSecond;

  TrafficCounters? _previous;
  DateTime? _previousAt;
  DateTime? _idleSince;
  bool _idle = false;

  bool get isIdle => _idle;
  DateTime? get idleSince => _idleSince;

  bool observe(TrafficCounters? counters, DateTime now) {
    if (counters == null) {
      reset();
      return false;
    }

    final previous = _previous;
    final previousAt = _previousAt;
    _previous = counters;
    _previousAt = now;

    if (previous == null || previousAt == null ||
        counters.received < previous.received ||
        counters.sent < previous.sent) {
      _idleSince = null;
      _idle = false;
      return false;
    }

    final elapsedMicros = now.difference(previousAt).inMicroseconds;
    if (elapsedMicros <= 0) return _idle;

    final received = counters.received - previous.received;
    final sent = counters.sent - previous.sent;
    final rate = (received + sent) * 1000000 / elapsedMicros;

    if (rate <= maxPayloadBytesPerSecond) {
      _idleSince ??= previousAt;
      _idle = now.difference(_idleSince!) >= idleAfter;
    } else {
      _idleSince = null;
      _idle = false;
    }
    return _idle;
  }

  void reset() {
    _previous = null;
    _previousAt = null;
    _idleSince = null;
    _idle = false;
  }
}
