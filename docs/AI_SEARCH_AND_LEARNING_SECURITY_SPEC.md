# Quiet VPN: contextual server selection and learning-data protection

Status: design specification for 1.1.1 follow-up work. This records the intended architecture and gaps found in the current branch; it does not claim the design is already implemented.

## Goals

1. Reduce failed connection attempts by predicting usable VPN tunnels, not merely low TCP latency.
2. Keep distinct forecasts for distinct network environments (two Wi-Fi networks/bands and mobile operators).
3. Reuse transferable evidence without treating a result from one network as proof about another.
4. Keep learning data local, minimized, protected at rest, bounded, and verifiably erasable.
5. Apply the same model and semantics to Android and Windows.

## Research basis and limits

- Change-detection multi-armed bandits (CD-UCB / CUSUM): detect regime changes and reduce stale observations instead of blindly accumulating history. The 2025 adaptive CDN-node-selection study is a design reference, not a VPN algorithm to copy.
- Contextual bandits (LinUCB / Bayesian warm start): select an endpoint/protocol/transport using current network context and context-specific evidence. The 2026 protocol-selection paper is a research direction, not production validation.
- Multipath scheduling and LLHD: latency alone is insufficient; loss, capacity/goodput and stability matter. These are measurement principles, not directly reusable VPN selectors.
- PCC Vivace: online adaptation should optimize measured utility and react to changing conditions; its congestion-control implementation is not a server-selection engine.
- Machine-unlearning surveys: deleting raw observations is not enough if derived aggregates, model weights, caches or queued writes still retain their influence.

## Network-context model

Use three separate identities; do not overload one key for every purpose.

### 1. Learning scope

A stable, privacy-preserving category used to retrieve long-term evidence.

- Wi-Fi: installation-local pseudonym of the network plus coarse band (2.4 / 5 / 6 GHz). Two different Wi-Fi networks must not share a local forecast by default. A band change may have a separate sub-context.
- Mobile: carrier/MCC-MNC when reliably available, SIM operator, roaming state and radio generation (LTE / 5G etc.). Unknown operator remains isolated by a local session pseudonym; never pool all unknown operators.
- Ethernet: a stable local pseudonym if safely available; otherwise a conservative generic class with weak transfer.
- Unknown/ambiguous/offline: no negative learning labels and no cross-network reuse.

Do not persist SSID, BSSID, MAC, IMEI, IMSI, cell identifiers, gateway IP or DNS server addresses. Network pseudonyms must be generated locally and must not be reversible from stored learning records.

### 2. Live-session identity

A short-lived identifier for cancelling probes and deciding whether a measurement is still valid. It changes when the active physical route changes, even if the learning scope remains the same. Never use a session ID as the only long-term learning key.

### 3. Global prior

A small, weak prior for server/protocol properties that are genuinely transferable (for example, repeated verified tunnel success). It is not a substitute for local evidence and must never override a fresh local failure or local network-specific measurement.

## Hierarchical evidence model

Maintain evidence at three levels:

1. Global profile/property prior: small transfer weight; only confirmed system-VPN outcomes count as strong positive evidence.
2. Learning-scope evidence: primary source for prediction on the current Wi-Fi/mobile/Ethernet scope.
3. Current-session measurements: highest freshness, but short-lived; use for live route health and change detection.

Transfer rules:

- Exact learning-scope evidence has full weight.
- Similar contexts may contribute a bounded, explicitly smaller prior only when similarity is measured from available coarse attributes.
- Different network classes must not share speed forecasts.
- Proxy-only HTTPS and TCP preflight results must never be treated as full-tunnel speed or verified VPN success.
- A local engine/TUN/WFP/permission failure is not a negative label for the remote server.
- Ambiguous network attribution produces no server-quality training label.

## Search decision model

Treat an action as a (profile fingerprint, protocol, transport) tuple in a particular learning scope.

Predict and track separately:

- probability of establishing a usable system VPN tunnel;
- time-to-connect / time-to-first-verified-HTTPS;
- post-connect goodput (full tunnel only);
- RTT distribution, jitter and packet loss where measured;
- stability / premature disconnect risk;
- resource and data cost of probing;
- uncertainty and age of evidence.

Target a hierarchical contextual-bandit design:

