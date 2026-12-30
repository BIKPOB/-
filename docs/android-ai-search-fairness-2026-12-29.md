# Android AI search: protocol fairness and latency-aware screening

Date: 2026-12-29

## Findings

- Quick selection previously used the proxy-only speed-screening path whenever a recently successful profile existed. This could spend most of the 15-second UI budget measuring downloads before attempting a real system VPN tunnel.
- WireGuard was omitted from proxy screening (correctly, because it is not an HTTP proxy), but it was also excluded from the historical shortlist and received a blanket final ranking penalty. This made previously working WireGuard profiles less likely to reach the real tunnel stage.
- UDP profiles had no endpoint RTT hint in the TCP-only monitor, so the server list showed no latency information for WireGuard even when the host answered ICMP.
- The progress text mixed a candidate count with a time budget, making the displayed 48/32 values hard to interpret.

## Changes

- Android quick search now uses the bounded first-working HTTPS screen for proxy profiles even when historical successes exist. Historical candidates remain first in the AI order, but the quick search reserves more of its 15-second budget for actual VPN tunnel attempts.
- The global WireGuard penalty was removed. Existing successful WireGuard history is retained in the quick shortlist; protocol round-robin remains the fairness mechanism.
- UDP/WireGuard hosts can receive an ICMP endpoint-latency hint. It is labelled explicitly as ICMP to the endpoint (not WireGuard RTT), is not treated as a successful handshake, and cannot train the model as a verified VPN result.
- ICMP subprocess concurrency is capped and repeated profiles on one host share the same probe.
- Shadowsocks/VLESS proxy screening uses a larger per-candidate timeout only when the measured TCP/ICMP endpoint latency is at least 500 ms. The added margin is capped at 12 seconds; quick mode remains bounded by a 3-second screening budget, extended to 4 seconds only when measured endpoint RTT is at least 500 ms.
- Android quick tunnel attempts use 4.5 seconds normally and up to 6 seconds when measured endpoint RTT is at least 500 ms; the global 15-second deadline is unchanged.
- Progress and reports distinguish proxy candidate counts from elapsed seconds and show the actual final tunnel queue size.

## Validation still required

CI must pass Flutter analysis and tests, Android APK build, native integration and signature checks. A physical Galaxy A25 / Android 16 test is still required on both Wi-Fi and mobile data, especially:
1. quick search with no previous success;
2. quick search with a previously successful WireGuard profile;
3. deep search with mixed WireGuard, VLESS and Shadowsocks candidates;
4. a Shadowsocks endpoint whose measured TCP RTT is 500–1000 ms;
5. confirmation that ICMP-only results remain grey/unverified and do not enter the learned success set.

No ICMP result is represented as WireGuard handshake RTT. No learning data is reset.