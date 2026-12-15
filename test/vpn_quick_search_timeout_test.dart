import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/viewmodels/vpn_view_model.dart';

void main() {
  test('quick search remains bounded to 15 seconds', () {
    expect(VpnViewModel.quickSearchBudget, const Duration(seconds: 15));
  });

  test('quick candidate attempt remains bounded to 5 seconds', () {
    expect(VpnViewModel.quickCandidateAttempt, const Duration(seconds: 5));
  });
}