- shared, small global prior for transferable properties;
- scope-specific evidence/posterior for each learning scope;
- bounded exploration for candidates with low exposure;
- local change detection (CUSUM or equivalent) to discount stale estimates after a detected network-regime shift;
- deterministic safety filters for malformed profiles and known local runtime failures.

Do not collapse all outcomes into one opaque score. Selection is constrained and ordered:
1. exclude malformed/unsafe candidates and candidates with a current, attributable hard failure;
2. maximize predicted usable-tunnel probability within the search budget;
3. among sufficiently likely candidates, prefer lower predicted time-to-connect and better stability;
4. optimize full-tunnel goodput for the user's speed target;
5. reserve a small exploration budget for under-tested sources/protocols.

A timeout is weak/inconclusive evidence, not a permanent ban. A failed local engine launch is an infrastructure observation, not a server failure.

## Model evaluation before rollout

Compare on the same recorded observations:

- current selector;
- static baseline (protocol diversity + fresh reachability);
- source-level Beta/UCB baseline;
- contextual model with scope-specific posteriors;
- contextual model plus change detection.

Report separately by platform and learning scope:

- first-attempt usable-tunnel success;
- attempts to usable tunnel;
- time to verified tunnel (median / P90 / P95);
- false exclusions of candidates that could have worked;
- full-tunnel goodput, RTT/jitter/loss and stability;
- probes, bytes and seconds spent before connection;
- prediction calibration and uncertainty coverage.

Use time-ordered evaluation and keep network scopes separated to prevent leakage. Offline replay cannot reveal the counterfactual outcome of candidates never tried; mark such estimates as limited. Then use bounded, paired canary trials in the same network/time window. Do not interrupt a working user tunnel just to explore.

## Learning-data protection

### Data minimization

Never persist raw VPN profiles, credentials, private keys, full server URLs, raw IP endpoints, SSIDs/BSSIDs, cell IDs, DNS addresses, or unfiltered native exception text in the learning store.

Persist only what the model needs:
- coarse network class and locally generated pseudonymous learning-scope ID;
- protocol/transport and minimized server-property tokens;
- timestamp, outcome class, measurement provenance and coarse quality values;
- model/posterior state and bounded diagnostic counters.

The current implementation stores derived feature names such as SNI/domain/source in FeatureStats keys. Replace these with keyed pseudonymous tokens before claiming defense-in-depth privacy. Plain SHA-256 of a profile is pseudonymization, not encryption or guaranteed anonymization; use a per-install secret-backed HMAC for persistent profile/property identifiers.

### Locality and at-rest protection

- Learning remains on-device by default. Do not add telemetry or upload of training observations.
- Use platform-backed encrypted storage (Android Keystore-backed encryption; Windows DPAPI/Credential Manager or an equivalently reviewed protected store). Verify the actual Windows backend and failure behaviour before making a security claim.
- Keep credentials and imported profiles in separate storage namespaces from training data.
- Never put profile strings, credentials, network identifiers or raw learning rows into logs, crash reports, analytics, GitHub issues or release artifacts.
- Treat diagnostic exports as sensitive; redact endpoints, SNI, domains, identifiers and exception details unless the user explicitly chooses a safe export.

### Retention and deletion

- Apply bounded record counts and evidence decay; preserve useful history across ordinary network switches.
- Separate “forget one observation” from “reset all learning”. Removing one observation must recompute affected aggregates/model state or use a replayable event journal; merely deleting the row is insufficient.
- Full reset clears persisted raw observations, model weights, source/property aggregates, search rotation, recovery history, forecasts, health caches, queued writes/timers and in-memory copies.
- Verify reset by reading storage back and restarting the app on both platforms. Imported profiles, credentials and user settings remain untouched unless the user separately requests their deletion.

## Audit findings in the current branch

These are code-inspection findings, not claims about runtime behaviour:

