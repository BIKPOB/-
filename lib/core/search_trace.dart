/// Funnel trace of one search round: how many candidates entered and left each
/// stage, and how long the stage took. Local diagnostics only; nothing is sent.
class TraceStage {
  const TraceStage(this.name, this.input, this.output, this.elapsed);
  final String name;
  final int input, output;
  final Duration elapsed;
  String get line => '$name: $input → $output · ${elapsed.inMilliseconds} мс';
}

class SearchTrace {
  final _stages = <TraceStage>[];
  List<TraceStage> get stages => List.unmodifiable(_stages);
  void clear() => _stages.clear();
  void add(String name, {required int input, required int output, required Duration elapsed}) {
    _stages.add(TraceStage(name, input, output, elapsed));
    if (_stages.length > 32) _stages.removeAt(0);
  }
  /// Runs [body], records its duration, and returns its result.
  Future<T> measure<T>(String name, int input, Future<T> Function() body,
      {required int Function(T result) output}) async {
    final clock = Stopwatch()..start();
    final result = await body();
    add(name, input: input, output: output(result), elapsed: clock.elapsed);
    return result;
  }
  String get summary => _stages.isEmpty ? 'нет данных' : _stages.map((s) => s.line).join(' | ');
}
