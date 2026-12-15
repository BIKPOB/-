import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/candidate_lab.dart';

void main() {
  test('parallel handshake groups expand without changing timeout controls', () {
    expect(CandidateLab.handshakeGroup, 32);
    expect(CandidateLab.meteredHandshakeGroup, 16);
    expect(CandidateLab.firstWinsGrace, const Duration(milliseconds: 800));
  });

  test('quick search uses distinct HTTPS controls for partial destination allowlists', () {
    final urls = CandidateLab.quickControlUrls;
    expect(urls.length, 4);
    expect(urls.toSet().length, urls.length);
    expect(urls.every((value) => Uri.parse(value).scheme == 'https'), isTrue);
    expect(urls.any((value) => value.contains('gstatic.com')), isTrue);
    expect(urls.any((value) => value.contains('cloudflare.com')), isTrue);
    expect(urls.any((value) => value.contains('apple.com')), isTrue);
  });
}
