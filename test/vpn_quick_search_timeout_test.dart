import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/viewmodels/vpn_view_model.dart';

void main() {
  test('quick candidate wait allows the native connect timeout to finish', () {
    expect(VpnViewModel.quickCandidateAttempt,
        greaterThan(VpnViewModel.quickNativeConnectTimeout));
  });

  test('quick search budget allows several bounded candidate attempts', () {
    expect(VpnViewModel.quickSearchBudget,
        greaterThanOrEqualTo(VpnViewModel.quickCandidateAttempt * 3));
  });
}
