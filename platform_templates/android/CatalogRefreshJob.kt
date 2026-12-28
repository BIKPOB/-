package app.quietvpn.quiet_vpn

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.util.AtomicFile
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.URL
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.HttpsURLConnection
import org.json.JSONObject

object CatalogCache {
    const val MAX_BYTES = 2 * 1024 * 1024
    val sources = mapOf(
        // Keep the original six entries first: their ordinal cache filenames are already
        // deployed and must not be reinterpreted as a different publisher after upgrade.
        "Au1rxx/free-vpn-subscriptions" to "https://raw.githubusercontent.com/Au1rxx/free-vpn-subscriptions/main/output/v2ray-base64.txt",
        "NiREvil/vless" to "https://raw.githubusercontent.com/NiREvil/vless/refs/heads/main/sub/v2rayng-wg.txt",
        "0xRadikal/Free-v2ray-Configs verified" to "https://raw.githubusercontent.com/0xRadikal/Free-v2ray-Configs/main/verified/configs.txt",
        "igareck RU VLESS" to "https://raw.githubusercontent.com/igareck/vpn-configs-for-russia/main/BLACK_VLESS_RUS.txt",
        "igareck RU Shadowsocks" to "https://raw.githubusercontent.com/igareck/vpn-configs-for-russia/main/BLACK_SS_WEAK_DPI_RUS.txt",
        "igareck RU Mobile-150" to "https://raw.githubusercontent.com/igareck/vpn-configs-for-russia/main/BLACK_VLESS_RUS_mobile.txt",
        // New source groups are appended so deployed cache indices remain stable.
        "igareck RU Mobile whitelist" to "https://raw.githubusercontent.com/igareck/vpn-configs-for-russia/main/Vless-Reality-White-Lists-Rus-Mobile.txt",
        "vair/VLESS alive" to "https://raw.githubusercontent.com/lm705/vair/main/vless_alive.txt",
        "barry-far/VLESS" to "https://raw.githubusercontent.com/barry-far/V2ray-Config/main/Splitted-By-Protocol/vless.txt",
        "barry-far/Shadowsocks" to "https://raw.githubusercontent.com/barry-far/V2ray-Config/main/Splitted-By-Protocol/ss.txt",
        // New feeds are appended; source ordinals above are persisted on installed devices.
        "imnocrew · VLESS top 100" to "https://raw.githubusercontent.com/imnocrew/vpn-configs/master/top100-vless.txt",
        "imnocrew · Shadowsocks top 200" to "https://raw.githubusercontent.com/imnocrew/vpn-configs/master/top200-ss.txt",
        "Splate · VLESS" to "https://raw.githubusercontent.com/splatedk-web/vless-splate-configs-country/main/subscriptions/only_vless.txt",
        "Splate · mobile whitelist" to "https://raw.githubusercontent.com/splatedk-web/vless-splate-configs-country/main/subscriptions/whitelist.txt"
    )
    fun githubApiMirror(original: String): String? {
        val uri = try { java.net.URI(original) } catch (_: Exception) { return null }
        if (uri.scheme != "https" || uri.host != "raw.githubusercontent.com" ||
            uri.rawQuery != null || uri.rawFragment != null) return null
        val parts = uri.path.trim('/').split('/')
        if (parts.size < 4) return null
        val owner = parts[0]
        val repository = parts[1]
        val branch: String
        val file: List<String>
        if (parts.size >= 6 && parts[2] == "refs" &&
            (parts[3] == "heads" || parts[3] == "tags")) {
            branch = parts[4]
            file = parts.drop(5)
        } else {
            branch = parts[2]
            file = parts.drop(3)
        }
        if (owner.isBlank() || repository.isBlank() || branch.isBlank() || file.isEmpty()) return null
        val path = file.joinToString("/") { java.net.URLEncoder.encode(it, "UTF-8").replace("+", "%20") }
        val ref = java.net.URLEncoder.encode(branch, "UTF-8")
        return "https://api.github.com/repos/$owner/$repository/contents/$path?ref=$ref"
    }
    fun addresses(original: String): List<String> {
        val publisherMirrors =
            if (original.startsWith("https://raw.githubusercontent.com/igareck/vpn-configs-for-russia/main/"))
                listOf(original.replace("raw.githubusercontent.com", "raw.githack.com"), original)
            else listOf(original)
        return (publisherMirrors + listOfNotNull(githubApiMirror(original))).distinct()
    }
    private fun cache(context: Context, source: String, validated: Boolean): AtomicFile {
        val index = sources.keys.indexOf(source)
        require(index >= 0)
        return AtomicFile(File(context.noBackupFilesDir, "catalog-$index-${if (validated) "validated" else "candidate"}.json"))
    }
    @Synchronized fun save(context: Context, source: String, text: String, validated: Boolean) {
        require(text.toByteArray(Charsets.UTF_8).size in 1..MAX_BYTES)
        val file = cache(context, source, validated)
        val data = JSONObject().put("text", text).put("updated", System.currentTimeMillis()).toString().toByteArray(Charsets.UTF_8)
        val stream = file.startWrite()
        try { stream.write(data); file.finishWrite(stream) }
        catch (e: Exception) { file.failWrite(stream); throw e }
    }
    @Synchronized fun read(context: Context, source: String): List<Map<String, Any>> = listOf(false, true).mapNotNull { validated ->
        try {
            val json = JSONObject(String(cache(context, source, validated).readFully(), Charsets.UTF_8))
            mapOf("text" to json.getString("text"), "updated" to json.getLong("updated"))
        } catch (_: Exception) { null }
    }.sortedByDescending { it["updated"] as Long }
    fun schedule(context: Context) {
        try {
            val scheduler = context.getSystemService(JobScheduler::class.java)
            if (scheduler.getPendingJob(7541) == null) scheduler.schedule(
                JobInfo.Builder(7541, ComponentName(context, CatalogRefreshJob::class.java))
                    // The full 14-feed refresh is a background bulk download.
                    // Keep it off metered mobile data; the app's small recovery
                    // whitelist refresh remains available on the active network.
                    .setRequiredNetworkType(JobInfo.NETWORK_TYPE_UNMETERED)
                    .setPeriodic(6 * 60 * 60 * 1000L)
                    .setPersisted(true).build())
        } catch (_: Exception) { /* Foreground refresh remains available. */ }
    }
}

