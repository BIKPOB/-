import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/candidate_lab.dart';
import 'package:quiet_vpn/data/public_catalog.dart';

void main() {
  test('only malformed profiles and unresolved endpoints are terminal failures', () {
    final server = PublicCatalog.parse(
      'vless://12345678-1234-1234-1234-123456789abc@node.example:443?security=tls').servers.single;
    expect(CandidateResult(server, null, [], 'Профиль не разобран: FormatException',
      terminalFailure:true).terminalFailure, isTrue);
    expect(CandidateResult(server, null, [], 'Разрешение адреса: SocketException',
      terminalFailure:true).terminalFailure, isTrue);
    expect(CandidateResult(server, null, [], 'HTTPS через прокси: TimeoutException')
      .terminalFailure, isFalse);
  });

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
