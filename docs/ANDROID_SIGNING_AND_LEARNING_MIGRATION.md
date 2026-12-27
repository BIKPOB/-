# Android signing continuity and AI-learning migration

Status: permanent-signing wiring is implemented and validated by Android CI on the working branch. Production signing is still gated on owner-generated key material and protected GitHub Actions secrets. The user explicitly accepts a one-time clean install and loss of old local learning data; an encrypted learning archive remains a follow-up portability feature, not a blocker for this one-time transition.

## Decision

Use both mechanisms, for different purposes:

1. Establish one permanent Android release keystore for every future release. Store it only in protected GitHub Actions secrets; never commit the keystore or passwords. All future APKs must be signed with the same certificate. A debug key is not a release-signing strategy.
2. Add an explicit, user-controlled encrypted learning backup/restore archive. This is a portability and disaster-recovery feature, not a substitute for stable signing.

A new permanent key only enables in-place updates for installations already signed by that same key. It cannot update APKs signed with a different certificate.

## Critical limitation for the currently installed APK

The installed historical APKs were signed with ephemeral CI debug certificates. The candidate's signer differs from both the old 0.7.9 APK and the earlier 1.1.1 CI artifact. If the private key that signed the actual installed APK is unavailable, Android will reject an in-place update.

The current app has no user-facing learning export. Its learning records are stored in FlutterSecureStorage and Android backup is disabled. A newly installed app cannot read the old app's private sandbox. Therefore a backup feature added only to the new, differently signed APK cannot export data from the old installation.

Before a clean install, one of these must be true:
- the exact original signing key for the installed APK is recovered and the bridge build is signed with it; or
- the old installation already has a separately accessible export/backup path (not found in the current source audit); or
- the user explicitly accepts losing the old local learning data.

Do not imply that installing a second app with a different package name can read the original app's secure storage; Android sandboxing prevents that.

## Learning archive format (proposed)

- User explicitly chooses Export learning data and supplies a passphrase.
- Archive contains only the versioned learning state: selector model and per-scope models, bounded journal/proofs, network lab, attempts, protocol health and schema metadata.
- Do not include authentication credentials, private imported profile links, or raw secrets by default. Offer a separate explicit encrypted profile export only if later required.
- Encrypt with an authenticated modern AEAD (AES-256-GCM or ChaCha20-Poly1305) using a password-based KDF with a random salt and calibrated work factor. Use a cryptographically secure random nonce. Never use a plain hash as encryption or integrity protection.
- Include format version, app schema version, creation timestamp, KDF parameters, salt, nonce and ciphertext. Authenticate the header as associated data.
- Import must decrypt and authenticate fully, validate all schemas and bounds, and stage all records before writing. Reject unsupported versions, malformed numbers, oversized maps and truncated archives without changing current state.
- Show a preview (scope count, sample count, archive date) before restore. Default to merge by stable scope token, with explicit replace as a separate destructive action.
- Write to temporary versioned keys, read back and validate, then atomically switch a small active-generation pointer. Retain the previous generation until successful validation.
- Never silently evict a trained scope because the import exceeds the current 128-scope cap. Import should either preserve archived scopes in a durable archive/checkpoint store or clearly report the exact capacity conflict and leave current data untouched.
- Add schema migrations and round-trip tests across at least two app versions, corruption/tamper tests, wrong-passphrase tests, partial-write/restart tests, and tests proving imported profiles/credentials are unaffected.

## Permanent release signing

Generate the key once on a trusted local computer; do not send the private keystore or passwords in chat and do not commit them:

```powershell
keytool -genkeypair -v -keystore quiet-vpn-release.jks -storetype JKS -keyalg RSA -keysize 4096 -validity 10000 -alias quiet-vpn
keytool -list -v -keystore quiet-vpn-release.jks -alias quiet-vpn
[Convert]::ToBase64String([IO.File]::ReadAllBytes((Resolve-Path .\\quiet-vpn-release.jks))) | Set-Clipboard
```

Record the certificate SHA-256 fingerprint from `keytool -list -v`. Configure these protected repository Actions secrets: `QUIET_VPN_KEYSTORE_BASE64` (Base64 file), `QUIET_VPN_KEYSTORE_PASSWORD`, `QUIET_VPN_KEY_ALIAS`, and `QUIET_VPN_KEY_PASSWORD`. Configure repository Actions variable `QUIET_VPN_CERT_SHA256` with the certificate fingerprint (hex, colons optional). The workflow injects the keystore only into a production runner; PR builds remain debug-signed and are not distributable. The APK verifier rejects a debug signer and rejects any fingerprint that differs from the pinned variable.
- Add a CI gate that fails if a release APK is signed with the debug certificate or if the fingerprint changes unexpectedly.
- Keep the keystore offline in a second secure backup under owner control. Never put it in Actions artifacts, build logs, or repository history.
- Increase versionCode for the next release; the existing public v1.1.1/build 80 tag must not be overwritten.

## Release gate

No public Android release until:
- the user-approved clean-install migration is clearly documented, including possible loss of old local learning data, imported profiles and saved credentials;
- stable release signing is verified from the built APK against the pinned certificate fingerprint;
- real-device install, tunnel, reconnect, traffic-counter and post-restart persistence checks pass.

Encrypted learning archive export/import remains a follow-up portability and disaster-recovery feature; it is not a blocker for the explicitly accepted one-time clean install.
