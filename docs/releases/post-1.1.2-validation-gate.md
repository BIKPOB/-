# Quiet VPN — validation gate after the 1.1.2 release

Date: 2027-01-01

## Integrated changes

The current `main` includes:

- PR #23: profile outcome history is applied only within the exact durable learning scope. A success on another Wi-Fi network or mobile scope does not raise the profile's local experience score.
- PR #18: guarded Windows Xray/Wintun collision recovery and a separate live Ethernet route identity. Persisted learning identity remains compatible with existing data.

These changes are source-integrated, not yet a new release artifact.

## Required verification on the exact main commit

1. Android: `flutter analyze`, `flutter test`, bounded candidate-lab/cancellation tests, release APK build, native WireGuard/browser integration, APK signature and antivirus checks.
2. Windows: `flutter analyze`, `flutter test`, WLAN helper self-test, pinned Xray build/config checks, proxy lab, WFP/reserve/bypass/TUN lifecycle tests and installer build/extraction.
3. Compare the Android and Windows `SOURCE_COMMIT.txt` values. They must identify the same source commit.
4. Keep the quick-search global budget at 15 seconds. Do not increase per-candidate timeouts to mask connection-engine failures.

## Required device validation

CI cannot prove that a real Windows 10 installation releases a stale Wintun device. Before declaring the Windows recovery validated, test repeated VLESS and Shadowsocks connect/disconnect, force-stop Xray during startup, verify the one-time recovery, then repeat quick and deep search. Confirm that AmneziaWG and physical adapters are untouched.

On Android, test Wi-Fi and mobile separately, including network handover, reconnect, and learning persistence. Confirm that learning from one Wi-Fi network does not improve ranking on another network without local evidence.

## AI selector evaluation gate

Do not select a new model by theoretical appeal or a single aggregate success rate. Compare the current neural selector, a scope-local recency baseline, LinUCB, contextual Thompson Sampling, and a discounted/change-aware variant using chronological replay and paired field trials.

Report first-attempt verified tunnel success, time-to-first-verified-tunnel, P50/P90 search duration, failed or censored attempts, stability, throughput, and calibration (Brier score or log loss). Stratify by Android/Windows and Wi-Fi/mobile. Keep candidate ordering randomized within comparable time windows, and never interrupt a working tunnel for an experiment.

## Release boundary

The existing public v1.1.2 assets were built from an earlier source commit and do not include the two integrations above. Do not overwrite or relabel those assets as if they contained the new source. Publish a new release only after exact-commit CI and the required physical checks have been reviewed.
