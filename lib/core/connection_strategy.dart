import 'models.dart';

/// Preserve AI-ranked protocol order within each evidence tier. Proxy health is
/// weaker than tunnel proof: it may promote an individually screened finalist
/// for immediate tunnel validation, but does not validate the VPN connection.
class ConnectionStrategy {
  static const quickTunnelLimit = 16;
  static const deepTunnelLimit = 32;

  /// Give a high-latency, already HTTPS-verified candidate enough time for
  /// its tunnel handshake. RTT affects the attempt budget, never eligibility.
  /// The outer quick-search deadline remains the hard upper bound.
  static Duration quickAttemptBudget(int? verifiedRttMs, Duration remaining,
      {Duration base = const Duration(seconds: 5)}) {
    final rtt = verifiedRttMs != null && verifiedRttMs >= 0
        ? verifiedRttMs : 0;
    final extraSeconds = rtt >= 800 ? 5 : rtt >= 400 ? 4 :
        rtt >= 250 ? 3 : rtt >= 120 ? 1 : 0;
    final requested = base + Duration(seconds: extraSeconds);
    return requested < remaining ? requested : remaining;
  }

  static String profileKey(VpnServer server) => server.protocol == 'wireguard'
      ? server.profile.trim()
      : server.profile.split('#').first;

  /// Spread attempts across distinct server endpoints before trying alternate
  /// profiles on an endpoint already represented in this queue. Config variants
  /// are retained as fallbacks; this only changes their attempt order.
  static String endpointKey(VpnServer server) =>
      '${server.protocol}|${server.host.trim().toLowerCase()}|${server.port}';

  static List<VpnServer> _spreadEndpoints(Iterable<VpnServer> servers) {
    final seenEndpoints = <String>{};
    final firstAtEndpoint = <VpnServer>[];
    final alternateProfiles = <VpnServer>[];
    for (final server in servers) {
      if (seenEndpoints.add(endpointKey(server))) {
        firstAtEndpoint.add(server);
      } else {
        alternateProfiles.add(server);
      }
    }
    return [...firstAtEndpoint, ...alternateProfiles];
  }

  /// Preserve evidence tiers while round-robin interleaving protocols. A single
  /// protocol must not consume the whole attempt budget when another protocol
  /// may be the only one that works on the current network.
  static List<VpnServer> _ordered(List<VpnServer> candidates,
      int Function(VpnServer) priority, {
      Set<String> preferred = const {}, Set<String> screened = const {},
      Set<String> excluded = const {}, int? limit}) {
    final seen = <String>{};
    final result = <VpnServer>[];
    for (final tier in [1, 0, -1]) {
      // A proxy-verified candidate is the best immediate TUN test, regardless
      // of protocol. Keep it ahead of exploration within the same evidence tier.
      for (final server in _spreadEndpoints(candidates.where((s) =>
          priority(s) == tier && preferred.contains(profileKey(s)) &&
          !excluded.contains(profileKey(s))))) {
        if (seen.add(profileKey(server))) result.add(server);
      }
      if (limit != null && result.length >= limit) return result.take(limit).toList();

      // Candidate input is already AI-ranked across protocols. Preserve the
      // best network-specific protocol order, then round-robin within each
      // protocol so one large feed cannot monopolize the attempt budget.
      final protocols = candidates
          .where((s) => priority(s) == tier &&
              !excluded.contains(profileKey(s)))
          .map((s) => s.protocol)
          .toSet()
          .toList();
      final queues = <List<VpnServer>>[];
      for (final protocol in protocols) {
        final group = candidates.where((s) =>
            priority(s) == tier && s.protocol == protocol &&
            !excluded.contains(profileKey(s))).toList();
        final orderedGroup = <VpnServer>[
          ..._spreadEndpoints(group.where((s) =>
              !preferred.contains(profileKey(s)) &&
              !screened.contains(profileKey(s)))),
          ..._spreadEndpoints(group.where((s) =>
              !preferred.contains(profileKey(s)) &&
              screened.contains(profileKey(s)))),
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
