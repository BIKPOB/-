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
- Before activating a candidate, the engine's quick-probe mode is enabled.
  The new tunnel must report a successful HTTPS verification; if an actual
  speed sample is available, it must not be below 80% of the target.
- If activation fails, the previous profile is attempted once. A failed
  rollback disables further automatic handovers.

## Platform notes

Android and Windows already implement `TrafficSource` and the reserve
candidate host. Android traffic observation is no longer stopped merely
because the Activity is backgrounded; the VPN foreground service keeps the
process important while the user is in a bypassed app. Android background
execution still depends on the OS keeping the VPN service and app process
alive. Windows continues observing the TUN interface while the window is
minimized.

The current reserve candidate engine is Xray-based and supports VLESS and
Shadowsocks. An active WireGuard/AmneziaWG tunnel is monitored, but this
version does not automatically replace it with a candidate. A native
WireGuard candidate engine is a separate implementation task.

## Important handover limitation

This is a verified disconnect/reconnect handover, not migration of existing
TCP sessions. The public IP can change and active streams may be interrupted.
The quick HTTPS probe confirms the new tunnel before Quiet VPN reports it as
verified, but this patch does not add a kernel/native packet queue that holds
every application packet until the probe completes. During disconnect/reconnect,
Android may briefly remove the VPN interface; physical-network blocking then
depends on the user's Android always-on/lockdown setting. Windows protection
depends on the existing tunnel/firewall configuration. This patch is therefore
not a zero-leak guarantee. A native traffic gate or true parallel TUN handover
is required before claiming that no application packet can leave before the
verification completes.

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
