# WireGuard / AmneziaWG embedding, 0.5.2

The Android application embeds the pinned official AmneziaWG tunnel library.
Plain WireGuard profiles use the same engine with masking parameters absent.
The profile importer now preserves the newer fields supported by this pinned
engine, including HeaderProtectionKey. It does not convert subscription keys
or silently strip unknown protocol settings.

## Lifecycle changes

- Parse configurations before loading JNI or opening a tunnel.
- Catch native linkage failures and ordinary backend exceptions at the worker
  boundary; report sanitized errors without profile contents or private keys.
- Serialize backend operations and deliver status on Android's main thread.
- Confirm connected only on the backend handshake callback; the ViewModel still
  requires its subsequent HTTPS check. Ignore handshake callbacks from a stopped
  session. A failed stop is not reported as disconnected.
- Clean up failed startup and allow retry when cleanup succeeds.
- Cancel pending permission requests when their Flutter Activity detaches.
- Start the upstream VPN service as a foreground service, with a notification
  and specialUse declaration. Do not restart it without an in-memory profile.

The source patch is in tools/build_awg.py. The upstream commit remains
ff15093bf3856fea0947923474870b86efb682f0; the binary cache is versioned for this patch.

## Checks and their scope

WgSessionTest uses the real native-library Java configuration parser and a
controlled backend adapter for handshake/error/stop scenarios. It also creates
the actual patched Android service notification under Robolectric API 34.
It does not exercise a real TUN device, JNI handshake, public server, network
handover, Doze, or DNS/IPv6 leak protection. No real-device tunnel success is
claimed without those tests and a valid server configuration.

## Where configurations come from

Quiet VPN does not possess a pool of authorized WireGuard/AmneziaWG accounts.
The public VPN Gate catalog supplies OpenVPN profiles only.

- Proton VPN documents downloading WireGuard configurations from the user's
  account: https://protonvpn.com/support/wireguard-configurations
- Amnezia documents exporting a self-hosted server's .conf for its native client:
  https://docs.amnezia.org/documentation/instructions/use-amneziawg-app/
- Amnezia Free creation is documented inside AmneziaVPN; this is not an anonymous
  public configuration catalog integrated into Quiet VPN:
  https://docs.amnezia.org/documentation/instructions/connect-amfree/

Do not commit private client keys to the repository or distribute one user's
configuration as a shared public server catalog. The UI links to these sources;
configuration issuance and account authentication remain provider-managed.


## In-place peer reconfiguration

For a connected Android WireGuard/AmneziaWG tunnel, Quiet VPN now uses the
patched JNI entry point `awgSetConfig` to call `device.IpcSet` on the existing
userspace device. This updates peer/interface settings without calling
`GoBackend.setState(UP)`, which would tear down and recreate the VPN service
and its TUN descriptor.

The Java backend resolves new peer endpoints before applying the update and
keeps the last committed `Config`. It permits in-place changes only when the
Android `VpnService.Builder` configuration is unchanged: interface addresses,
DNS/search domains, app exclusions/inclusions, MTU, peer count and AllowedIPs
must match. Those settings define routes and interface state outside the
userspace device; changing them requires rebuilding the TUN and is rejected.
If the new IPC configuration is rejected, or the updated sockets cannot be
protected, it attempts to apply the previous configuration before returning an error.
The Flutter engine then verifies HTTPS through Android's actual system VPN
network. If verification fails, Smart Idle reapplies the previous profile and
verifies it again.

This is a same-engine WireGuard/AmneziaWG peer update. It does not provide
VLESS/Shadowsocks-to-WireGuard migration or lossless TCP-session migration.
Real-device handshake, DNS, IPv4/IPv6 and rollback tests are still required
before declaring the path production-verified.
