# Censorship and source availability observations — 2026-12-25

## Scope and confidence

This note separates three different questions:
1. Does a public feed respond from the current external test vantage point?
2. Can users on Russian networks fetch that feed?
3. Does a server in that feed establish a working tunnel from a particular Russian operator?

These are not interchangeable. The live feed checks below were made from the current GitHub-connected external environment, not from a Russian ISP. They confirm source availability from that vantage point only. They do not prove Russian reachability or VPN endpoint availability.

## Current feed fetch audit

All 13 configured raw GitHub URLs returned a response body in the current external check on 2026-12-25. Protocol URI counts after decoding base64 where applicable:

| Feed | VLESS | Shadowsocks | WireGuard | Other protocols (ignored) |
|---|---:|---:|---:|---:|
| Au1rxx general | 655 | 345 | 0 | VMess 938, Hysteria2 56 |
| igareck mobile whitelist | 105 | 0 | 0 | VMess 38 |
| igareck VLESS | 362 | 0 | 0 | — |
| igareck Shadowsocks | 0 | 35 | 0 | — |
| 0xRadikal verified | 1,547 | 1,155 | 0 | VMess 1,167, Trojan 4, Hysteria2 6 |
| NiREvil WireGuard | 0 | 0 | 50 | — |
| vair VLESS | 7 | 0 | 0 | — |
| barry-far VLESS | 4,586 | 0 | 0 | — |
| barry-far Shadowsocks | 0 | 2,376 | 0 | — |
| imnocrew VLESS top-100 | 100 | 0 | 0 | — |
| imnocrew Shadowsocks top-200 | 0 | 200 | 0 | — |
| Splate VLESS | 12 | 0 | 0 | — |
| Splate mobile whitelist | 734 | 14 | 0 | VMess 564, Trojan 23, Hysteria2 2 |

Counts are source lines/URI schemes, not unique usable servers. The application parser may reject malformed profiles, private or local addresses, unsupported parameters and duplicates. Source labels such as "alive", "verified" and "top" are publisher metadata, not Quiet VPN test results. Feed availability is not proof that the endpoints still work.

## Russia network and GitHub source availability

Teplitsa's 2026-12-17 measurement report says GitHub's website, API, raw files, clone and hash-verified downloads worked at its Russian vantage points. It also reports intermittent packet loss to two GitHub CDN addresses from one home broadband connection in St Petersburg, while neighboring addresses and other vantage points worked. This is evidence of route- and address-specific degradation, not a confirmed nationwide GitHub/raw block.

Consequences for Quiet VPN:
- Keep the last validated per-source snapshot and packaged recovery data.
- A failed refresh must never erase the previous catalog.
- Treat a failed source download as a source/network failure, not as evidence that every server from that source is dead.
- Do not depend on one raw CDN IP or a single source for the full catalog.
- A Russian user/device test is still required to establish whether raw.githubusercontent.com is reachable through each operator.

Reference: https://te-st.org/2026/12/17/githubpypi/

## Shadowsocks assessment

Teplitsa's 2026-11-30 review reports that in KRAKOBIT's laboratory censorship emulator, WireGuard, OpenVPN and Shadowsocks were interrupted at the first packet, while Reality and XHTTP passed more of the tested modes. The same review reports highly variable outcomes by provider, route, time and server subnet; it explicitly warns that its measurements do not form a complete protocol-wide dataset.

The 2024 USENIX Security paper "Fingerprinting Obfuscated Proxy Traffic with Encapsulated TLS Handshakes" demonstrates a protocol-agnostic traffic fingerprint and warns that padding and encapsulation alone may not defeat it. This supports treating Shadowsocks as a conditional fallback, not as a guaranteed stealth protocol.

Quiet VPN policy:
- Do not globally disable Shadowsocks based on country or a single lab result.
- Do not give it a fixed success bonus just because a feed labels it "alive" or "fast".
- Preserve a small exploration path when no local evidence exists.
- Let confirmed full-tunnel results update the source+protocol+network-scope reliability estimate.
- On a network where Shadowsocks repeatedly fails while control destinations work, demote that protocol in that network scope; retain its history for other Wi-Fi/carrier scopes.
- A TCP/port check or proxy handshake must never be treated as proof of a working VPN tunnel.

