"""Validate the APK structure, Android metadata and cryptographic signature."""
import os
import re
from pathlib import Path
import subprocess
import sys
import zipfile

from release_signing_material import CERT_SHA256

apk = Path(sys.argv[1]).resolve()
version_text = (Path(__file__).resolve().parents[1] / "pubspec.yaml").read_text()
version_match = re.search(
    r"^version:\s*([0-9]+\.[0-9]+\.[0-9]+)\+([0-9]+)\s*$",
    version_text,
    re.M,
)
assert version_match, "Could not parse app version/build number from pubspec.yaml"
expected_version, expected_build = version_match.groups()

with zipfile.ZipFile(apk) as archive:
    assert archive.testzip() is None
    names = archive.namelist()
    assert "AndroidManifest.xml" in names and "classes.dex" in names
    assert not any("openvpn" in name.lower() or "ovpn" in name.lower() for name in names)
    required_native = (
        "lib/arm64-v8a/libv2jni.so",
        "lib/armeabi-v7a/libv2jni.so",
        "lib/arm64-v8a/libwg-go.so",
        "lib/armeabi-v7a/libwg-go.so",
        "lib/arm64-v8a/libflutter.so",
        "lib/armeabi-v7a/libflutter.so",
    )
    for native in required_native:
        assert native in names, f"Missing native library: {native}"
    for native in required_native[:4]:
        assert archive.getinfo(native).file_size > 100_000, (
            f"Native engine is unexpectedly small: {native}"
        )
    proxy_catalog = archive.read(
        "assets/flutter_assets/assets/public-proxies.txt"
    ).decode("utf-8")
    wireguard_catalog = archive.read(
        "assets/flutter_assets/assets/public-wireguard.txt"
    ).decode("utf-8")
    assert proxy_catalog.count("://") >= 100, (
        "Offline proxy catalog is unexpectedly small or missing server groups"
    )
    assert "vless://" in proxy_catalog and "ss://" in proxy_catalog, (
        "Offline proxy catalog must retain both VLESS and Shadowsocks"
    )
    assert wireguard_catalog.count("wireguard://") >= 50, (
        "Offline WireGuard catalog is unexpectedly small or missing server groups"
    )

sdk_path = os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT")
assert sdk_path, "ANDROID_HOME or ANDROID_SDK_ROOT must be set"
sdk = Path(sdk_path)
build_tools = sorted((sdk / "build-tools").iterdir(), reverse=True)
directory = next(
    p for p in build_tools
    if (p / "apksigner").is_file() and (p / "aapt").is_file()
)
signature_result = subprocess.run(
    [str(directory / "apksigner"), "verify", "--verbose", "--print-certs", str(apk)],
    text=True,
    stdout=subprocess.PIPE,
    stderr=subprocess.STDOUT,
    check=True,
)
signature = signature_result.stdout
metadata = subprocess.check_output(
    [str(directory / "aapt"), "dump", "badging", str(apk)],
    text=True,
)

if os.environ.get("REQUIRE_RELEASE_SIGNING", "").lower() == "true":
    assert "CN=Android Debug" not in signature, (
        "Production APK must not use the Android debug certificate."
    )
    expected_fingerprint = (
        os.environ.get("QUIET_VPN_EXPECTED_CERT_SHA256", CERT_SHA256)
        .replace(":", "")
        .strip()
        .lower()
    )
    assert re.fullmatch(r"[0-9a-f]{64}", expected_fingerprint), (
        "Embedded publisher certificate SHA-256 is missing or malformed."
    )
    match = re.search(
        r"(?im)^\s*(?:V2\s+)?Signer(?:\s+#1)?:?\s+certificate\s+SHA-256\s+digest:\s*"
        r"([0-9a-fA-F:]{64,95})\s*$",
        signature,
    )
    if not match:
        raise AssertionError(
            "Could not read the APK signer SHA-256 fingerprint. "
            f"apksigner output: {signature!r}"
        )
    actual_fingerprint = match.group(1).replace(":", "").lower()
    assert actual_fingerprint == expected_fingerprint, (
        f"APK signer fingerprint mismatch: expected {expected_fingerprint}, "
        f"got {actual_fingerprint}"
    )

assert "package: name='app.quietvpn.quiet_vpn'" in metadata
assert f"versionCode='{expected_build}'" in metadata, (
    "APK versionCode does not match pubspec.yaml"
)
assert f"versionName='{expected_version}'" in metadata, (
    "APK versionName does not match pubspec.yaml"
)
assert "sdkVersion:'26'" in metadata
(apk.parent / "APK_VALIDATION.txt").write_text(signature + "\n" + metadata)
print(
    "APK archive, native engines/ABIs, offline catalogs, package ID, "
    "version metadata, minimum SDK and signature validated."
)
