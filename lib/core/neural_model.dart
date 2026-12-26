import 'dart:math';

/// Compact on-device neural network for server-quality ranking.
///
/// A sparse hashed feature vector feeds a small tanh hidden layer and a sigmoid
/// quality output. Only active feature weights are stored, so the model remains
/// bounded and cheap on mobile. It is a local ranking model, not an LLM.
class NeuralModel {
  NeuralModel();

  static const buckets = 4096;
  static const hiddenUnits = 8;
  final List<Map<int, double>> _hidden = List.generate(hiddenUnits, (_) => <int, double>{});
  final List<Map<int, double>> _hiddenSquares = List.generate(hiddenUnits, (_) => <int, double>{});
  final List<double> _output = List.generate(hiddenUnits, (j) => _initialOutput(j));
  final List<double> _outputSquares = List.filled(hiddenUnits, 0);
  final List<double> _bias = List.filled(hiddenUnits, 0);
  final List<double> _biasSquares = List.filled(hiddenUnits, 0);
  double _outputBias = 0;
  double _outputBiasSquares = 0;
  /// Number of independent outcome observations used to train this model.
  /// `steps` are optimizer iterations for one observation, not extra samples.
  int trainingSamples = 0;

  static int index(String token) {
    var hash = 0x811C9DC5;
    for (final unit in token.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    return 1 + hash % (buckets - 1);
  }

  static double _initialOutput(int unit) =>
      (((unit * 37 + 11) % 17) - 8) / 250.0;

  static double _initialFeature(int feature, int unit) {
    final value = (feature * 1103515245 + (unit + 1) * 12345) & 0x7fffffff;
    return ((value % 2001) - 1000) / 25000.0;
  }

  static double _sigmoid(double value) =>
      1 / (1 + exp(-value.clamp(-30.0, 30.0)));
  static double _tanh(double value) {
    final bounded = value.clamp(-10.0, 10.0);
    final e = exp(2 * bounded);
    return (e - 1) / (e + 1);
  }

  List<double> _forward(Map<int, double> x) {
    final hidden = List<double>.filled(hiddenUnits, 0);
    for (var unit = 0; unit < hiddenUnits; unit++) {
      var sum = _bias[unit];
      for (final entry in x.entries) {
        sum += (_hidden[unit][entry.key] ??
            _initialFeature(entry.key, unit)) * entry.value;
      }
      hidden[unit] = _tanh(sum);
    }
    return hidden;
  }

  int get size => _hidden.fold<int>(0, (sum, weights) => sum + weights.length);

  double predict(Map<int, double> x) {
    final hidden = _forward(x);
    var output = _outputBias;
    for (var unit = 0; unit < hiddenUnits; unit++) {
      output += _output[unit] * hidden[unit];
    }
    return _sigmoid(output);
  }

  /// Online back-propagation with per-parameter AdaGrad and mild L2 decay.
  void train(Map<int, double> x, double target,
      {int steps = 3, double rate = .08, double l2 = 1e-4}) {
    final y = target.clamp(0.0, 1.0).toDouble();
    for (var step = 0; step < steps; step++) {
      final hidden = _forward(x);
      var raw = _outputBias;
      for (var unit = 0; unit < hiddenUnits; unit++) {
        raw += _output[unit] * hidden[unit];
      }
      final error = _sigmoid(raw) - y;

      final outputBiasGradient = error + l2 * _outputBias;
      _outputBiasSquares += outputBiasGradient * outputBiasGradient;
      _outputBias -= rate * outputBiasGradient / (sqrt(_outputBiasSquares) + 1e-8);

      for (var unit = 0; unit < hiddenUnits; unit++) {
        final outputWeight = _output[unit];
        final outputGradient = error * hidden[unit] + l2 * outputWeight;
        _outputSquares[unit] += outputGradient * outputGradient;
        _output[unit] = (outputWeight -
            rate * outputGradient / (sqrt(_outputSquares[unit]) + 1e-8))
            .clamp(-4.0, 4.0).toDouble();

        final hiddenDelta = error * outputWeight * (1 - hidden[unit] * hidden[unit]);
        final biasGradient = hiddenDelta + l2 * _bias[unit];
        _biasSquares[unit] += biasGradient * biasGradient;
        _bias[unit] -= rate * biasGradient / (sqrt(_biasSquares[unit]) + 1e-8);

        for (final entry in x.entries) {
          final oldWeight = _hidden[unit][entry.key] ??
              _initialFeature(entry.key, unit);
          final gradient = hiddenDelta * entry.value + l2 * oldWeight;
          final squares = (_hiddenSquares[unit][entry.key] ?? 0) +
              gradient * gradient;
          _hiddenSquares[unit][entry.key] = squares;
          _hidden[unit][entry.key] = (oldWeight -
              rate * gradient / (sqrt(squares) + 1e-8))
              .clamp(-4.0, 4.0).toDouble();
        }
      }
    }
    if (steps > 0) trainingSamples++;
  }

  Map<String, dynamic> toJson() => {
    'trainingSamples': trainingSamples,
    'hidden': [
      for (var unit = 0; unit < hiddenUnits; unit++)
        {
          for (final entry in _hidden[unit].entries)
            '${entry.key}': [entry.value, _hiddenSquares[unit][entry.key] ?? 0.0],
        },
    ],
    'output': [
      for (var unit = 0; unit < hiddenUnits; unit++)
        [_output[unit], _outputSquares[unit]],
    ],
    'bias': [
      for (var unit = 0; unit < hiddenUnits; unit++)
        [_bias[unit], _biasSquares[unit]],
    ],
    'outputBias': [_outputBias, _outputBiasSquares],
  };

  /// Reject malformed, non-finite, or oversized persisted weights.
  static NeuralModel? fromJson(Object? json) {
    if (json is! Map) { return null; }
    final hidden = json['hidden'], output = json['output'];
    final bias = json['bias'], outputBias = json['outputBias'];
    if (hidden is! List || hidden.length != hiddenUnits ||
        output is! List || output.length != hiddenUnits ||
        bias is! List || bias.length != hiddenUnits ||
        outputBias is! List || outputBias.length != 2) { return null; }

    final model = NeuralModel();
    final storedSamples = json['trainingSamples'];
    if (storedSamples != null && (storedSamples is! int || storedSamples < 0 || storedSamples > 1000000000)) {
      return null;
    }
    for (var unit = 0; unit < hiddenUnits; unit++) {
      final rows = hidden[unit];
      if (rows is! Map || rows.length > buckets - 1) { return null; }
      for (final entry in rows.entries) {
        final feature = entry.key is String ? int.tryParse(entry.key as String) : null;
        final pair = entry.value;
        if (feature == null || feature < 1 || feature >= buckets ||
            pair is! List || pair.length != 2 ||
            pair[0] is! num || pair[1] is! num ||
            !(pair[0] as num).isFinite || !(pair[1] as num).isFinite ||
            (pair[1] as num) < 0) { return null; }
        model._hidden[unit][feature] = (pair[0] as num).toDouble();
        model._hiddenSquares[unit][feature] = (pair[1] as num).toDouble();
      }
      final out = output[unit], b = bias[unit];
      if (out is! List || out.length != 2 || b is! List || b.length != 2) { return null; }
      if ([...out, ...b].any((v) => v is! num || !v.isFinite)) { return null; }
      if (out[1] < 0 || b[1] < 0) { return null; }
      model._output[unit] = (out[0] as num).toDouble();
      model._outputSquares[unit] = (out[1] as num).toDouble();
      model._bias[unit] = (b[0] as num).toDouble();
      model._biasSquares[unit] = (b[1] as num).toDouble();
    }
    if (outputBias.any((v) => v is! num || !v.isFinite) ||
        outputBias[1] < 0) { return null; }
    model._outputBias = (outputBias[0] as num).toDouble();
    model._outputBiasSquares = (outputBias[1] as num).toDouble();
    // Older persisted models have no count. Keep their weights, but give them
    // one conservative unit of confidence instead of treating them as mature.
    model.trainingSamples = storedSamples as int? ?? (model.size > 0 ? 1 : 0);
    return model;
  }
}