1. NetworkContext.environmentKey currently combines learning identity and live-session fallback. Split these concepts so caches can remain session-strict while learning can survive reconnects.
2. **Resolved in the current implementation:** AdaptiveSelector now keeps bounded per-learning-scope NeuralModel instances plus a deliberately weak shared prior (capped at 15% of the neural component). The local model is trained only from outcomes in its own scope. This is scope-aware, but it is still a compact online neural ranker rather than a validated contextual-bandit posterior; its benefit and calibration remain unproven.
3. SourceReliability scopes mobile by carrier/SIM/roaming but pools all Wi-Fi into the literal wifi scope. This conflicts with separate Wi-Fi forecasts.
4. AdaptiveSelector.speedForecast correctly limits speed evidence to the exact current environment key and verified/usable full-tunnel samples. Preserve this guard.
5. FeatureStats is keyed by environmentKey, but persists feature labels including SNI/domain/source in its JSON keys. Replace these with keyed tokens.
6. profileId and recovery profile/network IDs currently use unsalted SHA-256. These hashes should be replaced with secret-keyed pseudonyms; hashing alone is not data encryption.
7. ContextualSearchPlanner reserves a small exploration slot and uses source exposure, but it is not a contextual bandit and has no explicit change detector.
8. Android network identity hashes a link fingerprint with an installation salt and does not read SSID/MAC/IMEI/cell ID. Preserve this privacy property; review mobile identity inputs and Windows network-scope implementation separately.
9. ProfileStore.clearLearningData currently clears four secure-storage keys. The full inventory must also include every learning field inside network.lab.v1 (features, rotation, recovery history, search metrics, DPI/network analyses, policy cache) and every in-memory/pending copy. The user-facing reset must not delete imported profiles or credentials.
10. The learning pipeline inspected here writes local stores and does not show a training-data upload path. Re-audit all networking/diagnostics paths before making a product-wide “never uploaded” guarantee.

## Implementation sequence

1. Add explicit learningScopeKey and sessionKey semantics, with tests for two Wi-Fi networks, 2.4/5/6 GHz, different mobile operators, roaming, unknown operator and route changes.
2. Make AdaptiveSelector, FeatureStats, SourceReliability, recovery history and speed forecasts use the same scope contract, with a deliberately weak global prior.
3. Replace shared-only neural ranking with a scope-aware, calibrated and testable posterior/model. Keep the current selector as baseline until offline comparison demonstrates improvement.
4. Add change detection and bounded exploration only after replay tests.
5. Replace persisted profile/property identifiers with keyed pseudonyms and verify Android/Windows protected-storage implementations.
6. Add deletion tests for individual observations and full reset, including restart and pending-write races.
7. Run Android and Windows CI, then bounded real-network trials. Do not label 1.1.1 complete before artifacts and device tests pass.


## Re-audit of implementation on 2026-12-27

This addendum supersedes any earlier audit statements below where the implementation has since changed. Findings are based on the branch source at commit 59ff310e76319ab5b37bc3b2463d366244490766; they are code-inspection results, not physical-device validation.

### Findings corrected by subsequent implementation

1. **Scoped neural models now exist.** `AdaptiveSelector` maintains `scopeModels` keyed by `NetworkContext.sourceLearningScope`. Wi-Fi scopes include the installation-local history fingerprint and band; mobile scopes include carrier, SIM and roaming, with unknown operators session-isolated. Each contextual observation now also updates the shared neural prior slowly (one step at rate 0.02); its contribution in scoring is capped at 15%, while the scope model remains the primary learned model. This corrects the earlier statement that there is only one shared model. It is still a heuristic hierarchical model, not a validated contextual bandit.
2. **Source reliability is no longer pooled into one Wi-Fi bucket.** Current keys use `sourceLearningScope`; old version-1 pooled Wi-Fi evidence is retained only as a 15%-weighted warm-start prior and does not count as local exposure. Mobile source reliability remains separated by carrier/SIM/roaming.
3. **Candidate ordering now preserves AI-ranked protocol priority while spreading distinct endpoints first.** Alternate profiles for the same protocol+host+port are retained and tried after first representatives; no profiles are deleted by this ordering change.
4. **Recovery health sweeps now use six-candidate batches** and stop after the first batch with verified HTTPS results. One Android PR-triggered run failed the regression assertion `Recovery kept probing after successful batch`; a rerun of that exact job on the same commit passed. Treat this as a flaky/unexplained test observation, not proof that the behavior is perfectly deterministic. Keep the regression test and capture batch/result counts if it recurs.

### Remaining scope and retention caveats

