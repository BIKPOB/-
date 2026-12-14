"""Fix pinned dependency routing without changing its upstream files in git."""
import json
import shutil
from foreground_patch import patch_xray
from pathlib import Path
from urllib.parse import urlparse, unquote
root = Path(__file__).resolve().parents[1]
config = root / '.dart_tool/package_config.json'
package = next(p for p in json.loads(config.read_text())['packages'] if p['name'] == 'flutter_v2ray_client')
uri = urlparse(package['rootUri'])
base = Path(unquote(uri.path)) if uri.scheme == 'file' else (config.parent / unquote(package['rootUri'])).resolve()
java = base / 'android/src/main/java/dev/amirzr/flutter_v2ray_client/v2ray'
shutil.copyfile(root/'platform_templates/xray/QuietSocketDiagnostics.java', java/'core/QuietSocketDiagnostics.java')
shutil.copyfile(root/'platform_templates/xray/QuietCandidateCore.java', java/'core/QuietCandidateCore.java')
p = java/'utils/Utilities.java'
s = p.read_text()
if '// Quiet VPN owns DNS routing' not in s:
    start = s.index('            boolean hasDnsRule = false;')
    end = s.index('            return json.toString();', start)
    s = s[:start] + '            // Quiet VPN owns DNS routing; never inject missing direct outbound.\n\n' + s[end:]
    p.write_text(s)
p = java/'services/V2rayVPNService.java'
s = patch_xray(p.read_text()).replace('private static final int VPN_MTU = 1500;', 'private static final int VPN_MTU = 1280;')
s = s.replace('builder.addDisallowedApplication(getPackageName());', '// Quiet VPN must traverse TUN for end-to-end checks; core sockets use protect().')
p.write_text(s)
p = java/'core/V2rayCoreManager.java'
s = p.read_text().replace('Utilities.ensureTunInbound(config, 1500)', 'Utilities.ensureTunInbound(config, 1280)')
if 'quietProtectOk' not in s:
    s = s.replace('    public void setUpListener(Service targetService) {', '''    public static long quietProtectOk = 0, quietProtectFailed = 0;
    public void setUpListener(Service targetService) {
        quietProtectOk = 0; quietProtectFailed = 0;''')
    old = '                        return v2rayServicesListener.onProtect((int) fd);'
    assert s.count(old) == 1
    s = s.replace(old, '''                        boolean ok = v2rayServicesListener.onProtect((int) fd);
                        if (ok) quietProtectOk++; else quietProtectFailed++;
                        return ok;''')
    s = s.replace('''                    return true;
                }
            });''', '''                    quietProtectFailed++;
                    return false;
                }
            });''', 1)
p.write_text(s)
# Static fields in the UI are unrelated to the :RunSoLibV2RayDaemon fields.
if 'QuietSocketDiagnostics.start' not in s:
    s = s.replace('quietProtectOk = 0; quietProtectFailed = 0;',
        'quietProtectOk = 0; quietProtectFailed = 0;\n        QuietSocketDiagnostics.start(targetService);')
    s = s.replace('if (ok) quietProtectOk++; else quietProtectFailed++;',
        'if (ok) quietProtectOk++; else quietProtectFailed++;\n                        QuietSocketDiagnostics.record(ok);')
    s = s.replace('                    quietProtectFailed++;',
        '                    QuietSocketDiagnostics.record(false);\n                    quietProtectFailed++;')
    p.write_text(s)
assert 'QuietSocketDiagnostics.start(targetService)' in s
assert 'QuietSocketDiagnostics.record(ok)' in s

# Keep the Android VpnService TUN descriptor alive while replacing an Xray
# outbound. This is the packet gate: during core restart packets remain in the
# existing TUN (or are dropped); they are never routed via the physical NIC.
app_configs = java/'utils/AppConfigs.java'
s = app_configs.read_text()
if 'SWITCH_SERVICE' not in s:
    s = s.replace('        MEASURE_DELAY\n    }', '        MEASURE_DELAY,\n        SWITCH_SERVICE\n    }')
    app_configs.write_text(s)
