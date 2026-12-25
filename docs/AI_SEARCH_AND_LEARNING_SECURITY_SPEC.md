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
2. AdaptiveSelector has a single NeuralModel trained across all networks. Context features are inputs, but model weights are shared; this is not yet a truly scope-specific predictor.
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