- `sourceLearningScope` is a distinct source/model scope, but `environmentKey` still combines network attributes with `historyKey ?? session` and is used by speed forecasts and several history/recovery records. When a stable `historyKey` is unavailable, the source/model scope also falls back to the session identifier. Therefore the design goal of a fully explicit durable `learningScopeKey` versus transient `sessionKey` is only partially implemented; verify every platform's history-key availability and route-change semantics.
- Adaptive neural models and feature statistics retain at most 32 scopes. This is bounded LRU retention, not a permanent archive. A new network scope beyond the limit can evict an older one. This remains a product decision/blocker against the requirement to preserve long-term learning; do not silently clear the store or describe this as unlimited retention.
- The shared prior receives all contextual labels, but its scoring weight is capped at 15%. That reduces but does not eliminate negative transfer. Evaluate it against a no-transfer baseline using chronological replay and per-scope calibration before tuning the weight.
- There is still no explicit CUSUM/change detector. Time decay and current-session checks are not equivalent to detecting and localizing a network-regime shift.

### Privacy and reset status

- Feature-stat labels are currently stored as plain SHA-256 fingerprints with a retained feature-type prefix. Profile identifiers also use unsalted SHA-256. These are pseudonyms, not encryption or keyed HMAC; low-entropy values may be dictionary-tested. A per-install secret-backed HMAC remains a hardening task.
- Learning data is stored through `FlutterSecureStorage`, but the actual Windows storage backend and its protection/failure semantics have not yet been verified. Do not claim DPAPI-backed protection until that is inspected and tested.
- The full reset path coordinates pending timers/writes and clears the four learning stores plus in-memory selector, feature, protocol-health and search state while retaining user preferences. This is stronger than the earlier partial-reset finding. Still required: restart/read-back tests on Android and Windows, and an inventory confirming no derived cache or pending writer survives. There is no separate “forget one observation and recompute” workflow.
- Inspection of the learning pipeline found local persistence and no obvious training upload, but this is not a product-wide proof that no diagnostics or other networking path can transmit related data.

### CI evidence and release gate (2026-12-27)

- Exact branch head: `59ff310e76319ab5b37bc3b2463d366244490766`.
- Android push workflow run `52073527496` passed and produced `quiet-vpn-android-apk` (artifact `17960789653`, 54,116,506 bytes).
- Windows push workflow run `52073527474` passed and produced `quiet-vpn-windows-installer` (artifact `17962300405`, 48,481,383 bytes).
- Android PR workflow run `52073532442` initially failed only in the recovery batch regression assertion; rerun job `161022861563` passed on the same commit. The independent pass does not erase the first failure; keep this behavior under observation.
- These are Actions artifacts, not a published GitHub Release. CI does not validate real operator paths, physical tunnel stability, Windows IPv6 route policy, TCP reset recovery on a live socket, Smart Idle handover, or real traffic counters.
- AmneziaWG native compilation was skipped on the latest Android workflow because a cached build was used; independently verify the packaged engine/version and perform a fresh native build before claiming a clean native rebuild.
- No APK publication or PR merge should occur until physical Android and Windows tests, learning persistence/read-back, and the remaining Xray/runtime checks are completed.


### Platform parity finding: Windows Wi-Fi band metadata

- Android `NetworkSnapshot` supplies `wifiMhz` from the selected `WifiInfo`; `NetworkContext.wifiBand` maps this to 2.4 / 5 / 6 GHz. Its `historyKey` is a per-install salted hash of the Wi-Fi network ID and a link fingerprint (gateway, IPv4 DNS and prefix), with no SSID/MAC persistence.
- Windows `platform_templates/windows/network.ps1` currently returns the physical adapter type and a SHA-256 hash of adapter GUID + connection-profile name as `session`, but does not return `wifiMhz` or an equivalent band value. Therefore Windows Wi-Fi scopes currently resolve to band 0 and cannot distinguish 2.4 GHz from 5 GHz on the same saved profile.
- Windows does have a repeatable profile-level scope, but it is not the same identity design as Android's per-install salted fingerprint. The raw profile name is not returned to Dart or persisted in the learning record; however, the unsalted local hash is not a keyed pseudonym.
- This is a confirmed cross-platform parity gap. Do not describe Wi-Fi band-specific learning as complete on Windows until the active interface's band is obtained robustly (without parsing localized display labels or persisting SSID/BSSID) and covered by tests. If the band cannot be determined, keep the scope explicitly unknown rather than guessing from link speed.
- The Windows tunnel counter path uses `Get-NetAdapterStatistics` on the selected VPN adapter and reports cumulative `ReceivedBytes` / `SentBytes`. The Android Xray path consumes native traffic events and the WireGuard path reads native counters. The common rate calculation has unit coverage, but actual adapter/engine counter correctness still needs live upload/download verification on both platforms.


