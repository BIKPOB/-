# Smart Idle Switching

This change extends the existing prepared-reserve implementation. It does not
replace the normal AI selector or the VPN engines. Smart Idle remains opt-in
through the existing reserve toggle; it is not silently enabled on upgrade.

## Behaviour

- The view model reads cumulative TUN counters through the existing
  `TrafficSource` interface.
- A five-second rolling window tolerates small protocol keepalives, DNS and
  health-check bursts. A payload burst above 4 KiB immediately exits IDLE.
- IDLE is declared after 20 seconds with an average payload rate no higher
  than 512 bytes/second. Missing counters, counter resets and unavailable
  telemetry fail closed: no idle search is started.
- Automatic reserve preparation is scheduled only while IDLE. If user traffic
  resumes during candidate testing, the candidate lab is cancelled and the
  active tunnel is kept.
- Candidate checks use the existing independently bound physical route and
  leave the active tunnel running during the search. Candidate order uses the
  local per-network success history; HTTPS/speed outcomes are added to the
  existing learning journal without treating proxy-only checks as confirmed TUN sessions.
- At most three VLESS/Shadowsocks profiles are tested in a batch. WireGuard is
  deliberately excluded because the current reserve host does not implement
  a parallel WireGuard candidate engine.
- A candidate must pass the existing HTTPS and repeated speed checks. It is
  switched only if it meets the current target and improves the last genuine
  tunnel speed by at least 15%. If the current speed is unknown, the candidate
  must exceed 125% of the target.
- The existing hourly byte budget, failed-candidate cooldown, two handovers per
  hour and ten-minute handover cooldown remain in force.
- On Android VLESS/Shadowsocks, the existing native `VpnService` TUN file
  descriptor is retained while the Xray core is stopped and restarted. The
  shutdown callback is explicitly prevented from closing the TUN.
- The candidate first starts with a temporary Xray routing gate: DNS on
  ports 53/853 and the two HTTPS 204 probe hosts are allowed; every other TUN
  packet is sent to the blackhole outbound tagged `block`.
- An initial quick HTTPS probe verifies the candidate, but the gate stays
  active while the user is idle. The existing VPN engine exposes cumulative TUN
  traffic counters. Any new TUN byte after the gate baseline is treated as
  demand (including small background packets, so this is a conservative
  activity signal rather than foreground-app detection). Quiet VPN then runs
  a second quick HTTPS probe through the actual VPN Network. Only after that
  succeeds is the normal candidate config installed on the same TUN descriptor
  and application traffic released. The first application packet may be
  dropped and retried.
- If either probe or the normal-config commit fails, the gate stays closed and
  Quiet VPN retries. A failed candidate handover attempts the previous profile
  on the same TUN. If recovery also fails, the gate remains fail-closed until
  normal VPN disconnect/reconnect cleanup.
- Packets during the short core restart remain inside the VPN interface and may
  queue or drop; they are not intentionally rerouted to the physical interface.
  Existing TCP sessions are not migrated when the remote endpoint changes.
- If activation fails, the previous profile is attempted once. A failed
  rollback disables further automatic handovers.

## Local adaptive server selection (parallel track)

The compact on-device sparse neural network remains separate from the Smart Idle handover state machine. It uses hashed server/network features, an eight-neuron tanh hidden layer, a sigmoid quality output, and online back-propagation with AdaGrad. It learns only from VPN-confirmed outcomes; proxy-only and TCP preflight observations do not become training labels. After at least three confirmed samples, its context/protocol/latency prediction is promoted into candidate ordering, after live reachability and source reliability but before generic property priors. A cold model is deliberately ignored, so the first searches retain deterministic fallback ordering. The selector runs locally and does not upload profiles, credentials or model data. Measured HTTPS throughput and successful tunnel verification remain hard selection evidence; the model only orders candidates and cannot declare a server connected or bypass verification.
Smart Idle candidate preparation and transactional handover continue
independently and are not paused by this work.

## Platform notes

Android and Windows already implement `TrafficSource` and the reserve
candidate host. When Smart Idle is enabled on Android, a separate foreground
service keeps the Flutter process alive while the Activity is backgrounded.
It shows an ongoing notification with a stop action; unlike explicit AI search,
idle monitoring does not hold a CPU wake lock. Android AmneziaWG/WireGuard TUN
counters are now included in idle observation, but the Xray reserve engine is
not used to replace an active Android AmneziaWG tunnel. Windows continues
observing the TUN interface while the window is minimized.

