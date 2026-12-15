import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/xray_startup_tracker.dart';

void main() {
  test('ignores cached DISCONNECTED before Xray reports CONNECTING', () {
    final tracker = XrayStartupTracker()..begin();
    expect(tracker.accept('DISCONNECTED'), isFalse);
    expect(tracker.accept('CONNECTING'), isTrue);
    expect(tracker.accept('DISCONNECTED'), isTrue);
  });

  test('accepts CONNECTED then reports a later disconnect', () {
    final tracker = XrayStartupTracker()..begin();
    expect(tracker.accept('CONNECTED'), isTrue);
    expect(tracker.accept('DISCONNECTED'), isTrue);
  });

  test('reset permits a clean next startup', () {
    final tracker = XrayStartupTracker()..begin();
    expect(tracker.accept('DISCONNECTED'), isFalse);
    tracker.reset();
    tracker.begin();
    expect(tracker.accept('CONNECTING'), isTrue);
    expect(tracker.accept('DISCONNECTED'), isTrue);
  });
}