### Follow-up implementation: Windows Wi-Fi channel metadata

- Added a Windows Native WLAN API helper in `platform_templates/windows/network.ps1`. It enumerates WLAN interfaces, matches the active physical adapter GUID and queries `wlan_intf_opcode_channel_number` through `WlanQueryInterface`; the channel is converted to a center-frequency estimate and passed as `wifiMhz` in the network snapshot.
- Added a PowerShell `-Operation check` self-test for representative 2.4 GHz and 5 GHz channel mappings, unknown channels, and native WLAN binding initialization. The Windows workflow now invokes this check before the Flutter tests.
- This is intentionally conservative for Windows 11 / 6-GHz-capable systems: channel numbers overlap across bands, so the helper returns unknown rather than guessing. The current Windows 10 target can distinguish common 2.4/5 GHz channel ranges. A physical Windows 10 test and CI result are still required before calling this closed.


### Windows IPv6 gateway and cleanup consistency

- The Windows Xray TUN config uses `3fff::1/126` as a synthetic local gateway, following the fallback approach described in Xray PR #7656. This is the RFC 9637 documentation prefix, not a public IPv6 allocation. RFC 9637 says it must not be used for actual traffic or routed production connectivity; it must remain an adapter-local synthetic gateway and must never be used as a remote endpoint or leak onto the physical interface. See https://www.rfc-editor.org/rfc/rfc9637.html and https://github.com/XTLS/Xray-core/pull/7656.
- The app's cleanup script previously removed only the former `fd7a:115c:a1e0::1` address, while the app config had moved to `3fff::1`. Updated cleanup now removes both the current gateway and the legacy address, and both Windows Xray/reserve smoke fixtures use `3fff::1/126`. Cleanup still verifies that no owned TUN address or default/split route remains.
- The Windows smoke test now snapshots VPN-adapter counters before and after a bound DNS/HTTPS/download probe and fails if neither ReceivedBytes nor SentBytes increases. This gives CI an integration check for the Xray adapter counters; it does not yet verify the UI's displayed rate or the AmneziaWG counter path.
- Latest source changes are on branch head `053e9ec6aa3ca3be2049db1edd0ab002ebecc6ee`; Windows and Android CI are pending at the time of this addendum. Do not treat the previous successful artifacts as containing these changes.


### Remaining Windows mobile-network scope limitation

- The Windows network snapshot currently classifies WWAN from `NdisPhysicalMedium`, but does not expose a trustworthy MCC/MNC, active SIM operator, or roaming flag. `NetworkContext.mobileOperator` is therefore null on this path and `sourceLearningScope` falls back to a session-isolated unknown-mobile key.
- Do not infer the carrier from the Windows connection-profile display name or adapter description; these are user/driver-controlled labels and could merge unrelated operators or networks.
- Android has a separate active-data-subscription reader and uses operator/SIM/roaming metadata. Windows needs a reviewed Mobile Broadband API/WWAN source (or a user-confirmed carrier mapping) before it can share the same wider mobile learning pool. Until then, isolated unknown-mobile learning is safer than cross-carrier contamination.


### Follow-up: Windows network fingerprint when profile names are absent

- The persisted Windows learning/session fingerprint includes the adapter GUID, connection-profile name (if present), sorted IPv4/IPv6 default gateways, DNS server addresses and IP prefix lengths before hashing. It is intentionally unchanged for existing learning-data compatibility.
- A separate live `connectionIdentity` is used only for cancellation checks. On Ethernet it hashes adapter GUID + sorted default gateways + IP prefix lengths, omitting DNS/profile values that Windows may refresh while the physical route remains unchanged. Wi-Fi retains its fuller fingerprint so different saved wireless networks remain distinguishable.
- The Windows `-Operation check` self-test verifies deterministic Wi-Fi/Ethernet fingerprints and the exact deterministic Wintun instance ID used by guarded adapter recovery.
- Both values are unsalted local SHA-256 pseudonyms, not HMAC or encryption. They are link fingerprints, not perfect identities; per-install secret-backed HMAC remains a privacy hardening task.