The reserve candidate engine is Xray-based and supports VLESS and Shadowsocks.
Android uses a TUN-preserving native Xray core swap for these protocols.
Android AmneziaWG/WireGuard traffic is observed for idle state and the native
WG/AWG backend supports same-engine peer reconfiguration when TUN topology is
unchanged; it does not migrate between Xray and WG/AWG. On Windows, the
independent Xray candidate process can be bound to the physical interface
while an AmneziaWG tunnel is active, so reserve candidates can be checked
without stopping the active tunnel.
Windows handover now uses the native persistent WFP transaction gate described
below. CI smoke tests cover new and established direct flows, helper termination,
and cleanup. Real Windows network-transition and recovery tests are still
required; the Android retained-TUN mechanism is not claimed for Windows.

## Android native handover sequence

1. The candidate is tested in the proxy-only lab over the independently bound
   physical network while the active VPN continues carrying application traffic.
2. Flutter sends the candidate Xray config to the already-running
   `V2rayVPNService` using the `SWITCH_SERVICE` command and a `ResultReceiver`.
3. The service passes its existing `mInterface.getFd()` to
   `V2rayCoreManager.switchCore`. The manager stops the old Xray loop while
   suppressing the normal shutdown callback that would close the VPN service.
4. The new Xray core starts against the same TUN descriptor with a temporary
   routing gate: only DNS and the two HTTPS 204 probe destinations are allowed;
   all other TUN-originated application packets hit the `block` blackhole.
5. Flutter runs an initial quick HTTPS probe through the actual VPN Network.
   On success, it keeps the gate active while the user is idle and stores the
   normal candidate config without installing it.
6. The first subsequent TUN traffic delta indicates user demand. Flutter runs
   a second quick HTTPS probe while application packets remain blackholed.
   Only then does it install the normal candidate config on the same TUN
   descriptor and release application traffic.
7. If either probe or the normal-config commit fails, the gate remains closed
   and the check is retried. If the candidate core itself fails, the native
   manager restores its previous config where possible and Flutter attempts
   the previous profile. A failed recovery leaves the TUN gate closed until
   normal disconnect cleanup.

The Android foreground keep-alive service is active while Smart Idle is
enabled on a connected tunnel, including AmneziaWG traffic observation. It
keeps the Flutter process alive when the Activity is backgrounded, shows a
persistent notification with an explicit stop action, and does not hold a CPU
wake lock during idle observation. Candidate preparation and in-place handover
remain Xray-only. Explicit AI searches retain their separate bounded
wake lock and time limit.

## Important handover limitation

The Android Xray path retains the native TUN interface across core swaps and
keeps ordinary TUN traffic on a blackhole route throughout idle. On the first
packet after user activity resumes, it runs another quick HTTPS probe before
installing the normal routing config. That first packet may be dropped and
retried; existing TCP sessions may break when the remote endpoint changes.
This is not a promise of lossless session migration. Windows continues to rely
on the existing Xray WFP leak-block mechanism while its process is restarted;
that path requires separate native Windows validation before it can be
described as an equivalent continuous gate. WireGuard/AmneziaWG does not yet
have an in-place handover.

## Native WireGuard and Windows handover implementation status

The Android WireGuard/AmneziaWG branch now adds an in-place peer update through
the pinned AmneziaWG userspace device. It retains the existing TUN only when
the VPN Builder topology is unchanged (addresses, DNS, MTU, app routing, peer
count and AllowedIPs). The native backend resolves endpoints, protects sockets
and attempts to restore the last committed config on rejection. Flutter then
requires a real HTTPS probe; Smart Idle restores the previous profile if that
probe fails. This is same-engine WG/AWG handover, not VLESS/Shadowsocks-to-WG
migration.

The Windows branch adds a native WFP dynamic-session helper. During a handover
it gates every active physical interface, blocks non-engine ALE connections,
and adds outbound IP-packet filters that permit only the pre-resolved old/new
VPN endpoint addresses. This also covers already-established direct IP flows,
which an ALE connect-only rule would not stop. Xray and AmneziaWG endpoint
traffic remains permitted while the old tunnel is stopped and the candidate is
started. The gate remains active until the new tunnel passes HTTPS and the
ViewModel completes its verification, or until the previous profile is
restored and verified.

