"""Validate the APK structure, Android metadata and cryptographic signature."""
import os
import re
from pathlib import Path
import subprocess
import sys
import zipfile

apk = Path(sys.argv[1]).resolve()
version_text = (Path(__file__).resolve().parents[1] / 'pubspec.yaml').read_text()
version_match = re.search(r'^version:\s*([0-9]+\.[0-9]+\.[0-9]+)\+([0-9]+)\s*
with zipfile.ZipFile(apk) as archive:
    assert archive.testzip() is None
    names = archive.namelist()
    assert 'AndroidManifest.xml' in names and 'classes.dex' in names
    assert not any('openvpn' in name.lower() or 'ovpn' in name.lower() for name in names)
    assert 'lib/arm64-v8a/libv2jni.so' in names, 'Missing Xray native engine for arm64-v8a'
    assert 'lib/armeabi-v7a/libv2jni.so' in names, 'Missing Xray native engine for armeabi-v7a'
    assert 'lib/arm64-v8a/libwg-go.so' in names, 'Missing AmneziaWG native engine for arm64-v8a'
    assert 'lib/armeabi-v7a/libwg-go.so' in names, 'Missing AmneziaWG native engine for armeabi-v7a'
    assert 'lib/arm64-v8a/libflutter.so' in names
    assert 'lib/armeabi-v7a/libflutter.so' in names
    for native in ('lib/arm64-v8a/libv2jni.so', 'lib/armeabi-v7a/libv2jni.so',
                   'lib/arm64-v8a/libwg-go.so', 'lib/armeabi-v7a/libwg-go.so'):
        assert archive.getinfo(native).file_size > 100_000, f'Native engine is unexpectedly small: {native}'
    proxy_catalog = archive.read('assets/flutter_assets/assets/public-proxies.txt').decode('utf-8')
    wireguard_catalog = archive.read('assets/flutter_assets/assets/public-wireguard.txt').decode('utf-8')
    assert proxy_catalog.count('://') >= 100, 'Offline proxy catalog is unexpectedly small or missing server groups'
    assert 'vless://' in proxy_catalog and 'ss://' in proxy_catalog, 'Offline proxy catalog must retain both VLESS and Shadowsocks'
    assert wireguard_catalog.count('wireguard://') >= 50, 'Offline WireGuard catalog is unexpectedly small or missing server groups'
sdk = Path(os.environ.get('ANDROID_HOME') or os.environ['ANDROID_SDK_ROOT'])
build_tools = sorted((sdk/'build-tools').iterdir(), reverse=True)
directory = next(p for p in build_tools if (p/'apksigner').is_file() and (p/'aapt').is_file())
signature = subprocess.check_output([str(directory/'apksigner'), 'verify', '--verbose', '--print-certs', str(apk)], text=True)
metadata = subprocess.check_output([str(directory/'aapt'), 'dump', 'badging', str(apk)], text=True)
if os.environ.get('REQUIRE_RELEASE_SIGNING', '').lower() == 'true':
    assert 'CN=Android Debug' not in signature, 'Production APK must not use the Android debug certificate.'
    expected = os.environ.get('QUIET_VPN_EXPECTED_CERT_SHA256', '').replace(':', '').strip().lower()
    assert re.fullmatch(r'[0-9a-f]{64}', expected), 'Set repository Actions variable QUIET_VPN_CERT_SHA256 to the publisher certificate SHA-256.'
    match = re.search(r'Signer #1 certificate SHA-256 digest: ([0-9a-fA-F:]+)', signature)
    assert match, 'Could not read the APK signer SHA-256 fingerprint.'
    actual = match.group(1).replace(':', '').lower()
    assert actual == expected, f'APK signer fingerprint mismatch: expected {expected}, got {actual}'
assert "package: name='app.quietvpn.quiet_vpn'" in metadata
assert f"versionCode='{expected_build}'" in metadata, 'APK versionCode does not match pubspec.yaml'
assert f"versionName='{expected_version}'" in metadata, 'APK versionName does not match pubspec.yaml'
assert "sdkVersion:'26'" in metadata
(apk.parent/'APK_VALIDATION.txt').write_text(signature + '\n' + metadata)
print('APK archive, both native engines/ABIs, offline catalogs, package ID, minimum SDK and signature validated.')
, version_text, re.M)
assert version_match, 'Could not parse app version/build number from pubspec.yaml'
expected_version, expected_build = version_match.groups()
with zipfile.ZipFile(apk) as archive:
    assert archive.testzip() is None
    names = archive.namelist()
    assert 'AndroidManifest.xml' in names and 'classes.dex' in names
    assert not any('openvpn' in name.lower() or 'ovpn' in name.lower() for name in names)
    assert 'lib/arm64-v8a/libv2jni.so' in names, 'Missing Xray native engine for arm64-v8a'
    assert 'lib/armeabi-v7a/libv2jni.so' in names, 'Missing Xray native engine for armeabi-v7a'
    assert 'lib/arm64-v8a/libwg-go.so' in names, 'Missing AmneziaWG native engine for arm64-v8a'
    assert 'lib/armeabi-v7a/libwg-go.so' in names, 'Missing AmneziaWG native engine for armeabi-v7a'
    assert 'lib/arm64-v8a/libflutter.so' in names
    assert 'lib/armeabi-v7a/libflutter.so' in names
    for native in ('lib/arm64-v8a/libv2jni.so', 'lib/armeabi-v7a/libv2jni.so',
                   'lib/arm64-v8a/libwg-go.so', 'lib/armeabi-v7a/libwg-go.so'):
        assert archive.getinfo(native).file_size > 100_000, f'Native engine is unexpectedly small: {native}'
    proxy_catalog = archive.read('assets/flutter_assets/assets/public-proxies.txt').decode('utf-8')
    wireguard_catalog = archive.read('assets/flutter_assets/assets/public-wireguard.txt').decode('utf-8')
    assert proxy_catalog.count('://') >= 100, 'Offline proxy catalog is unexpectedly small or missing server groups'
    assert 'vless://' in proxy_catalog and 'ss://' in proxy_catalog, 'Offline proxy catalog must retain both VLESS and Shadowsocks'
    assert wireguard_catalog.count('wireguard://') >= 50, 'Offline WireGuard catalog is unexpectedly small or missing server groups'