### Windows secure-storage dependency audit

- `pubspec.lock` pins `flutter_secure_storage_windows 3.1.2`. Its versioned changelog states that v2.0.0 moved storage from direct Windows Credential Manager entries to encrypted files; 3.1.2 is downstream of that change. See https://pub.dev/packages/flutter_secure_storage_windows/versions/3.1.2/changelog.
- Therefore the Windows learning stores are not simply “stored in Credential Manager”. The package's current documentation describes AES-GCM file encryption with a key managed through Credential Manager, but that is current/latest documentation and must not automatically be projected onto the locked 3.1.2 implementation without inspecting that exact source and its ACL/key lifecycle.
- Do not claim DPAPI-backed encryption or user/machine binding yet. The remaining audit is to inspect the exact 3.1.2 Windows source, determine where the encryption key is stored/protected, verify file ACLs and behavior across user accounts, and test recovery after app update/reinstall.


### Follow-up audit and corrections (2026-12-27, post-1.1.1 candidate)

1. **Historical-first priority is now learning-scope-bound.** The previous `workedBefore()` path accepted any verified journal/proven record for a profile, regardless of network. That incorrectly promoted a Wi-Fi success to the historical-first queue on mobile or another Wi-Fi. New records carry a one-way SHA-256 token of `sourceLearningScope`; historical priority requires a matching scope. A reconnect on the same stable Wi-Fi fingerprint/band or known mobile carrier/SIM/roaming scope retains its proof. A different scope may still contribute the deliberately weak `experienceScore()` prior, but never a “worked here” priority. Legacy records without a scope token are accepted only for the exact old environment key. This token is pseudonymization, not keyed HMAC.
2. **Feature learning now reads and writes the same durable scope.** The view model had written property and endpoint observations under `sourceLearningScope` but scored them under `environmentKey`. This made part of the stored evidence unavailable after reconnect/session changes. Both feature scoring and endpoint recording now use `sourceLearningScope`; direct network/DPI/session diagnostics remain on their stricter environment/session keys.
3. **Candidate rotation now marks only candidates that reach the probe core.** The candidate lab previously called the attempt callback before profile parsing and DNS resolution. Malformed profiles and transient DNS failures could therefore consume search rotation despite never reaching Xray. The callback now receives only successfully parsed/resolved candidates immediately before core startup, preserving their original queue order despite concurrent DNS resolution. The integration self-test asserts malformed/DNS-failed candidates do not consume rotation.
4. These are source-level corrections plus deterministic tests. They do not prove operator reachability or real tunnel success. Re-run Android and Windows CI on the exact final commit and perform physical Android/Windows tunnel tests before release.


### Retention adjustment (2026-12-27)

- Increased the per-install retained scope budget from 32 to 128 for the neural selector and feature statistics, and increased source-reliability slots from 192 to 4,096. This reduces routine eviction for users with several Wi-Fi networks and mobile-carrier scopes while remaining bounded.
- Added a regression test that trains 40 distinct Wi-Fi scopes, serializes/restores the selector, and confirms the oldest scope still has a local model.
- This is not an unlimited archive: after 128 neural/feature scopes or 4,096 source-scope entries, least-recently-used entries can still be pruned. The release notes must state this accurately; a future encrypted export/archive design is still needed if indefinite history is required.


### Exact Windows secure-storage source audit (2026-12-27)

The locked dependency is flutter_secure_storage_windows 3.1.2. The corresponding upstream flutter_secure_storage v9.2.4 tag declares that Windows dependency and exposes its exact source:

- Dart implementation: https://github.com/juliansteenbakker/flutter_secure_storage/blob/v9.2.4/flutter_secure_storage_windows/lib/src/flutter_secure_storage_windows_ffi.dart
- Legacy native implementation: https://github.com/juliansteenbakker/flutter_secure_storage/blob/v9.2.4/flutter_secure_storage_windows/windows/flutter_secure_storage_windows_plugin.cpp

