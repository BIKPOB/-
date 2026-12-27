import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/selection_policy.dart';

void main() {
  test('expanded candidate counts retain existing wait budgets', () {
    final policy = SelectionPolicy.parse(File('assets/connection-policy.json').readAsStringSync());
    expect(policy.fastCandidates, 48);
    expect(policy.deepCandidates, 96);
    expect(policy.fastSeconds, 45);
    expect(policy.deepSeconds, 100);
  });

  test('quick first-win screening reserves two tunnel attempts', () {
    expect(SelectionPolicy.quickFirstWinsSeconds(15), 4);
    expect(SelectionPolicy.quickFirstWinsSeconds(12), 2);
    expect(SelectionPolicy.quickFirstWinsSeconds(10), 1);
    expect(SelectionPolicy.quickFirstWinsSeconds(8), 1);
  });

  test('policy accepts expanded but bounded candidate counts', () {
    final policy = SelectionPolicy.parse('{"schema":1,"version":3,"region":"RU",'
      '"fastCandidates":48,"deepCandidates":96,"fastSeconds":45,"deepSeconds":100}');
    expect(policy.fastCandidates, 48);
    expect(policy.deepCandidates, 96);
    expect(() => SelectionPolicy.parse('{"schema":1,"version":3,"region":"RU",'
      '"fastCandidates":49,"deepCandidates":96,"fastSeconds":45,"deepSeconds":100}'),
      throwsFormatException);
  });
}
