import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/linear_model.dart';

void main() {
  test('feature hashing is deterministic and bounded', () {
    expect(LinearModel.index('sni:example.org'), LinearModel.index('sni:example.org'));
    expect(LinearModel.index('sni:example.org'), inInclusiveRange(1, LinearModel.buckets - 1));
  });

  test('online quality learning separates positive and negative outcomes', () {
    final good = LinearModel(), bad = LinearModel();
    final features = {LinearModel.index('sni:example.org'): 1.0, LinearModel.index('wifi|sec:reality'): .5};
    final initial = good.predict(features);
    for (var i = 0; i < 20; i++) {
      good.train(features, .95);
      bad.train(features, .05);
    }
    expect(good.predict(features), greaterThan(initial));
    expect(good.predict(features), greaterThan(bad.predict(features)));
  });

  test('weights and AdaGrad state survive a round trip without feature text', () {
    final model = LinearModel();
    final features = {LinearModel.index('secret-sni.example'): 1.0};
    for (var i = 0; i < 8; i++) { model.train(features, .9); }
    final encoded = model.toJson();
    final restored = LinearModel.fromJson(encoded)!;
    expect(restored.predict(features), closeTo(model.predict(features), 1e-12));
    expect(encoded.toString(), isNot(contains('secret-sni.example')));
  });

  test('malformed or oversized models are rejected', () {
    expect(LinearModel.fromJson(null), isNull);
    expect(LinearModel.fromJson({'w': {'4096': [1, 1]}}), isNull);
    expect(LinearModel.fromJson({'w': {'3': ['bad', 1]}}), isNull);
    expect(LinearModel.fromJson({'w': {'3': [1, -1]}}), isNull);
  });
}
