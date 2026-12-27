#!/usr/bin/env python3
"""Materialize the intentionally public Quiet VPN release signing identity."""
import base64
import pathlib
import re
import subprocess

from release_signing_material import CERT_SHA256, KEY_ALIAS, KEY_PASSWORD, KEYSTORE_B64, STORE_PASSWORD

ROOT = pathlib.Path(__file__).resolve().parents[1]
ANDROID = ROOT / "android"
KEYSTORE = ANDROID / "app" / "quiet-vpn-release.jks"
PROPERTIES = ANDROID / "key.properties"

KEYSTORE.parent.mkdir(parents=True, exist_ok=True)
KEYSTORE.write_bytes(base64.b64decode(KEYSTORE_B64, validate=True))
PROPERTIES.write_text(
    "storeFile=app/quiet-vpn-release.jks\n"
    f"storePassword={STORE_PASSWORD}\n"
    f"keyAlias={KEY_ALIAS}\n"
    f"keyPassword={KEY_PASSWORD}\n",
    encoding="utf-8",
)
result = subprocess.check_output(
    ["keytool", "-list", "-v", "-keystore", str(KEYSTORE), "-storepass", STORE_PASSWORD, "-alias", KEY_ALIAS],
    text=True, stderr=subprocess.STDOUT,
)
match = re.search(r"SHA256:\\s*([0-9A-F:]+)", result)
if not match:
    raise SystemExit("Could not read release certificate fingerprint")
actual = match.group(1).replace(":", "").lower()
if actual != CERT_SHA256:
    raise SystemExit(f"Release keystore fingerprint mismatch: {actual}")
print(f"Release signing identity ready; certificate SHA-256: {CERT_SHA256}")
