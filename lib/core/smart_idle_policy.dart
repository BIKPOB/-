import 'traffic.dart';

/// Detects a quiet VPN tunnel from monotonic TUN byte counters.
///
/// A short rolling window tolerates small DNS/keepalive/health-check bursts.
/// Large payload bursts immediately leave IDLE. Missing or reset counters are
/// never interpreted as an idle tunnel.
class SmartIdlePolicy {
  SmartIdlePolicy({
    this.idleAfter = const Duration(seconds: 20),
    this.measurementWindow = const Duration(seconds: 5),
    this.maxPayloadBytesPerSecond = 512,
    this.maxBurstBytes = 4096,
  });

  final Duration idleAfter;
  final Duration measurementWindow;
  final double maxPayloadBytesPerSecond;
  final int maxBurstBytes;

  TrafficCounters? _previous;
  DateTime? _previousAt;
  DateTime? _windowStartedAt;
  DateTime? _idleSince;
  int _windowBytes = 0;
  bool _idle = false;

  bool get isIdle => _idle;
  DateTime? get idleSince => _idleSince;

  /// Arms the policy in IDLE after a successful candidate probe. While the
  /// traffic gate is active, the first non-zero TUN delta is user demand.
  void armTrafficGate(DateTime now) {
    _previous = null;
    _previousAt = null;
    _windowStartedAt = now;
    _windowBytes = 0;
    _idleSince = now;
    _idle = true;
  }

  bool observe(TrafficCounters? counters, DateTime now, {bool strictActivity = false}) {
    if (counters == null) {
      if (strictActivity && _idle) return true;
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
      _windowStartedAt = now;
      _windowBytes = 0;
      if (strictActivity && _idle) return true;
      _idleSince = null;
      _idle = false;
      return false;
    }

    final received = counters.received - previous.received;
    final sent = counters.sent - previous.sent;
    final delta = received + sent;
    if (strictActivity && delta > 0) {
      _windowStartedAt = now;
      _windowBytes = 0;
      _idleSince = null;
      _idle = false;
      return false;
    }
    if (delta > maxBurstBytes) {
      _windowStartedAt = now;
      _windowBytes = 0;
      _idleSince = null;
      _idle = false;
      return false;
    }

    _windowBytes += delta;
    final windowStart = _windowStartedAt ?? previousAt;
    final elapsed = now.difference(windowStart);
    if (elapsed < measurementWindow || elapsed.inMicroseconds <= 0) {
      return _idle;
    }

    final rate = _windowBytes * 1000000 / elapsed.inMicroseconds;
    if (rate <= maxPayloadBytesPerSecond) {
      _idleSince ??= windowStart;
      _idle = now.difference(_idleSince!) >= idleAfter;
    } else {
      _idleSince = null;
      _idle = false;
    }

    _windowStartedAt = now;
    _windowBytes = 0;
    return _idle;
  }

  void reset() {
    _previous = null;
    _previousAt = null;
    _windowStartedAt = null;
    _idleSince = null;
    _windowBytes = 0;
    _idle = false;
  }
}
