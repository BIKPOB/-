"""Build the pinned official AmneziaWG Android tunnel from source, including submodules."""
from pathlib import Path
import subprocess,shutil,os,time
root=Path(__file__).resolve().parents[1]
sha='ff15093bf3856fea0947923474870b86efb682f0'
vendor=root/'build/awg-source'
def run(args,cwd=None):subprocess.run(args,cwd=cwd,check=True)
if not (vendor/'.git').exists():
 vendor.parent.mkdir(parents=True,exist_ok=True)
 run(['git','clone','--no-checkout','https://github.com/amnezia-vpn/amneziawg-android.git',str(vendor)])
run(['git','checkout','--detach',sha],vendor)
run(['git','submodule','update','--init','--recursive'],vendor)
settings=vendor/'settings.gradle.kts'
settings.write_text(settings.read_text().replace('include(":ui")',''))
# Keep the embedded VPN alive under modern Android background limits.
backend=vendor/'tunnel/src/main/java/org/amnezia/awg/backend/GoBackend.java'
from foreground_patch import patch_awg
text=patch_awg(backend.read_text())
backend.write_text(text)

# Add an in-place userspace config update. GoBackend.setState(UP, config)
# tears down and recreates the VPN service; IpcSet updates the existing
# wireguard-go device while retaining its TUN descriptor.
def replace_once(path, source, old, new):
    if source.count(old) != 1:
        raise RuntimeError(f"AmneziaWG source changed at {path}: expected one patch site")
    return source.replace(old, new, 1)

jni_java = vendor/'tunnel/src/main/java/org/amnezia/awg/GoBackend.java'
text = jni_java.read_text()
text = replace_once(jni_java, text,
    '    public static native int awgTurnOn(String ifName, int tunFd, String settings);',
    '    public static native int awgTurnOn(String ifName, int tunFd, String settings);\n\n    public static native boolean awgSetConfig(int handle, String settings);')
jni_java.write_text(text)

backend_java = vendor/'tunnel/src/main/java/org/amnezia/awg/backend/GoBackend.java'
text = backend_java.read_text()
method = '''
    private void protectCurrentSockets() throws Exception {
        final VpnService service = vpnService.get(0, TimeUnit.NANOSECONDS);
        final int socket4 = awgGetSocketV4(currentTunnelHandle);
        final int socket6 = awgGetSocketV6(currentTunnelHandle);
        if (socket4 >= 0 && !service.protect(socket4))
            throw new IllegalStateException("Could not protect AmneziaWG IPv4 socket");
        if (socket6 >= 0 && !service.protect(socket6))
            throw new IllegalStateException("Could not protect AmneziaWG IPv6 socket");
    }

    private boolean sameTunBuilderConfig(final Config oldConfig, final Config newConfig) {
        if (!oldConfig.getInterface().getAddresses().equals(newConfig.getInterface().getAddresses()) ||
            !oldConfig.getInterface().getDnsServers().equals(newConfig.getInterface().getDnsServers()) ||
            !oldConfig.getInterface().getDnsSearchDomains().equals(newConfig.getInterface().getDnsSearchDomains()) ||
            !oldConfig.getInterface().getExcludedApplications().equals(newConfig.getInterface().getExcludedApplications()) ||
            !oldConfig.getInterface().getIncludedApplications().equals(newConfig.getInterface().getIncludedApplications()) ||
            oldConfig.getInterface().getMtu().orElse(1280).intValue() != newConfig.getInterface().getMtu().orElse(1280).intValue() ||
            oldConfig.getPeers().size() != newConfig.getPeers().size())
            return false;
        // Android's VPN.Builder owns interface addresses and routes. Changing
        // any AllowedIPs would require rebuilding that TUN, so reject it here.
        for (int i = 0; i < oldConfig.getPeers().size(); ++i) {
            if (!oldConfig.getPeers().get(i).getAllowedIps().equals(newConfig.getPeers().get(i).getAllowedIps()))
                return false;
        }
        return true;
    }

    /**
     * Apply a new peer/interface configuration to the existing userspace device.
     * Unlike setState(UP), this does not tear down the VPN service or replace its TUN.
     */
    public synchronized void setConfig(final Tunnel tunnel, final Config config) throws Exception {
        if (tunnel != currentTunnel || currentTunnelHandle == -1)
            throw new IllegalStateException("Tunnel is not active");
        if (config == null)
            throw new IllegalArgumentException("Missing tunnel configuration");
        if (currentConfig == null)
            throw new IllegalStateException("Current tunnel configuration is unavailable for rollback");
        if (!sameTunBuilderConfig(currentConfig, config))
            throw new IllegalArgumentException("New profile changes Android TUN routes or interface settings; in-place update is unsafe");
        boolean resolved = false;
        for (int i = 0; i < DNS_RESOLUTION_RETRIES; ++i) {
            resolved = true;
            for (final Peer peer : config.getPeers()) {
                final InetEndpoint endpoint = peer.getEndpoint().orElse(null);
                if (endpoint != null && endpoint.getResolved().orElse(null) == null) {
                    resolved = false;
                    break;
                }
            }
            if (resolved) break;
            if (i + 1 < DNS_RESOLUTION_RETRIES) Thread.sleep(1000);
        }
        if (!resolved)
            throw new IllegalStateException("Could not resolve all new peer endpoints");
        // Protect the current sockets before IpcSet can rebind the peer endpoint.
        protectCurrentSockets();
        final String previousSettings = currentConfig.toAwgUserspaceString();
        if (!awgSetConfig(currentTunnelHandle, config.toAwgUserspaceString())) {
            // IpcSet may have applied earlier lines before rejecting a later one.
            // Restore the last committed configuration before returning failure.
            if (!awgSetConfig(currentTunnelHandle, previousSettings))
                throw new IllegalStateException("New config failed and previous AmneziaWG config could not be restored");
            throw new IllegalStateException("AmneziaWG rejected the in-place configuration; previous config restored");
        }
        try {
            protectCurrentSockets();
        } catch (Exception protectError) {
            if (!awgSetConfig(currentTunnelHandle, previousSettings))
                throw new IllegalStateException("Socket protection failed and previous AmneziaWG config could not be restored", protectError);
            try { protectCurrentSockets(); } catch (Exception rollbackProtectError) {
                protectError.addSuppressed(rollbackProtectError);
            }
            throw new IllegalStateException("New AmneziaWG sockets could not be protected; previous config restored", protectError);
        }
        currentConfig = config;
    }

'''
text = replace_once(backend_java, text,
    '    /**\n     * Method to get the names of running tunnels.',
    method + '    /**\n     * Method to get the names of running tunnels.')
