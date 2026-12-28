import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/neural_model.dart';

void main() {
  test('feature hashing is stable and bounded', () {
    expect(NeuralModel.index('sni:example.org'),
        NeuralModel.index('sni:example.org'));
    expect(NeuralModel.index('sni:example.org'),
        inInclusiveRange(1, NeuralModel.buckets - 1));
  });

  test('online neural model separates confirmed positive and negative outcomes', () {
    final good = NeuralModel();
    final bad = NeuralModel();
    final features = {
      NeuralModel.index('sni:example.org'): .5,
      NeuralModel.index('wifi|sec:reality'): .5,
      NeuralModel.index('proto:vless'): .5,
    };
    for (var i = 0; i < 60; i++) {
      good.train(features, .95);
      bad.train(features, .05);
    }
    expect(good.predict(features), greaterThan(bad.predict(features) + .35));
    expect(good.predict(features), greaterThan(.65));
    expect(bad.predict(features), lessThan(.35));
  });

  test('training sample count tracks observations, not optimizer steps', () {
    final model = NeuralModel();
    final features = {NeuralModel.index('proto:vless'): 1.0};
    model.train(features, .9, steps: 3);
    model.train(features, .1, steps: 1);
    expect(model.trainingSamples, 2);
    final restored = NeuralModel.fromJson(model.toJson())!;
    expect(restored.trainingSamples, 2);
  });

  test('legacy weights retain their values with conservative initial confidence', () {
    final model = NeuralModel();
    final features = {NeuralModel.index('proto:vless'): 1.0};
    model.train(features, .9);
    final legacy = model.toJson()..remove('trainingSamples');
    final restored = NeuralModel.fromJson(legacy)!;
    expect(restored.trainingSamples, 1);
    expect(restored.predict(features), closeTo(model.predict(features), 1e-12));
  });

  test('weights round-trip without storing feature text', () {
    final model = NeuralModel();
    final features = {NeuralModel.index('private-sni.example'): 1.0};
    for (var i = 0; i < 12; i++) { model.train(features, .9); }
    final encoded = model.toJson();
    expect(encoded.toString(), isNot(contains('private-sni.example')));
    final restored = NeuralModel.fromJson(encoded)!;
    expect(restored.predict(features), closeTo(model.predict(features), 1e-12));
  });

  test('malformed and oversized model state is rejected', () {
    expect(NeuralModel.fromJson(null), isNull);
    expect(NeuralModel.fromJson({
      'hidden': List.generate(NeuralModel.hiddenUnits, (_) => {'4096': [1, 1]}),
      'output': List.generate(NeuralModel.hiddenUnits, (_) => [1, 1]),
      'bias': List.generate(NeuralModel.hiddenUnits, (_) => [0, 0]),
      'outputBias': [0, 0],
    }), isNull);
    expect(NeuralModel.fromJson({
      'hidden': List.generate(NeuralModel.hiddenUnits, (_) => {'2': ['bad', 0]}),
      'output': List.generate(NeuralModel.hiddenUnits, (_) => [1, 1]),
      'bias': List.generate(NeuralModel.hiddenUnits, (_) => [0, 0]),
      'outputBias': [0, 0],
    }), isNull);
  });
}