sdk = Path(os.environ.get('ANDROID_HOME') or os.environ['ANDROID_SDK_ROOT'])
build_tools = sorted((sdk/'build-tools').iterdir(), reverse=True)
directory = next(p for p in build_tools if (p/'apksigner').is_file() and (p/'aapt').is_file())
signature = subprocess.check_output([str(directory/'apksigner'), 'verify', '--verbose', '--print-certs', str(apk)], text=True)
metadata = subprocess.check_output([str(directory/'aapt'), 'dump', 'badging', str(apk)], text=True)
if os.environ.get('REQUIRE_RELEASE_SIGNING', '').lower() == 'true':
    assert 'CN=Android Debug' not in signature, 'Production APK must not use the Android debug certificate.'
    expected = os.environ.get('QUIET_VPN_EXPECTED_CERT_SHA256', '').replace(':', '').strip().lower()
    assert re.fullmatch(r'[0-9a-f]{64}', expected), 'Set repository Actions variable QUIET_VPN_CERT_SHA256 to the publisher certificate SHA-256.'
    match = re.search(r'Signer #1 certificate SHA-256 digest: ([0-9a-fA-F:]+)', signature)
    assert match, 'Could not read the APK signer SHA-256 fingerprint.'
    actual = match.group(1).replace(':', '').lower()
    assert actual == expected, f'APK signer fingerprint mismatch: expected {expected}, got {actual}'
assert "package: name='app.quietvpn.quiet_vpn'" in metadata
assert "versionCode='80'" in metadata and "versionName='1.1.1'" in metadata
assert "sdkVersion:'26'" in metadata
(apk.parent/'APK_VALIDATION.txt').write_text(signature + '\n' + metadata)
print('APK archive, both native engines/ABIs, offline catalogs, package ID, minimum SDK and signature validated.')
