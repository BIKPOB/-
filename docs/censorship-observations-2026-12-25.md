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


## AI server-selection research review — 2026-12-25

This section records research implications for the local selector. The papers below are methodological evidence, not proof that a particular algorithm will improve Quiet VPN without controlled measurements.

### Findings

- **Non-stationarity matters.** Wu, Iyer and Wang, *Learning Contextual Bandits in a Non-stationary Environment* (SIGIR 2018), model reward distributions that change between unknown epochs and propose detecting changes rather than assuming one stable distribution: https://arxiv.org/abs/1805.09365. For Quiet VPN, an ISP route, DPI policy, mobile radio, or endpoint subnet can change while the user's broader network identity remains the same. The model should decay volatile endpoint evidence and detect change; it should not wipe durable network evidence.
- **Naive transfer can hurt.** Deng, Kyrki and Baumann, *Transfer Learning in Latent Contextual Bandits with Covariate Shift through Causal Transportability* (PMLR 2025), explicitly demonstrate negative transfer when source-domain knowledge is transferred indiscriminately: https://proceedings.mlr.press/v275/deng25a.html. This supports the current principle: exact Wi-Fi band / network identity and mobile carrier/SIM/roaming scopes remain separate; cross-scope experience is only a weak prior, not a copied full-strength model.
- **Privacy-preserving local learning is practical.** Lan et al., *Federated Learning for Performance Prediction in Multi-operator Environments* (ITU Journal, 2023), compare local, centralized and federated prediction and discuss the privacy/performance/communication trade-off and data heterogeneity: https://www.itu.int/en/publications/gs/pages/publications.aspx?media=electronic&parent=S-JNL-VOL4.ISSUE1-2023-A13. Quiet VPN currently keeps training local; federation is not being introduced because there is no justified server-side aggregation or consent model.
- **Network selection should be predictive and lightweight.** Horita et al., *A Method for Predicting / Controlling Wireless Network Quality Preserving User Privacy by Federated Learning* (IEICE, 2024), reports a lightweight WLAN quality predictor with sub-second training/inference and reduced disruption in network selection: https://search.ieice.org/bin/summary.php?abst=j&category=B&id=j107-b_3_190&lang=J+&year=2024. The useful takeaway is to use compact features available before connection, not to infer throughput from adapter link rate alone.
- **CDN/server selection has precedent as a sequential decision problem.** Zeadally et al., *QoE-Based Server Selection for Content Distribution Networks* (IEEE Transactions on Computers, 2014), formalizes server choice as a multi-armed bandit and compares against fastest/closest/round-robin heuristics: https://www.computer.org/csdl/journal/tc/2014/11/06463383/13rRUwgQpCK. This supports measuring user-visible quality rather than sorting only by ICMP/TCP latency.

### Implications for Quiet VPN

1. Keep three distinct labels: (a) endpoint/preflight reachability, (b) proxy HTTPS success, and (c) confirmed full-system VPN tunnel success. Only (c) is strong evidence for the VPN success model. Proxy-only results remain screening evidence, never tunnel proof.
2. Keep the existing network-specific model architecture. Wi-Fi band and local network fingerprint remain distinct; mobile learning remains carrier/SIM/roaming scoped. Cross-network proof can help shortlist a known-good server, but must not erase a fresh failure on the current network.
3. Treat protocol and endpoint changes as non-stationary observations. Apply time decay to volatile properties (subnet/domain/source) faster than durable network-filtering properties, and avoid permanent rejection after one timeout.
4. Evaluate the selector with chronological holdout / forward-chaining replay, not random train/test splitting. Compare success within 15 seconds, time-to-first-confirmed-tunnel, failed attempts, and post-connect throughput/stability. Record calibration (predicted probability versus observed success) and sample counts.
5. Avoid claiming causal improvement from ordinary usage logs: the current contextual and legacy policies are not randomized and see different candidate opportunities. A fair comparison needs controlled, bounded exploration or offline replay with explicit selection-bias caveats.

### Retention audit and change

The previous implementation retained at most 12 per-network neural models and 8 feature-stat scopes. That could evict useful history after a user accumulated many distinct networks. The current branch raises both bounded windows to 32. Neural scopes now refresh their insertion order when used, so the least-recently-used scope is the one evicted when the bound is exceeded. Feature-stat scopes continue to retain the most recently updated networks, with existing per-network feature limits and decay unchanged. This is a retention-window expansion, not an unlimited archive; no existing data is proactively reset or migrated away.


## Endpoint diversity audit — 2026-12-26

The user-provided Android APK named `quiet-vpn-0.7.9.apk` was inspected locally. Its manifest identifies package `app.quietvpn.quiet_vpn`, versionName `0.7.9`, versionCode `25`. The bundled catalog contains 1,038 proxy rows (919 VLESS, 119 Shadowsocks) and 120 WireGuard rows (118 valid `wireguard://` entries plus 2 non-URI lines). The current branch's bundled catalog files have the same byte lengths and line/protocol counts as the APK assets; this establishes matching catalog size/counts, not necessarily byte-for-byte identity.

Endpoint grouping of the APK proxy catalog:
- VLESS: 919 profiles across 246 unique host:port endpoints; 673 rows are additional profiles on an endpoint already present. The most repeated endpoint occurs 23 times.
- Shadowsocks: 119 profiles across 119 unique host:port endpoints in this snapshot.
- WireGuard: 118 URI entries, 117 unique host:port endpoints; one endpoint is represented twice. Two additional non-URI lines are ignored by this count.

These are profile/endpoint diversity measurements, not live-server health measurements. Same-endpoint VLESS profiles may legitimately differ in UUID, SNI, REALITY key/short ID, or transport and must not be deleted. However, testing many of them consecutively can waste the quick-attempt budget on one host. The queue now orders the first profile for each distinct protocol+host+port ahead of alternate profiles for already represented endpoints, while retaining every distinct profile as a fallback. Protocol and evidence-tier ordering remain intact. A regression test covers same-endpoint VLESS variants and verifies that unique endpoints are attempted first.


## AI confidence audit — 2026-12-27

A code-path review found that the previous neural confidence gate used the selector's **global** sample count (three outcomes) to decide whether to use the neural score, while a newly created Wi-Fi/carrier-scope model immediately received 85% of the neural component once it existed. That allowed a model trained on one outcome in a new network scope to influence ranking almost as strongly as a mature local model. This is inconsistent with the research principle of avoiding negative transfer and calibrating confidence under context shift.

The branch now stores the number of independent outcome observations inside each compact neural model (optimizer steps are not counted as separate samples). Local-model influence ramps from neutral to its 85% maximum over five observations in that exact source-learning scope; the shared model remains a 15% prior. Existing model weights are retained. For legacy serialized models without a sample counter, the decoder assigns one conservative observation rather than discarding weights or assuming maturity. The counter is persisted with the model and covered by round-trip and legacy-migration tests.

The five-observation ramp is an initial conservative engineering threshold, **not** a learned or paper-proven optimum. It must be evaluated using chronological replay and calibration plots (predicted success probability vs observed full-tunnel success) before tuning. We still need a held-out test set from real Android/Windows outcomes; CI proves code consistency, not predictive lift.
