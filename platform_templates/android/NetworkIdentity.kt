package app.quietvpn.quiet_vpn

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities as NC
import android.net.wifi.WifiManager

/** Pseudonyms stay on this installation. No SSID, MAC, IMEI or cell ID is read. */
object NetworkIdentity {
    fun hash(salt: String, value: String): String = java.security.MessageDigest.getInstance("SHA-256")
        .digest("$salt|$value".toByteArray()).joinToString("") { "%02x".format(it.toInt() and 255) }
    /**
     * Link-level fingerprint of a Wi-Fi network: IPv4 default gateway, IPv4 DNS
     * servers and prefix length. Needs no location permission. It separates two
     * routers even when the saved-network id is unavailable (-1) or shared, e.g. a
     * plain router and one running a DPI bypass. Hashed with the install salt below.
     */
    fun linkFingerprint(context: Context, network: Network): String? = try {
        val props = context.getSystemService(ConnectivityManager::class.java)?.getLinkProperties(network)
        if (props == null) null else {
            val gateway = props.routes
                .firstOrNull { it.isDefaultRoute && it.gateway is java.net.Inet4Address }?.gateway?.hostAddress
            val dns = props.dnsServers.filterIsInstance<java.net.Inet4Address>()
                .mapNotNull { it.hostAddress }.sorted()
            val prefix = props.linkAddresses.firstOrNull { it.address is java.net.Inet4Address }?.prefixLength
            if (gateway == null && dns.isEmpty()) null
            else "gw=${gateway ?: "-"};dns=${dns.joinToString(",")};p=${prefix ?: -1}"
        }
    } catch (_: Exception) { null }
    fun read(context: Context, caps: NC, mobile: MobileNetwork.Info? = MobileNetwork.read(context, caps),
             network: Network? = null): String? = try {
        val local = when {
            caps.hasTransport(NC.TRANSPORT_WIFI) -> {
                @Suppress("DEPRECATION")
                val id = context.applicationContext.getSystemService(WifiManager::class.java)?.connectionInfo?.networkId ?: -1
                val link = network?.let { linkFingerprint(context, it) }
                when {
                    id >= 0 && link != null -> "wifi|$id|$link"
                    id >= 0 -> "wifi|$id"
                    link != null -> "wifi|link|$link"
                    else -> null
                }
            }
            caps.hasTransport(NC.TRANSPORT_CELLULAR) -> mobile?.let { "mobile|${it.identity}" }
            else -> null
        }
        if (local == null) null else {
            val prefs = context.getSharedPreferences("network-identity", Context.MODE_PRIVATE)
            val salt = prefs.getString("salt", null) ?: java.util.UUID.randomUUID().toString().also {
                prefs.edit().putString("salt", it).commit()
            }
            hash(salt, local)
        }
    } catch (_: Exception) { null }
}

