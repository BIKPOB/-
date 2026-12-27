package app.quietvpn.quiet_vpn

import android.content.Context
import android.app.job.JobScheduler
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [28])
class CatalogCacheTest {
    @Test fun publisherMirrorKeepsOriginalAsFallback() {
        val original = CatalogCache.sources.getValue("igareck RU VLESS")
        assertEquals(listOf(original.replace("raw.githubusercontent.com", "raw.githack.com"), original),
            CatalogCache.addresses(original).take(2))
        assertTrue(CatalogCache.addresses(original).last().startsWith("https://api.github.com/"))
        val other = CatalogCache.sources.getValue("NiREvil/vless")
        assertEquals(other, CatalogCache.addresses(other).first())
        assertTrue(CatalogCache.addresses(other).last().startsWith("https://api.github.com/"))
    }
    @Test fun publisherMirrorsIncludeGitHubContentsApiFallback() {
        val igareck = CatalogCache.sources.getValue("igareck RU Mobile whitelist")
        val igareckAddresses = CatalogCache.addresses(igareck)
        assertEquals(3, igareckAddresses.size)
        assertEquals(igareck.replace("raw.githubusercontent.com", "raw.githack.com"), igareckAddresses[0])
        assertEquals(igareck, igareckAddresses[1])
        assertEquals(
            "https://api.github.com/repos/igareck/vpn-configs-for-russia/contents/Vless-Reality-White-Lists-Rus-Mobile.txt?ref=main",
            igareckAddresses[2]
        )
        val wireguard = CatalogCache.sources.getValue("NiREvil/vless")
        assertEquals(
            "https://api.github.com/repos/NiREvil/vless/contents/sub/v2rayng-wg.txt?ref=main",
            CatalogCache.addresses(wireguard).last()
        )
        assertEquals(listOf("https://example.com/feed.txt"),
            CatalogCache.addresses("https://example.com/feed.txt"))
    }
    @Test fun originalCacheOrdinalsRemainStable() {
        assertEquals(listOf(
            "Au1rxx/free-vpn-subscriptions",
            "NiREvil/vless",
            "0xRadikal/Free-v2ray-Configs verified",
            "igareck RU VLESS",
            "igareck RU Shadowsocks",
            "igareck RU Mobile-150"
        ), CatalogCache.sources.keys.take(6))
    }
    @Test fun allRestoredSourceGroupsAreScheduledForBackgroundRefresh() {
        assertTrue(CatalogCache.sources.containsKey("igareck RU Mobile whitelist"))
        assertTrue(CatalogCache.sources.containsKey("igareck RU Mobile-150"))
        assertTrue(CatalogCache.sources.containsKey("igareck RU VLESS"))
        assertTrue(CatalogCache.sources.containsKey("igareck RU Shadowsocks"))
        assertTrue(CatalogCache.sources.containsKey("0xRadikal/Free-v2ray-Configs verified"))
        assertTrue(CatalogCache.sources.containsKey("Au1rxx/free-vpn-subscriptions"))
        assertTrue(CatalogCache.sources.containsKey("NiREvil/vless"))
        assertTrue(CatalogCache.sources.containsKey("vair/VLESS alive"))
        assertTrue(CatalogCache.sources.containsKey("barry-far/VLESS"))
        assertTrue(CatalogCache.sources.containsKey("barry-far/Shadowsocks"))
        assertTrue(CatalogCache.sources.containsKey("imnocrew · VLESS top 100"))
        assertTrue(CatalogCache.sources.containsKey("imnocrew · Shadowsocks top 200"))
        assertTrue(CatalogCache.sources.containsKey("Splate · VLESS"))
        assertTrue(CatalogCache.sources.containsKey("Splate · mobile whitelist"))
        // Dart's additionalSources and Android's persistent cache map must agree.
        assertEquals(
            CatalogCache.sources.keys.toList().takeLast(4),
            listOf("imnocrew · VLESS top 100", "imnocrew · Shadowsocks top 200",
                "Splate · VLESS", "Splate · mobile whitelist")
        )
    }
    @Test fun candidateDoesNotOverwriteValidatedSnapshot() {
        val context: Context = RuntimeEnvironment.getApplication()
        val source = "NiREvil/vless"
        CatalogCache.save(context, source, "validated-profile", true)
        CatalogCache.save(context, source, "invalid-candidate", false)
        val values = CatalogCache.read(context, source).map { it["text"] }
        assertTrue(values.contains("validated-profile"))
        assertTrue(values.contains("invalid-candidate"))
        try { CatalogCache.save(context, "../unknown", "test", false); fail("unknown source") }
        catch (_: IllegalArgumentException) { }
    }
    @Test fun schedulesPersistentNetworkJobWithoutResettingIt() {
        val context: Context = RuntimeEnvironment.getApplication()
        CatalogCache.schedule(context)
        CatalogCache.schedule(context)
        val job = context.getSystemService(JobScheduler::class.java).getPendingJob(7541)!!
        assertTrue(job.isPersisted)
        assertTrue(job.isPeriodic)
        assertEquals(6 * 60 * 60 * 1000L, job.intervalMillis)
    }
}