References:
- https://te-st.org/2026/11/30/2602vpn/
- https://www.usenix.org/conference/usenixsecurity24/presentation/xue-fingerprinting
- https://gfw.report/publications/usenixsecurity23/en/

## Selection ordering change

The tunnel queue now preserves the cross-protocol order of the already AI-ranked candidates, then round-robins within those protocol groups. This retains exploration and prevents a large source from monopolizing the attempt budget, while allowing local source/protocol/network evidence to put VLESS, WireGuard or Shadowsocks first when appropriate.

This is not a hard-coded Russia protocol preference. It is an adaptive ordering rule, and it still needs CI plus real-device validation.

## Current interpretation

- The configured feed URLs are responding from the current external vantage point.
- There is no evidence in the checked material that all configured feed domains are universally blocked in Russia.
- There is evidence of intermittent GitHub CDN path problems in at least one Russian residential network.
- Shadowsocks has enough adverse evidence to stop treating it as a dependable default fallback, but not enough to remove it globally.
- Real availability must be measured from the user's operator and region with direct controls, full tunnel verification and a clean separation between server failure and local network restriction.


## Xray upstream issue triage — 2026-12-25

The three requested upstream items were checked against the exact Windows Xray revision pinned by this repository (`c77a4d0e4932a53f3eeafafdfef877b56fd660ad`, 2026-10-12). They affect different layers and should not be treated as one Xray upgrade.

### #7649 — fatal readv errors

Upstream PR #7649 was merged as `8822721443495f2e03a5eb468924d522b87d6b7d` on 2026-12-16. It changes `ReadVReader` so only `EAGAIN` / `EINTR` are treated as retry/wait conditions; other POSIX `readv` errors are returned, allowing a reset connection to terminate promptly instead of waiting for the idle timeout. The Windows implementation in that PR changes the interface signature only and still maps every `WSARecv` error to the wait sentinel. Therefore this PR is not a Windows TCP-reset fix by itself. The pinned Windows Xray source predates the merge. The Android engine is separately pinned through `flutter_v2ray_client`, so changing the Windows pin would not update Android. Do not claim #7649 fixes Windows reset handling; test the POSIX patch on Android's actual engine separately before considering a dependency update.

Upstream: https://github.com/XTLS/Xray-core/pull/7649

### #7656 — Windows IPv6 / RFC 6724

The PR was closed without merge. It documents a real dual-stack Windows issue: a link-local-only TUN address or ULA-only gateway can cause Windows RFC 6724 source-address selection to prefer IPv4 when `::/0` is routed through TUN. Its upstream implementation adds `3fff::1/126` as a fallback global-scope address and handles ULA-only gateways by mirroring the active `::/0` prefix-policy label/precedence via temporary host policies, with cleanup on close.

Quiet VPN currently supplies `3fff::1/126` explicitly in its Windows Xray TUN config when IPv6 is enabled. This covers the no-IPv6-gateway case in the app's config, but it does not port the upstream registry/DisabledComponents handling or temporary prefix-policy lifecycle. Do not call this fully validated: the pinned Xray code and actual Windows host still need dual-stack tests, IPv6-disabled tests, and checks that IPv4-preferred user policy remains intact.

Upstream: https://github.com/XTLS/Xray-core/pull/7656

### #7666 — Burst Observatory telemetry

As of this check, PR #7666 remains open. It fixes zero probe timestamps and missing `alive` / `delay` fields when every sample in a non-empty burst window fails. It records last-attempt time separately from last-success time and does not change balancer selection or the protobuf schema. Quiet VPN currently ranks candidates using its own network-scoped measurements and does not configure Xray `burstObservatory`. Porting the PR alone would add unused telemetry and must not be presented as AI server selection. Revisit after upstream merge only if we explicitly wire those metrics into diagnostics, with stale-window and all-failed tests; keep the app's authenticated HTTPS/full-tunnel evidence as the training truth.

Upstream: https://github.com/XTLS/Xray-core/pull/7666

### Decision

Keep the pinned Xray revision unchanged for now; avoid a broad upstream bump that would pull unrelated changes. Treat #7656's explicit gateway as a targeted app-level mitigation awaiting host validation. Treat #7649 as a POSIX/Android-engine investigation, not a Windows fix. Defer #7666 integration until upstream stabilizes and there is a concrete consumer in Quiet VPN.
