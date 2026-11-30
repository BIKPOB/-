import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/search_trace.dart';

void main() {
  test('records stages in order and renders a one-line summary', () {
    final trace = SearchTrace()
      ..add('Пул', input: 1000, output: 144, elapsed: const Duration(milliseconds: 12))
      ..add('TCP', input: 144, output: 40, elapsed: const Duration(milliseconds: 900));
    expect(trace.stages.map((s) => s.name), ['Пул', 'TCP']);
    expect(trace.summary, 'Пул: 1000 → 144 · 12 мс | TCP: 144 → 40 · 900 мс');
  });
  test('measure returns the result and records its output count', () async {
    final trace = SearchTrace();
    final value = await trace.measure<List<int>>('stage', 3,
        () async => [1, 2], output: (r) => r.length);
    expect(value, [1, 2]);
    expect(trace.stages.single.input, 3);
    expect(trace.stages.single.output, 2);
  });
  test('clear empties the trace and the history is bounded', () {
    final trace = SearchTrace();
    for (var i = 0; i < 40; i++) {
      trace.add('s$i', input: 1, output: 1, elapsed: Duration.zero);
    }
    expect(trace.stages.length, 32);
    trace.clear();
    expect(trace.summary, 'нет данных');
  });
}
