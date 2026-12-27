# Android signing continuity and AI-learning migration

Status: a permanent release-signing identity is generated and wired into Android CI. At the owner's explicit request, the JKS and passwords are embedded in public source code rather than GitHub Secrets. This is intentionally insecure: anyone who can read the repository can extract the private key and sign APKs. The user accepts this trade-off. The user also accepts a one-time clean install and loss of old local learning data; an encrypted learning archive remains a follow-up portability feature.

## Decision

Use both mechanisms, for different purposes:

1. Establish one permanent Android release keystore for every future release. The current owner-authorized implementation embeds it in `tools/release_signing_material.py`; this is public and grants every repository reader the ability to sign APKs. Do not reuse this approach for commercial or security-sensitive applications.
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

The owner explicitly instructed the project to avoid GitHub Actions Secrets and embed the signing material in public source code.

- `tools/release_signing_material.py` contains the Base64 JKS, passwords, alias and pinned certificate SHA-256.
- `tools/prepare_release_signing.py` materializes `android/app/quiet-vpn-release.jks` and `android/key.properties` on each CI runner.
- Android CI signs all APK builds with this same identity and `tools/verify_apk.py` checks the exact certificate fingerprint.
- The JKS and generated properties are ignored by Git; only the source material is committed.

**Security consequence accepted by the owner:** this is not secret storage. Any person with read access to the public repository can recover the private signing key and password, create an APK signed as Quiet VPN, and distribute it. Android's update-signature check will accept that signature. The certificate is self-signed and does not prove that a build came from the official CI. The only benefit is stable update compatibility, not publisher authenticity or key confidentiality.

The signing identity currently pinned by CI has certificate SHA-256: `517add5d3672079c95f9ec355fea4fff691a0dbe6697486a1bb9082b091c2530`.

## Release gate

No public Android release until:
- the user-approved clean-install migration is clearly documented, including possible loss of old local learning data, imported profiles and saved credentials;
- stable release signing is verified from the built APK against the pinned certificate fingerprint;
- real-device install, tunnel, reconnect, traffic-counter and post-restart persistence checks pass.

Encrypted learning archive export/import remains a follow-up portability and disaster-recovery feature; it is not a blocker for the explicitly accepted one-time clean install.