Findings from the exact source, not the current/latest package documentation:

1. New/default storage uses DpapiJsonFileMapStorage. It serializes the key/value map to flutter_secure_storage.dat under path_provider's application-support directory.
2. The file payload is protected/unprotected with Windows CryptProtectData / CryptUnprotectData. The call passes dwFlags=0, no optional entropy and no prompt structure. It does not set CRYPTPROTECT_LOCAL_MACHINE, so this is the normal DPAPI user scope, not machine-scope encryption.
3. The plugin does not explicitly set a custom file ACL in this path; file and parent-directory access therefore rely on the Windows defaults/inherited ACLs of the application-support directory. A physical ACL inspection remains necessary before making a strict filesystem-access claim.
4. The C++ Credential Manager implementation remains as a backward-compatibility reader/writer. The Dart adapter defaults useBackwardCompatibility to true, migrates legacy values into the DPAPI file and removes old entries. The old native path creates a 16-byte AES key in Credential Manager with CRED_PERSIST_LOCAL_MACHINE; this is migration compatibility, not the normal new-write path.
5. The DPAPI file is encrypted at rest for the current Windows user, but the plugin adds no separate app-specific entropy or keyed HMAC to the learning identifiers. DPAPI does not fix the unsalted SHA-256 pseudonymization issue in the application data model.

This closes the uncertainty about whether new 3.1.2 writes use DPAPI: source inspection confirms that they do. Remaining validation: inspect the actual installed file path/ACL on Windows 10, test read/write after app upgrade and under a different Windows account, and verify learning reset removes the DPAPI file contents without deleting imported profiles.


### Xray upstream issue applicability review (2026-12-27)

- **#7649 (readv/TCP reset):** upstream PR is merged, but the app's pinned Xray commit predates that merge. The targeted Windows readv error patch is kept against the pinned source; a live Windows TCP-reset/reconnect test remains required.
- **#7656 (Windows RFC 6724 IPv6 preference):** upstream PR was closed without merge. Quiet VPN explicitly supplies the adapter-local synthetic gateway 3fff::1/126 (RFC 9637 documentation prefix) rather than a ULA gateway or no IPv6 gateway. This addresses the PR's no-global-scope-gateway case for the app's current configuration. The PR's optional per-/128 prefix-policy branch for ULA-only gateways is not ported because the app does not configure a ULA gateway. The synthetic documentation prefix must remain local to the VPN adapter and must never be routed as a remote/public destination. Physical dual-stack Windows testing is still mandatory.
- **#7666 (Burst Observatory metrics):** upstream PR remains open and fixes Xray's burst-observatory timestamps and failed-burst /debug/vars reporting. Quiet VPN currently has no burstObservatory config, no /debug/vars consumer, and no Xray balancer driven by this observer; the app's selection uses its own CandidateLab and verified system-tunnel measurements. Porting the metrics-only patch without adding a consumer would not change Quiet VPN's server selection, so it is intentionally not copied into the pinned engine. If Xray observatory becomes a measurement source later, port the patch and its regression tests together against the then-pinned Xray source.
- These upstream statuses are not release test results. References: https://github.com/XTLS/Xray-core/pull/7649, https://github.com/XTLS/Xray-core/pull/7656, https://github.com/XTLS/Xray-core/pull/7666.

### Candidate-rotation correction

The candidate-lab attempt callback now runs only after the native candidate core has successfully accepted the validated/resolved configuration. Malformed profiles, DNS failures and local core-start failures do not consume the server's search-rotation slot. The callback batch is sorted back to the original queue order after parallel DNS resolution. Deterministic integration coverage checks each of these cases.


### Quick-search budget and preflight failure fallback

The 15-second quick-search deadline is shared across the whole attempt sequence. Proxy-only first-win screening is capped at four seconds; this reserves roughly ten seconds for two five-second full-tunnel attempts. The candidate lab's quick DNS timeout is two seconds and its native candidate-core startup is bounded by the remaining screening budget. A candidate-core startup timeout is reported as a local screening failure and returns control to the original AI-ranked tunnel queue; it no longer throws an error that aborts the whole quick search. This is separate from the per-candidate full-tunnel verification, which remains authoritative.