assert 'SWITCH_SERVICE' in app_configs.read_text()

manager = java/'core/V2rayCoreManager.java'
s = manager.read_text()
if 'quietKeepTunOnShutdown' not in s:
    s = s.replace('    private CoreController coreController;',
                  '    private CoreController coreController;\n    private volatile boolean quietKeepTunOnShutdown = false;')
    old_variants = [
        '''                    try {
                        v2rayServicesListener.stopService();
                        // Retain listener for stopCore acknowledgement.
                        return 0;
                    } catch (Exception e) {''',
        '''                    try {
                        v2rayServicesListener.stopService();
                        v2rayServicesListener = null;
                        return 0;
                    } catch (Exception e) {''',
    ]
    new = '''                    if (quietKeepTunOnShutdown) {
                        // A controlled server handover stops only the core, not VpnService/TUN.
                        return 0;
                    }
                    try {
                        v2rayServicesListener.stopService();
                        // Retain listener for stopCore acknowledgement.
                        return 0;
                    } catch (Exception e) {'''
    matches = [candidate for candidate in old_variants if s.count(candidate) == 1]
    assert len(matches) == 1, 'Pinned Xray shutdown callback changed'
    s = s.replace(matches[0], new)
    method = '''    private void stopCorePreservingTun() {
        if (countDownTimer != null) {
            countDownTimer.cancel();
        }
        if (coreController != null && isV2rayCoreRunning()) {
            quietKeepTunOnShutdown = true;
            try {
                coreController.stopLoop();
            } catch (Exception e) {
                Log.e(V2rayCoreManager.class.getSimpleName(), "Core stop during retained-TUN handover failed", e);
            } finally {
                quietKeepTunOnShutdown = false;
            }
        }
    }

    /**
     * Replace the Xray outbound while retaining the established VpnService TUN.
     * Returns true only when the requested config started. On failure, tries
     * the previous config on the same TUN before reporting failure.
     */
    public synchronized boolean switchCore(final V2rayConfig next, final int tunFd) {
        if (next == null || tunFd <= 0 || v2rayServicesListener == null) {
            return false;
        }
        final V2rayConfig previous = AppConfigs.V2RAY_CONFIG;
        try {
            stopCorePreservingTun();
            if (startCore(next, tunFd)) {
                AppConfigs.V2RAY_CONFIG = next;
                return true;
            }
        } catch (Exception e) {
            Log.e(V2rayCoreManager.class.getSimpleName(), "TUN-preserving handover failed", e);
        }
        try {
            stopCorePreservingTun();
            if (previous != null && startCore(previous, tunFd)) {
                AppConfigs.V2RAY_CONFIG = previous;
                return false;
            }
        } catch (Exception e) {
            Log.e(V2rayCoreManager.class.getSimpleName(), "Previous Xray config restore failed", e);
        }
        sendDisconnectedBroadCast();
        return false;
    }

'''
    assert '    public void stopCore() {' in s
    s = s.replace('    public void stopCore() {', method + '    public void stopCore() {', 1)
    old_else = '''            } else {
                Log.e(V2rayCoreManager.class.getSimpleName(), "stopCore failed => v2ray core not running.");
            }
            sendDisconnectedBroadCast();'''
    new_else = '''            } else {
                Log.e(V2rayCoreManager.class.getSimpleName(), "stopCore: core is not running; closing retained VPN interface.");
                if (v2rayServicesListener != null) {
                    v2rayServicesListener.stopService();
                }
            }
            sendDisconnectedBroadCast();'''
    assert s.count(old_else) == 1
    s = s.replace(old_else, new_else)
    manager.write_text(s)
assert 'public synchronized boolean switchCore' in manager.read_text()

