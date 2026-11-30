import 'package:flutter_test/flutter_test.dart';
import 'package:quiet_vpn/core/endpoint_limiter.dart';
import 'package:quiet_vpn/core/models.dart';

VpnServer server(String id, String host, int port) => VpnServer(id: id, name: '',
    country: '', countryCode: '', host: host, port: port, transport: 'tcp',
    profile: 'vless://$id@$host:$port', source: 'test', protocol: 'vless');

void main() {
  test('one host:port keeps at most perEndpoint profiles', () {
    final limiter = EndpointLimiter(perEndpoint: 2);
    expect(limiter.tryAdd(server('a', '8.8.8.8', 443)), isTrue);
    expect(limiter.tryAdd(server('b', '8.8.8.8', 443)), isTrue);
    expect(limiter.tryAdd(server('c', '8.8.8.8', 443)), isFalse);
    expect(limiter.tryAdd(server('d', '8.8.8.8', 8443)), isTrue);
  });
  test('host comparison ignores case', () {
    final limiter = EndpointLimiter(perEndpoint: 1);
    expect(limiter.tryAdd(server('a', 'Example.COM', 443)), isTrue);
    expect(limiter.tryAdd(server('b', 'example.com', 443)), isFalse);
  });
  test('a literal IPv4 /24 is capped, domains are not grouped', () {
    final limiter = EndpointLimiter(perEndpoint: 5, perSubnet: 2);
    expect(limiter.tryAdd(server('a', '5.6.7.1', 443)), isTrue);
    expect(limiter.tryAdd(server('b', '5.6.7.2', 443)), isTrue);
    expect(limiter.tryAdd(server('c', '5.6.7.3', 443)), isFalse);
    expect(limiter.tryAdd(server('d', '5.6.8.1', 443)), isTrue);
    for (var i = 0; i < 4; i++) {
      expect(limiter.tryAdd(server('x$i', 'host$i.example.com', 443)), isTrue);
    }
  });
  test('a rejected server does not consume subnet room', () {
    final limiter = EndpointLimiter(perEndpoint: 1, perSubnet: 2);
    expect(limiter.tryAdd(server('a', '5.6.7.1', 443)), isTrue);
    expect(limiter.tryAdd(server('b', '5.6.7.1', 443)), isFalse);
    expect(limiter.tryAdd(server('c', '5.6.7.2', 443)), isTrue);
  });
}
