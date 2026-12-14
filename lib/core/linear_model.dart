import 'dart:math';

/// Online logistic regression over hashed sparse server features. It generalises
/// confirmed outcomes across profiles sharing SNI, security, port, subnet or source.
/// Feature hashing is stable across app restarts and never stores raw profile text.
class LinearModel {
  static const buckets = 4096;
  final _weights = <int, double>{};
  final _squares = <int, double>{};

  /// Index 0 is the bias; tokens map to 1..buckets-1.
  static int index(String token) {
    var hash = 0x811C9DC5;
    for (final unit in token.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    return 1 + hash % (buckets - 1);
  }

  static double _sigmoid(double z) => 1 / (1 + exp(-z.clamp(-30.0, 30.0)));
  int get size => _weights.length;
  double weight(String token) => _weights[index(token)] ?? 0;

  double raw(Map<int, double> x) {
    var z = _weights[0] ?? 0;
    for (final entry in x.entries) {
      z += (_weights[entry.key] ?? 0) * entry.value;
    }
    return z;
  }

  double predict(Map<int, double> x) => _sigmoid(raw(x));

  /// AdaGrad updates with a small L2 penalty; target is measured quality in [0, 1].
  void train(Map<int, double> x, double target,
      {int steps = 3, double rate = .1, double l2 = 1e-4}) {
    final y = target.clamp(0.0, 1.0).toDouble();
    for (var step = 0; step < steps; step++) {
      final error = predict(x) - y;
      void update(int i, double value) {
        final gradient = error * value + l2 * (_weights[i] ?? 0);
        final squares = (_squares[i] ?? 0) + gradient * gradient;
        _squares[i] = squares;
        _weights[i] = (_weights[i] ?? 0) - rate * gradient / (sqrt(squares) + 1e-8);
      }
      update(0, 1.0);
      for (final entry in x.entries) {
        update(entry.key, entry.value);
      }
    }
  }

  Map<String, dynamic> toJson() => {
    'w': {
      for (final entry in _weights.entries)
        if (entry.value.abs() > 1e-9) {
          '${entry.key}': [entry.value, _squares[entry.key] ?? 0.0],
        }
    },
  };

  /// Returns null for malformed or oversized persisted data.
  static LinearModel? fromJson(Object? json) {
    if (json is! Map) return null;
    final rows = json['w'];
    if (rows is! Map || rows.length > buckets) return null;
    final model = LinearModel();
    for (final entry in rows.entries) {
      final index = entry.key is String ? int.tryParse(entry.key as String) : null;
      final pair = entry.value;
      if (index == null || index < 0 || index >= buckets ||
          pair is! List || pair.length != 2) { return null; }
      final weight = pair[0], squares = pair[1];
      if (weight is! num || squares is! num ||
          !weight.isFinite || !squares.isFinite || squares < 0) { return null; }
      model._weights[index] = weight.toDouble();
      model._squares[index] = squares.toDouble();
    }
    return model;
  }
}