# Keep this cleanup fix idempotent when the patched pub cache is restored.
s = manager.read_text()
old_else = '''            } else {
                Log.e(V2rayCoreManager.class.getSimpleName(), "stopCore failed => v2ray core not running.");
            }
            sendDisconnectedBroadCast();'''
new_else = '''            } else {
                Log.e(V2rayCoreManager.class.getSimpleName(), "stopCore: core is not running; closing retained VPN interface.");
                if (v2rayServicesListener != null) {
                    v2rayServicesListener.stopService();
                }
            }
            sendDisconnectedBroadCast();'''
if old_else in s:
    s = s.replace(old_else, new_else)
    manager.write_text(s)
# Also upgrade the earlier draft of this patch, which nulled the listener
# before sendDisconnectedBroadCast() could publish the final state.
old_else_draft = '''            } else {
                Log.e(V2rayCoreManager.class.getSimpleName(), "stopCore: core is not running; closing retained VPN interface.");
                if (v2rayServicesListener != null) {
                    v2rayServicesListener.stopService();
                    v2rayServicesListener = null;
                }
            }
            sendDisconnectedBroadCast();'''
if old_else_draft in s:
    s = s.replace(old_else_draft, new_else)
    manager.write_text(s)

service = java/'services/V2rayVPNService.java'
s = service.read_text()
if 'AppConfigs.V2RAY_CONFIG = v2rayConfig;' not in s:
    old_start_variants = [
        '''            if (v2rayConfig == null) {
                Log.w("V2rayVPNService", "V2RAY_CONFIG is null, cannot start service");
                stopSelf();
                return START_NOT_STICKY;
            }
            if (V2rayCoreManager.getInstance().isV2rayCoreRunning()) {''',
        '''            if (v2rayConfig == null) {
                Log.w("V2rayVPNService", "V2RAY_CONFIG is null, cannot start service");
                this.onDestroy();
                return START_NOT_STICKY;
            }
            if (V2rayCoreManager.getInstance().isV2rayCoreRunning()) {''',
    ]
    new_start = '''            if (v2rayConfig == null) {
                Log.w("V2rayVPNService", "V2RAY_CONFIG is null, cannot start service");
                stopSelf();
                return START_NOT_STICKY;
            }
            // This service runs in :RunSoLibV2RayDaemon; keep its own previous config for rollback.
            AppConfigs.V2RAY_CONFIG = v2rayConfig;
            if (V2rayCoreManager.getInstance().isV2rayCoreRunning()) {'''
    matches = [candidate for candidate in old_start_variants if s.count(candidate) == 1]
    assert len(matches) == 1, 'Pinned Xray service start block changed'
    s = s.replace(matches[0], new_start)
    service.write_text(s)
s = service.read_text()
if 'SWITCH_SERVICE' not in s:
    old = '''        } else if (startCommand.equals(AppConfigs.V2RAY_SERVICE_COMMANDS.MEASURE_DELAY)) {'''
    new = '''        } else if (startCommand.equals(AppConfigs.V2RAY_SERVICE_COMMANDS.SWITCH_SERVICE)) {
            V2rayConfig next = (V2rayConfig) intent.getSerializableExtra("V2RAY_CONFIG");
            android.os.ResultReceiver receiver = intent.getParcelableExtra("quietResultReceiver");
            boolean switched = false;
            if (next != null && mInterface != null && vpnInterfaceReady && isRunning) {
                switched = V2rayCoreManager.getInstance().switchCore(next, mInterface.getFd());
                if (switched) {
                    v2rayConfig = next;
                }
            }
            if (receiver != null) {
                receiver.send(switched ? 1 : 0, null);
            }
        } else if (startCommand.equals(AppConfigs.V2RAY_SERVICE_COMMANDS.MEASURE_DELAY)) {'''
    assert s.count(old) == 1
    s = s.replace(old, new)
    service.write_text(s)
assert 'V2RAY_SERVICE_COMMANDS.SWITCH_SERVICE' in service.read_text()
print('Patched DNS routing, TUN MTU, socket diagnostics and TUN-preserving Xray handover')
