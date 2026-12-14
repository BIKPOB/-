import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/smart_idle_policy.dart';
import 'package:quiet_vpn/core/traffic.dart';

void main() {
  test('requires a full quiet window before reporting idle', () {
    final policy = SmartIdlePolicy();
    final start = DateTime.utc(2026, 12, 14);

    expect(policy.observe(const TrafficCounters(1000, 500), start), isFalse);
    expect(policy.observe(const TrafficCounters(1000, 500),
        start.add(const Duration(seconds: 10))), isFalse);
    expect(policy.observe(const TrafficCounters(1100, 550),
        start.add(const Duration(seconds: 21))), isTrue);
    expect(policy.isIdle, isTrue);
  });

  test('user payload immediately exits idle and starts a fresh window', () {
    final policy = SmartIdlePolicy();
    final start = DateTime.utc(2026, 12, 14);
    policy.observe(const TrafficCounters(0, 0), start);
    expect(policy.observe(const TrafficCounters(0, 0),
        start.add(const Duration(seconds: 21))), isTrue);

    expect(policy.observe(const TrafficCounters(50000, 0),
        start.add(const Duration(seconds: 22))), isFalse);
    expect(policy.isIdle, isFalse);
    expect(policy.observe(const TrafficCounters(50000, 0),
        start.add(const Duration(seconds: 41))), isFalse);
    expect(policy.observe(const TrafficCounters(50000, 0),
        start.add(const Duration(seconds: 46))), isTrue);
  });

  test('resume traffic gate stays armed through baseline and exits on first packet', () {
    final policy = SmartIdlePolicy();
    final start = DateTime.utc(2026, 12, 14);
    policy.armTrafficGate(start);
    expect(policy.isIdle, isTrue);

    expect(policy.observe(const TrafficCounters(5000, 3000),
        start.add(const Duration(seconds: 1)), strictActivity: true), isTrue,
        reason: 'the first sample establishes a baseline after the probe');
    expect(policy.observe(const TrafficCounters(5000, 3000),
        start.add(const Duration(seconds: 2)), strictActivity: true), isTrue);
    expect(policy.observe(const TrafficCounters(5001, 3000),
        start.add(const Duration(seconds: 3)), strictActivity: true), isFalse,
        reason: 'any new TUN byte means an application is trying to use the VPN');
    expect(policy.isIdle, isFalse);
  });

  test('missing counters keep an armed traffic gate closed', () {
    final policy = SmartIdlePolicy();
    policy.armTrafficGate(DateTime.utc(2026, 12, 14));
    expect(policy.observe(null, DateTime.utc(2026, 12, 14, 0, 0, 5),
        strictActivity: true), isTrue);
    expect(policy.isIdle, isTrue);
  });

  test('missing or reset counters fail closed instead of claiming idle', () {
    final policy = SmartIdlePolicy();
    final start = DateTime.utc(2026, 12, 14);
    policy.observe(const TrafficCounters(100, 100), start);
    expect(policy.observe(null, start.add(const Duration(seconds: 30))), isFalse);
    expect(policy.observe(const TrafficCounters(10, 10),
        start.add(const Duration(seconds: 31))), isFalse);
    expect(policy.observe(const TrafficCounters(5, 5),
        start.add(const Duration(seconds: 32))), isFalse);
    expect(policy.isIdle, isFalse);
  });

  test('small keepalive traffic is tolerated but payload traffic is not', () {
    final policy = SmartIdlePolicy(maxPayloadBytesPerSecond: 256);
    final start = DateTime.utc(2026, 12, 14);
    policy.observe(const TrafficCounters(0, 0), start);
    expect(policy.observe(const TrafficCounters(100, 100),
        start.add(const Duration(seconds: 10))), isFalse);
    expect(policy.observe(const TrafficCounters(200, 200),
        start.add(const Duration(seconds: 21))), isTrue);
    expect(policy.observe(const TrafficCounters(10000, 200),
        start.add(const Duration(seconds: 22))), isFalse);
  });
}