### Persisted scope-key privacy correction

Neural scope-model map keys are now SHA-256 tokens of sourceLearningScope rather than raw strings. This prevents mobile operator/SIM codes from being stored directly as map keys. Version-5 stores created by earlier builds may contain raw scope strings; decode migrates them to the same SHA-256 key before the next save, preserving their weights. A regression test verifies that a mobile scope such as MCC/MNC metadata is absent from newly encoded selector data and that a legacy raw key restores into the same local model. This remains pseudonymization, not keyed HMAC or encryption; the application still has an HMAC hardening task.


### Per-network cache key privacy correction

The same one-way persisted-key function is now applied to the DPI cache, network-analysis cache and protocol-health snapshot. Their serialized map keys and inner networkKey/key fields contain SHA-256 tokens of environmentKey; the raw key is reconstructed only in memory after matching the current network. Older raw-key entries are migrated on load, preserving their measurements. This closes the remaining direct mobile operator/SIM-code exposure found in network.lab.v1 and protocol.health.v1. The identifiers remain pseudonymous rather than secret-backed; HMAC and physical file/ACL inspection remain separate hardening tasks.

### Retention audit update (2026-12-27)

A second pass over the current branch found that the implementation is no longer using the earlier 32-scope cap. The current limits are:

- AdaptiveSelector.scopeModelLimit = 128. When a 129th distinct learning scope is created, _modelFor() removes the least-recently-used scope model. The JSON decoder also retains only the newest 128 entries if an oversized map is encountered.
- FeatureStats.maxNetworks = 128 and maxFeaturesPerNetwork = 300. _prune() removes oldest feature rows and, when there are more than 128 network buckets, removes the least recently updated network bucket.
- The diagnostic journal is bounded to 1,000 rows and the proven-profile map to 800 profile fingerprints (up to three context proofs per profile).

These caps bound memory and secure-storage growth, but they are lossy retention policies. The scoped model weights are not fully reconstructible from the bounded diagnostic journal after eviction. FeatureStats aggregates removed by pruning are also not recoverable. This is not a data-loss event for ordinary switching between a small number of known Wi-Fi/mobile scopes, but it means the implementation cannot promise indefinite preservation of every historical scope.

Release follow-up:
1. Do not silently describe the current policy as history is never deleted. State the bounded retention explicitly until an archive/compaction design is implemented.
2. Before increasing limits, measure serialized selector.v2 and network.lab.v1 size on a realistic device; blindly raising caps can cause slow writes and storage pressure.
3. Preferred design: retain durable per-scope summaries (small sufficient statistics / model checkpoints) separately from the short diagnostic journal, with explicit versioning, integrity checks, migration tests and an opt-in export/import backup. Eviction may discard only reconstructible diagnostic detail, never the only copy of a trained scope model.
4. Add tests that exceed each configured cap, verify which information survives restart, and prove that resetLearning clears every archive/checkpoint while leaving imported profiles and credentials intact.
5. The app currently has no user-facing export/import path for learning data. Because Android signing continuity is unresolved, do not use a clean reinstall as a migration strategy.


## Dependency and platform audit — 2027-01-02

The official WireGuard installation page currently lists the Windows client as 1.1.1 and the Android app as 1.0.20260315. These are upstream client versions, not evidence that Quiet VPN's bundled/native integration uses the same code or that an update is compatible with this repository.

Before changing an embedded WireGuard/AWG component, record and verify separately for Android and Windows:
- upstream project and exact commit/tag;
- artifact URL and SHA-256 (and signature where provided);
- ABI/architecture and minimum OS/API;
- licensing and redistribution terms;
- tunnel startup, handshake, route/DNS behavior, network handover and teardown tests.

For Windows, the official WireGuard project describes WireGuardNT as the driver used by its client. Quiet VPN must not assume that updating the standalone WireGuard application updates its own Wintun/AWG/Xray path. Keep engine identity explicit in diagnostics.

Source checked 2027-01-02: https://www.wireguard.com/install/ (official platform installation matrix). The page lists Windows 1.1.1 and Android 1.0.20260315. This is a dependency-audit observation, not a recommendation to upgrade or a claim of Quiet VPN protocol compatibility.
