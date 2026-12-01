import 'dart:io';
import 'models.dart';

/// Keeps public lists from filling every search slot with one machine: many
/// feeds publish dozens of profiles (different UUIDs/names) for one host:port,
/// and a blocked IP fails all of them at once.
class EndpointLimiter {
  EndpointLimiter({this.perEndpoint = 2, this.perSubnet = 6})
      : assert(perEndpoint > 0 && perSubnet > 0);
  final int perEndpoint, perSubnet;
  final _endpoints = <String, int>{};
  final _subnets = <String, int>{};

  static String endpointKey(VpnServer server) =>
      '${server.host.toLowerCase()}:${server.port}';

  /// /24 for literal IPv4 hosts; domains cannot be grouped without DNS.
  static String? subnetKey(VpnServer server) {
    final ip = InternetAddress.tryParse(server.host);
    if (ip == null || ip.type != InternetAddressType.IPv4) return null;
    final b = ip.rawAddress;
    return '${b[0]}.${b[1]}.${b[2]}';
  }

  /// Returns true and counts the server when its endpoint and subnet still
  /// have room; otherwise leaves the counters unchanged.
  bool tryAdd(VpnServer server) {
    final endpoint = endpointKey(server);
    final subnet = subnetKey(server);
    if ((_endpoints[endpoint] ?? 0) >= perEndpoint) return false;
    if (subnet != null && (_subnets[subnet] ?? 0) >= perSubnet) return false;
    _endpoints[endpoint] = (_endpoints[endpoint] ?? 0) + 1;
    if (subnet != null) _subnets[subnet] = (_subnets[subnet] ?? 0) + 1;
    return true;
  }
}
