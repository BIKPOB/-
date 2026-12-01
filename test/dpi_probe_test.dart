import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/dpi_probe.dart';
import 'package:quiet_vpn/core/network_context.dart';

const wifi = NetworkContext(type: 'wifi', session: 's1', historyKey: 'router-a');
const passed = SniOutcome.passed, reset = SniOutcome.reset;

void main() {
  test('all test names passing means no SNI filtering was detected', () {
    expect(DpiProbe.classify(passed, passed, [passed, passed, passed]), DpiVerdict.notDetected);
  });
  test('half or more of the test names failing means filtering', () {
    expect(DpiProbe.classify(passed, passed, [reset, SniOutcome.timeout, passed, passed]), DpiVerdict.detected);
    expect(DpiProbe.classify(passed, passed, [reset, reset, reset, passed]), DpiVerdict.detected);
  });
  test('a minority of failures is reported as partial', () {
    expect(DpiProbe.classify(passed, passed, [reset, passed, passed, passed]), DpiVerdict.partial);
  });
  test('a failed control or neutral name makes the probe uninformative', () {
    expect(DpiProbe.classify(reset, passed, [reset, reset]), DpiVerdict.unknown);
    expect(DpiProbe.classify(passed, reset, [reset, reset]), DpiVerdict.unknown);
  });
  test('failed TCP connects are not evidence about SNI', () {
    expect(DpiProbe.classify(passed, passed, [SniOutcome.unreachable, SniOutcome.unreachable]), DpiVerdict.unknown);
    expect(DpiProbe.classify(passed, passed, [SniOutcome.unreachable, passed, passed]), DpiVerdict.notDetected);
  });
  test('run sends control, neutral and test names through one attempt function', () async {
    final seen = <String>[];
    final probe = DpiProbe(attempt: (sni, timeout) async {
      seen.add(sni);
      return sni == 'discord.com' ? reset : passed;
    });
    final snapshot = await probe.run(wifi, tests: const ['discord.com', 'www.youtube.com', 'x.com']);
    expect(seen.toSet(), {DpiProbe.controlName, DpiProbe.neutralName, 'discord.com', 'www.youtube.com', 'x.com'});
    expect(snapshot.verdict, DpiVerdict.partial);
    expect(snapshot.key, wifi.environmentKey);
  });
  test('run refuses to measure while a VPN is present', () async {
    final probe = DpiProbe(attempt: (_, __) async => passed);
    expect(() => probe.run(const NetworkContext(type: 'wifi', session: 's', vpnPresent: true)), throwsStateError);
  });
  test('a cancelled run is rejected', () async {
    late DpiProbe probe;
    probe = DpiProbe(attempt: (_, __) async { probe.cancel(); return passed; });
    expect(() => probe.run(wifi), throwsStateError);
  });
  test('snapshot survives JSON and is tied to the exact network key', () async {
    final probe = DpiProbe(attempt: (_, __) async => passed);
    final snapshot = await probe.run(wifi);
    final restored = DpiSnapshot.fromJson(snapshot.toJson());
    expect(restored.verdict, snapshot.verdict);
    expect(restored.outcomes, snapshot.outcomes);
    expect(restored.fresh(wifi, DateTime.now()), isTrue);
    expect(restored.fresh(const NetworkContext(type: 'wifi', session: 's1', historyKey: 'router-b'), DateTime.now()), isFalse);
    expect(restored.fresh(wifi, DateTime.now().add(const Duration(hours: 7))), isFalse);
  });
  test('two routers with different keys do not share a verdict', () {
    expect(const NetworkContext(type: 'wifi', historyKey: 'a').environmentKey,
        isNot(const NetworkContext(type: 'wifi', historyKey: 'b').environmentKey));
  });
}
