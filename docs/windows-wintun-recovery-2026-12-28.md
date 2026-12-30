# Windows 10: Wintun recovery and search identity

Date: 2026-12-28

## Evidence from the reported session

The user's Windows 10 Pro diagnostic contains repeated Xray exit code `-1` events classified as `VPN-адаптер или ресурс уже существует`. This is a local Windows TUN startup failure, not a negative VLESS server result. The same failure can affect every remote profile because all VLESS/Shadowsocks profiles share the local `QuietVPN-Xray` Wintun adapter.

The pinned Xray source used by Quiet VPN (`c77a4d0e4932a53f3eeafafdfef877b56fd660ad`) first calls `wintun.OpenAdapter(name)`, then falls back to `wintun.CreateAdapter(name, ...)`. If Windows retains a hidden/stale device instance that cannot be opened but still occupies the deterministic device identity, creation can fail with `ERROR_ALREADY_EXISTS`. See:
- [Pinned Xray Windows TUN implementation](https://github.com/XTLS/Xray-core/blob/c77a4d0e4932a53f3eeafafdfef877b56fd660ad/proxy/tun/tun_windows.go)
- [Xray issue #6780: reuse of an existing Wintun adapter](https://github.com/XTLS/Xray-core/issues/6780)
- [v2rayN issue #9486: orphaned Wintun device identity](https://github.com/2dust/v2rayN/issues/9486)

## Implemented guarded recovery

- Recovery is triggered only when the captured Xray log contains both a Wintun marker and the Windows already-exists error (or `0x000000B7`).
- It checks that no Xray process from this installation is still running.
- It derives the exact `SWD\\Wintun\\{GUID}` instance ID from the configured `QuietVPN-Xray` adapter name (the same MD5-to-GUID derivation used by the pinned Xray source).
- It removes only that one device instance with Windows PnP tooling, waits for the adapter/device to disappear, and retries Xray startup once.
- It never removes `QuietVPN-AWG`, physical adapters, or arbitrary Wintun devices. If the owner process is still alive or removal cannot be verified, recovery fails closed.
- Xray stdout/stderr are drained before the next attempt so late startup/close diagnostics are not lost.

## Ethernet search identity

Windows previously used adapter GUID + profile name + gateways + DNS + prefixes as a single key for both learning and cancellation. Windows may refresh the Ethernet profile/DNS metadata while the same physical route remains active, which can cause the search to stop before it attempts a server.

The update keeps the legacy `session` key byte-for-byte unchanged for existing learned data and adds a separate live `connectionIdentity` for cancellation checks. On Ethernet this uses adapter GUID + sorted default gateways + IP prefix lengths; a gateway/prefix change still cancels the search. Wi-Fi retains its fuller fingerprint so distinct wireless networks remain isolated. Only short hashes are emitted in diagnostics.

## Search budget and remaining validation

The global quick-search deadline and per-candidate timing are unchanged. Deep search now records the actual queue length, each attempt duration and remaining stage budget. This makes it possible to tell whether a seven-candidate run was caused by local TUN startup, long candidate checks, or the 12-minute overall deadline without guessing.

CI can validate PowerShell syntax/self-tests and code paths, but it cannot prove that Windows 10 on the user's PC has released a stale Wintun device. Physical validation is still required:
1. Connect/disconnect the same VLESS profile repeatedly.
2. Force-stop Xray during startup, then reconnect and verify the one-time guarded recovery.
3. Confirm Shadowsocks still starts through the same adapter.
4. Run quick and deep search and inspect the new queue/timing/network-identity diagnostics.

No server is marked bad for a local Wintun startup failure. No learning store is reset.