The WFP provider, sublayer and filters are persistent rather than tied to
the helper process lifetime. If the helper or UI crashes during a handover,
the endpoint-restricted gate remains in Windows Filtering Platform, so the
failure mode is loss of ordinary connectivity rather than a direct-traffic
leak. On the next launch, Quiet VPN runs an idempotent cleanup before starting;
the uninstaller also removes stale filters. The Windows smoke test verifies
that the gate blocks new and already-established direct flows, survives a
forced helper termination, and can be explicitly cleaned up. It still does not
replace real Windows network-transition tests or prove behavior if an external
administrator/firewall product removes WFP objects.

Both implementations are integrated in the 1.1.1 source and their automated
CI checks pass. They are not yet field-verified: real-device/real-PC tests must
confirm handshake, HTTPS/DNS, IPv4/IPv6 behavior, rollback and network changes.

## Initial tuning values

| Setting | Value |
|---|---:|
| Idle confirmation | 20 s |
| Traffic window | 5 s |
| Idle threshold | 512 B/s |
| Immediate activity burst | 4 KiB |
| Candidates per batch | 3 |
| Candidate speed advantage | 15% |
| Unknown-current-speed margin | 25% above target |
| Handover cooldown | 10 min |
| Maximum handovers | 2/hour |

## Quick-search compatibility probes

The quick first-wins candidate screen now races four HTTPS controls in parallel:
Google static connectivity, Cloudflare connectivity, Google connectivity, and
Apple's documented success page. A candidate is accepted only when a real TLS
and HTTP response is received through its local proxy. This improves the chance
of recognizing a usable route when a network permits only a subset of ordinary
HTTPS destinations; it does not bypass a whitelist or make an unreachable VPN
server reachable. The normal/deep screening path retains the smaller two-host
race to limit extra requests. A proxy-only result remains provisional until the
actual system VPN route is verified.

## VLESS startup failure propagation

The Android Xray status handler previously ignored a transition to
`DISCONNECTED` while the local startup flag was still set. If the native core
entered `CONNECTING` and then failed, the view model could remain in its
connecting state until its timeout instead of receiving a failure and moving
to the next candidate. The engine now distinguishes a cached pre-start
`DISCONNECTED` status from a real `CONNECTING → DISCONNECTED` failure and
reports the latter immediately. Quick search remains bounded to 15 seconds;
its time budget was not extended to hide engine failures.


## Expanded source groups and search capacity

The quick selector now caps its ranked candidate pool at 24 profiles and its
final tunnel fallback queue at 12. The deep selector can screen up to 48 proxy
profiles and retains up to 24 tunnel candidates. Candidate handshakes run in
parallel groups of 12 on metered networks and 24 on unmetered networks; each
candidate keeps the existing DNS, Xray-start and HTTPS timeouts. The 15-second
quick-search deadline is unchanged. Deep screening uses the existing 100-second
policy window; the overall deep-selection deadline remains 12 minutes.

Candidate ordering now round-robins by source, protocol, transport and security
rather than allowing a large source/transport family to occupy the front of the
queue. Restored source families include the igareck RU mobile whitelist, RU
VLESS and Shadowsocks lists, 0xRadikal verified feed, Au1rxx, NiREvil, vair
VLESS-alive, and barry-far VLESS/Shadowsocks. Android background refresh caches
all these feeds. Existing first-six cache ordinals are kept unchanged so an
upgrade cannot mislabel previously cached snapshots. Source labels describe
provenance only; they are not trust or availability ratings.

## Expanded server selection and restored source groups

Quick search now screens up to 48 proxy candidates in its unchanged 15-second
overall window. The first Xray handshake batch is 32 candidates on unmetered
networks and 16 on metered networks; existing per-candidate HTTPS timeouts and
the 800 ms first-success grace are unchanged. Deep search expands to 96
candidates while retaining the existing 100-second proxy-screening budget and
per-candidate timeout. The tunnel-attempt queue is capped at 16 quick / 32 deep.

Tunnel ordering restores the historical protocol groups: WireGuard, then
Shadowsocks, then VLESS. A successful HTTPS proxy check is only screening
evidence and cannot push a VLESS tunnel ahead of WireGuard. Source rotation
retains Au1rxx, NiREvil, igareck (mobile/VLESS/Shadowsocks), 0xRadikal,
vair and barry-far feeds. OpenVPN, VPN Gate and Proton VPN remain excluded.
