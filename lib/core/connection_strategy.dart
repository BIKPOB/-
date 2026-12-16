import 'models.dart';

/// Search protocol groups in the historical order. Proxy health is not tunnel
/// proof, so it must not push Shadowsocks/VLESS ahead of WireGuard.
class ConnectionStrategy {
  static const quickTunnelLimit = 16;
  static const deepTunnelLimit = 32;

  static String profileKey(VpnServer server) => server.protocol == 'wireguard'
      ? server.profile.trim()
      : server.profile.split('#').first;

  static List<VpnServer> _ordered(List<VpnServer> candidates,
      int Function(VpnServer) priority, {
      Set<String> preferred = const {}, Set<String> screened = const {},
      Set<String> excluded = const {}, int? limit}) {
    final seen = <String>{};
    final result = <VpnServer>[];
    for (final tier in [1, 0, -1]) {
      for (final protocol in ['wireguard', 'shadowsocks', 'vless']) {
        final group = candidates.where((s) =>
          priority(s) == tier && s.protocol == protocol && !excluded.contains(profileKey(s))).toList();
        for (final s in group.where((s) => preferred.contains(profileKey(s)))) {
          if (seen.add(profileKey(s))) result.add(s);
        }
        for (final s in group.where((s) =>
          !preferred.contains(profileKey(s)) && !screened.contains(profileKey(s)))) {
          if (seen.add(profileKey(s))) result.add(s);
        }
        for (final s in group.where((s) => screened.contains(profileKey(s)))) {
          if (seen.add(profileKey(s))) result.add(s);
        }
      }
      // Preserve any future supported protocol rather than silently dropping it.
      final other = candidates.where((s) =>
        priority(s) == tier &&
        !const ['wireguard', 'shadowsocks', 'vless'].contains(s.protocol) &&
        !excluded.contains(profileKey(s)));
      for (final s in other) {
        if (seen.add(profileKey(s))) result.add(s);
      }
    }
    return limit == null ? result : result.take(limit).toList();
  }

  /// Proxy screening is evidence for ordering, not a veto on tunnel attempts.
  /// A proxy success is only a control-channel result, never proof of a VPN tunnel.
  static List<VpnServer> tunnelQueue(List<VpnServer> verified,
      List<VpnServer> ranked, {required bool deep,
      required int Function(VpnServer) priority, Set<String> screened = const {},
      Set<String> excluded = const {}}) {
    final combined = <VpnServer>[...verified, ...ranked];
    return _ordered(combined, priority,
      preferred: verified.map(profileKey).toSet(),
      screened: screened, excluded: excluded,
      limit: deep ? deepTunnelLimit : quickTunnelLimit);
  }

  /// TCP refusal is a hard rejection only for TCP transports. UDP profiles
  /// (including WireGuard) require a real tunnel handshake and are not filtered.
  static Set<String> tcpPreflightFailures(
      Iterable<VpnServer> candidates, Map<String, HealthResult> health) => {
    for (final server in candidates)
      if (server.transport == 'tcp' && health[server.id]?.state == Reachability.unreachable)
        profileKey(server),
  };

  static bool protectedVless(VpnServer server) {
    if (server.protocol != 'vless') return false;
    final security = Uri.tryParse(server.profile)?.queryParameters['security'];
    return security == 'tls' || security == 'reality';
  }

  static List<VpnServer> select(List<VpnServer> ranked, {
    required int limit, required int Function(VpnServer) priority,
  }) => _ordered(ranked, priority, limit: limit);
}
