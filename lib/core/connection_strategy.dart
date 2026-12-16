import 'models.dart';

/// Search protocol groups in the historical order. Proxy health is not tunnel
/// proof, so it must not push Shadowsocks/VLESS ahead of WireGuard.
class ConnectionStrategy {
  static const quickTunnelLimit = 16;
  static const deepTunnelLimit = 32;

  static String profileKey(VpnServer server) => server.protocol == 'wireguard'
      ? server.profile.trim()
      : server.profile.split('#').first;

  /// Keep priority tiers intact, but interleave protocol queues inside each
  /// tier. The previous implementation exhausted every Shadowsocks candidate
  /// before trying VLESS, which could spend most of a Windows search budget on
  /// one protocol even when another protocol had the only working endpoints.
  static List<VpnServer> _ordered(List<VpnServer> candidates,
      int Function(VpnServer) priority, {
      Set<String> preferred = const {}, Set<String> screened = const {},
      int? limit}) {
    final seen = <String>{};
    final result = <VpnServer>[];
    const knownProtocols = ['wireguard', 'shadowsocks', 'vless'];
    for (final tier in [1, 0, -1]) {
      // A proxy-verified candidate is the best immediate TUN test, regardless
      // of protocol. Keep these ahead of exploration within the same evidence tier.
      for (final server in candidates.where((s) =>
          priority(s) == tier && preferred.contains(profileKey(s)))) {
        if (seen.add(profileKey(server))) result.add(server);
      }
      if (limit != null && result.length >= limit) return result.take(limit).toList();
      final protocols = <String>[
        ...knownProtocols,
        ...candidates
            .where((s) => priority(s) == tier && !knownProtocols.contains(s.protocol))
            .map((s) => s.protocol)
            .toSet(),
      ];
      final queues = <List<VpnServer>>[];
      for (final protocol in protocols) {
        final group = candidates.where((s) =>
            priority(s) == tier && s.protocol == protocol).toList();
        final orderedGroup = <VpnServer>[
          ...group.where((s) => preferred.contains(profileKey(s))),
          ...group.where((s) =>
              !preferred.contains(profileKey(s)) &&
              !screened.contains(profileKey(s))),
          ...group.where((s) => screened.contains(profileKey(s))),
        ];
        final uniqueGroup = <VpnServer>[];
        for (final server in orderedGroup) {
          if (seen.add(profileKey(server))) uniqueGroup.add(server);
        }
        if (uniqueGroup.isNotEmpty) queues.add(uniqueGroup);
      }
      // Round-robin is deliberate: one protocol cannot monopolize the queue.
      for (var index = 0; queues.any((queue) => index < queue.length); index++) {
        for (final queue in queues) {
          if (index < queue.length) result.add(queue[index]);
        }
        if (limit != null && result.length >= limit) {
          return result.take(limit).toList();
        }
      }
    }
    return limit == null ? result : result.take(limit).toList();
  }

  /// Proxy screening is evidence for ordering, not a veto on tunnel attempts.
  /// A proxy success is only a control-channel result, never proof of a VPN tunnel.
  static List<VpnServer> tunnelQueue(List<VpnServer> verified,
      List<VpnServer> ranked, {required bool deep,
      required int Function(VpnServer) priority, Set<String> screened = const {}}) {
    final combined = <VpnServer>[...verified, ...ranked];
    return _ordered(combined, priority,
      preferred: verified.map(profileKey).toSet(),
      screened: screened,
      limit: deep ? deepTunnelLimit : quickTunnelLimit);
  }

  static bool protectedVless(VpnServer server) {
    if (server.protocol != 'vless') return false;
    final security = Uri.tryParse(server.profile)?.queryParameters['security'];
    return security == 'tls' || security == 'reality';
  }

  static List<VpnServer> select(List<VpnServer> ranked, {
    required int limit, required int Function(VpnServer) priority,
  }) => _ordered(ranked, priority, limit: limit);
}
