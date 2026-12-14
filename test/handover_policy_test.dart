import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/handover_policy.dart';
void main() {
  test('hard drop uses recent reserve without waiting for degradation, bounded retries', () {
    final p = HandoverPolicy(), now = DateTime.utc(2026, 10, 20);
    expect(p.canRecover('r', now.subtract(const Duration(minutes: 9)), now), true);
    expect(p.canRecover('r', now.subtract(const Duration(minutes: 10)), now), false);
    expect(p.canRecover('r', now.add(const Duration(seconds: 1)), now), false);
    p.beginSwitch(now);
    expect(p.canRecover('r', now, now.add(const Duration(seconds: 29))), false);
    expect(p.canRecover('r', now, now.add(const Duration(seconds: 30))), true);
    p.beginSwitch(now.add(const Duration(seconds: 30)));
    expect(p.canRecover('r', now, now.add(const Duration(minutes: 1))), false);
  });
  test('isolated failures, stale reserves, small gains and cooldown cannot switch', () {
    final p=HandoverPolicy(); final start=DateTime.utc(2026,10,18);
    bool allowed(DateTime now,{int speed=1000,DateTime? measured}) => p.canSwitch(
      profile:'reserve',speed:speed,current:300,target:800,measuredAt:measured??now,now:now);
    p.observe(300,800,start);
    expect(allowed(start),false);
    p.observe(900,800,start.add(const Duration(seconds:30)));
    expect(p.degraded(start.add(const Duration(minutes:3))),false);
    for(var i=0;i<3;i++) {p.observe(300,800,start.add(Duration(minutes:i+1)));}
    var now=start.add(const Duration(minutes:3));
    expect(allowed(now),true);
    expect(allowed(now,speed:400),false);
    expect(allowed(now,measured:start),false);
    p.beginSwitch(now);
    for(var i=0;i<3;i++) {p.observe(null,800,now.add(Duration(minutes:i)));}
    expect(allowed(now.add(const Duration(minutes:2))),false);
    now=now.add(const Duration(minutes:11));
    expect(allowed(now),true);
    p.beginSwitch(now);
    for(var i=0;i<3;i++) {p.observe(100,800,now.add(Duration(minutes:i)));}
    expect(allowed(now.add(const Duration(minutes:11))),false);
    p.failed('reserve',now);
    expect(p.eligible('reserve',now.add(const Duration(minutes:29))),false);
    expect(p.eligible('reserve',now.add(const Duration(minutes:30))),true);
    p.resetEvidence(); expect(p.degraded(now.add(const Duration(hours:2))),false);
  });
  test('idle handover requires a fresh material gain and obeys cooldown', () {
    final p = HandoverPolicy();
    final now = DateTime.utc(2026, 12, 14);
    bool allowed({int speed = 600, int current = 500, DateTime? measuredAt,
        DateTime? at}) => p.canSwitchIdle(
      profile: 'idle-candidate',
      speed: speed,
      current: current,
      target: 400,
      measuredAt: measuredAt ?? at ?? now,
      now: at ?? now,
    );

    expect(allowed(speed: 550), isFalse, reason: '10% is not a material gain');
    expect(allowed(speed: 600), isTrue);
    expect(allowed(measuredAt: now.subtract(const Duration(minutes: 2))), isFalse);
    expect(allowed(speed: 499, current: 0), isFalse,
        reason: 'unknown current speed needs a 25% margin over target');
    expect(allowed(speed: 501, current: 0), isTrue);

    p.beginSwitch(now);
    expect(allowed(at: now.add(const Duration(minutes: 9))), isFalse);
    expect(allowed(at: now.add(const Duration(minutes: 10))), isTrue);
    p.beginSwitch(now.add(const Duration(minutes: 10)));
    expect(allowed(at: now.add(const Duration(minutes: 20))), isFalse,
        reason: 'maximum two handovers per hour');
    p.failed('idle-candidate', now.add(const Duration(minutes: 20)));
    expect(p.eligible('idle-candidate', now.add(const Duration(minutes: 49))), isFalse);
  });

  test('failed traffic reservations cannot exceed the hourly payload cap', () {
    final p=HandoverPolicy(),now=DateTime.utc(2026,10,18);
    expect(p.reserveBytes(24*1048576,true,now),true);
    expect(p.reserveBytes(1,true,now),false);
    expect(p.reserveBytes(1,true,now.add(const Duration(hours:1))),true);
  });
}