backend_java.write_text(text)

go_api = vendor/'tunnel/tools/libwg-go/api-android.go'
text = go_api.read_text()
go_method = '''
//export awgSetConfig
func awgSetConfig(tunnelHandle int32, settings string) int32 {
	handle, ok := tunnelHandles[tunnelHandle]
	if !ok {
		return 0
	}
	if err := handle.device.IpcSet(settings); err != nil {
		return 0
	}
	return 1
}

'''
text = replace_once(go_api, text, '//export awgVersion', go_method + '//export awgVersion')
go_api.write_text(text)

jni_c = vendor/'tunnel/tools/libwg-go/jni.c'
text = jni_c.read_text()
text = replace_once(jni_c, text,
    'extern int awgTurnOn(struct go_string ifname, int tun_fd, struct go_string settings);',
    'extern int awgTurnOn(struct go_string ifname, int tun_fd, struct go_string settings);\nextern int awgSetConfig(int handle, struct go_string settings);')
wrapper = '''
JNIEXPORT jboolean JNICALL Java_org_amnezia_awg_GoBackend_awgSetConfig(JNIEnv *env, jclass c, jint handle, jstring settings)
{
	const char *settings_str = (*env)->GetStringUTFChars(env, settings, 0);
	size_t settings_len = (*env)->GetStringUTFLength(env, settings);
	int ret = awgSetConfig(handle, (struct go_string){
		.str = settings_str,
		.n = settings_len
	});
	(*env)->ReleaseStringUTFChars(env, settings, settings_str);
	return ret == 1 ? JNI_TRUE : JNI_FALSE;
}

'''
text = replace_once(jni_c, text,
    'JNIEXPORT jstring JNICALL Java_org_amnezia_awg_GoBackend_awgVersion',
    wrapper + 'JNIEXPORT jstring JNICALL Java_org_amnezia_awg_GoBackend_awgVersion')
jni_c.write_text(text)
# Build the library only, preserving official namespace and pinned submodules.
def build_with_maven_retries():
    command = ['bash','gradlew',':tunnel:assembleRelease','--no-daemon','--max-workers=2']
    for attempt in range(4):
        result = subprocess.run(command, cwd=vendor, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        print(result.stdout, flush=True)
        if result.returncode == 0:
            return
        # Maven Central occasionally returns HTTP 429 to GitHub-hosted runners.
        # Retry only this transient response; do not hide compilation failures.
        if '429' not in result.stdout and 'Too Many Requests' not in result.stdout:
            raise subprocess.CalledProcessError(result.returncode, command)
        if attempt == 3:
            raise subprocess.CalledProcessError(result.returncode, command)
        delay = 15 * (attempt + 1)
        print(f'Maven Central rate limit detected; retrying Gradle in {delay}s', flush=True)
        time.sleep(delay)

build_with_maven_retries()
out=root/'android/app/libs';out.mkdir(parents=True,exist_ok=True)
shutil.copyfile(vendor/'tunnel/build/outputs/aar/tunnel-release.aar',out/'amneziawg-tunnel.aar')
print('Built official AmneziaWG tunnel at',sha)