/** Updates lists only. Never restarts VPN or claims to renew provider credentials. */
class CatalogRefreshJob : JobService() {
    private val worker = Executors.newSingleThreadExecutor()
    private var task: Future<*>? = null
    private var cancelled = AtomicBoolean(false)
    @Volatile private var connection: HttpsURLConnection? = null
    override fun onStartJob(params: JobParameters): Boolean {
        val stopped = AtomicBoolean(false)
        cancelled = stopped
        task = worker.submit {
            var failed = false
            for ((source, original) in CatalogCache.sources) {
                var loaded = false
                for (address in CatalogCache.addresses(original)) {
                if (stopped.get()) break
                val request = URL(address).openConnection() as HttpsURLConnection
                connection = request
                try {
                    request.connectTimeout = 6000; request.readTimeout = 6000
                    request.instanceFollowRedirects = false
                    val apiMirror = address.startsWith("https://api.github.com/")
                    if (apiMirror) {
                        request.setRequestProperty("Accept", "application/vnd.github+json")
                        request.setRequestProperty("User-Agent", "QuietVPN-Catalog/1.1")
                    }
                    // Keep the 14-feed background job within JobScheduler's bounded window,
                    // even when raw, publisher and API mirrors are all unavailable.
                    val deadline = android.os.SystemClock.elapsedRealtime() + 15000
                    check(request.responseCode == 200)
                    val bytes = ByteArrayOutputStream()
                    request.inputStream.use { input ->
                        val buffer = ByteArray(8192)
                        while (true) {
                            check(!stopped.get() && android.os.SystemClock.elapsedRealtime() < deadline)
                            val count = input.read(buffer)
                            if (count < 0) break
                            // Contents API base64 expands the file by about one third.
                            check(bytes.size() + count <= CatalogCache.MAX_BYTES * 2)
                            bytes.write(buffer, 0, count)
                        }
                    }
                    check(!stopped.get())
                    // The GitHub Contents API returns JSON/base64; raw mirrors return the file.
                    val text = if (apiMirror) {
                        val response = JSONObject(bytes.toString("UTF-8"))
                        check(response.optString("encoding") == "base64")
                        val encoded = response.optString("content").replace(Regex("\\s"), "")
                        val decoded = android.util.Base64.decode(encoded, android.util.Base64.DEFAULT)
                        String(decoded, Charsets.UTF_8)
                    } else bytes.toString("UTF-8")
                    check(text.toByteArray(Charsets.UTF_8).size in 1..CatalogCache.MAX_BYTES)
                    // Candidate is parsed and validated in Dart before display/use.
                    if (source.startsWith("igareck")) check(text.lineSequence().any {
                        it.startsWith("vless://") || it.startsWith("ss://")
                    })
                    CatalogCache.save(this, source, text, false)
                    loaded = true
                } catch (_: Exception) { /* Try the publisher's other address. */ }
                finally { request.disconnect(); connection = null }
                if (loaded) break
                }
                if (!loaded) failed = true
            }
            if (!stopped.get()) jobFinished(params, failed)
        }
        return true
    }
    override fun onStopJob(params: JobParameters): Boolean {
        cancelled.set(true); connection?.disconnect(); task?.cancel(true)
        return true
    }
    override fun onDestroy() {
        cancelled.set(true); connection?.disconnect(); worker.shutdownNow(); super.onDestroy()
    }
}
