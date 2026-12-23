package org.nebulavpn.nebula_mobile

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.telephony.SubscriptionManager
import android.telephony.TelephonyManager
import android.util.Log
import dev.amirzr.flutter_v2ray_client.v2ray.core.V2rayCoreManager
import java.io.BufferedInputStream
import java.util.concurrent.TimeUnit

/**
 * The DNS tunnel's native helpers (plan 10): resolver tests with progress
 * and Stop, which network the phone is on, and which addresses are in Iran.
 */
object DnsTunnelNative {
    private class Scan(val process: Process, val tally: DnsTunnelData.Tally) {
        @Volatile var done = false
        @Volatile var error: String? = null
    }

    @Volatile private var scan: Scan? = null

    /**
     * Starts the engine's -scan-only run (one at a time; a new one stops the
     * old and waits for it to exit). It stops by itself once [stopAfter]
     * resolvers carry the tunnel. The app is outside its own VPN, so it
     * tests the real network.
     */
    @Synchronized
    fun start(context: Context, config: String, resolvers: String, stopAfter: Int) {
        scan?.let { old ->
            old.process.destroy()
            if (!old.process.waitFor(2, TimeUnit.SECONDS)) old.process.destroyForcibly()
        }
        val tally = DnsTunnelData.Tally(resolvers)
        val enough = stopAfter.coerceAtLeast(1)
        val process = V2rayCoreManager.startCottenDns(context, config, resolvers, true)
            ?: throw IllegalStateException("engine missing")
        // stderr is merged into this stream (redirectErrorStream), so reading
        // it is enough to keep the engine from blocking on a full pipe.
        val current = Scan(process, tally)
        scan = current
        Thread({
            try {
                process.inputStream.bufferedReader().forEachLine { line ->
                    Log.i("CottenDNS-Scan", line)
                    if (tally.read(line) && tally.validCount >= enough) process.destroy()
                }
            } catch (_: java.io.IOException) {
                // Stopped: what was found is kept.
            } catch (e: Exception) {
                current.error = e.message ?: "scan failed"
            } finally {
                // Reaped, so no zombie is left behind.
                if (!process.waitFor(2, TimeUnit.SECONDS)) process.destroyForcibly()
                current.done = true
            }
        }, "CottenDNS_Scan").start()
    }

    fun progress(): Map<String, Any?> {
        val current = scan ?: return mapOf("done" to true, "tested" to 0, "total" to 0)
        return mapOf(
            "tested" to current.tally.tested,
            "total" to current.tally.total,
            "valid" to current.tally.validList,
            "seen" to current.tally.seenList,
            "done" to current.done,
            "error" to current.error,
        )
    }

    /**
     * Stops the scan; what it found stays readable. Its thread reaps the
     * process. Behind a [start] still waiting for the scan before it, so the
     * one it is about to begin is stopped too.
     */
    @Synchronized
    fun stop() {
        scan?.process?.destroy()
    }

    /**
     * "wifi", "mobile-<MCC><MNC>" for the carrier carrying mobile data, or
     * "other": the network the phone's traffic leaves on. No permission:
     * Wi-Fi names need location, so Wi-Fi is one.
     *
     * The system default network when it is not a VPN; under a VPN (this
     * app's own), the one the VPN runs over: a validated network, Wi-Fi
     * before mobile data as Android prefers it. A Wi-Fi that is joined but
     * has no working internet is not "wifi" here, so the data-heavy full
     * scan does not run on mobile data by mistake.
     */
    fun networkKey(context: Context): String =
        try {
            networkKeyOrThrow(context)
        } catch (e: Exception) {
            // SecurityException or a vendor's own: one network key less, not a crash.
            Log.w("CottenDNS", "network unknown: ${e.message}")
            "other"
        }

    private fun networkKeyOrThrow(context: Context): String {
        val manager = context.getSystemService(ConnectivityManager::class.java) ?: return "other"
        val active = manager.activeNetwork?.let { manager.getNetworkCapabilities(it) }
        val carrying = if (active != null && !active.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
            active
        } else {
            @Suppress("DEPRECATION")
            val under = manager.allNetworks.mapNotNull { manager.getNetworkCapabilities(it) }
                .filter {
                    it.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
                        it.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) &&
                        !it.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
                }
            under.firstOrNull { it.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) }
                ?: under.firstOrNull { it.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) }
                ?: return "other"
        }
        return when {
            carrying.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
            carrying.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "mobile${operator(context)}"
            else -> "other"
        }
    }

    /** "-<MCC><MNC>" of the SIM carrying mobile data, or "" when unknown. */
    private fun operator(context: Context): String =
        try {
            val id = SubscriptionManager.getDefaultDataSubscriptionId()
            val base = context.getSystemService(TelephonyManager::class.java)
            val telephony = if (id == SubscriptionManager.INVALID_SUBSCRIPTION_ID) base else base?.createForSubscriptionId(id)
            val code = telephony?.networkOperator.orEmpty()
            // MCC (3) + MNC (2-3) digits; anything else is not a carrier code.
            if (code.length in 5..6 && code.all { it in '0'..'9' }) "-$code" else ""
        } catch (_: Exception) {
            ""
        }

    /** The resolvers the running DNS tunnel uses now (the engine reports them). */
    fun active(context: Context): List<String> =
        try {
            java.io.File(java.io.File(context.filesDir, "cottendns"), "active.txt")
                .readText().split(',').map { it.trim() }.filter { it.isNotEmpty() }
        } catch (_: Exception) {
            emptyList()
        }

    /** The phone's Wi-Fi is up (the full scan runs only there). */
    fun onWifi(context: Context): Boolean = networkKey(context) == "wifi"

    // Iran's IPv4 ranges from Xray's own geoip.dat, read once: (start, end).
    // A failed read is not kept, so the next call tries again.
    @Volatile private var iran: List<LongArray>? = null

    /**
     * For each address ("1.2.3.4" or "1.2.3.4:53"), whether it is in Iran.
     * IPv6 resolvers count as outside: only IR's IPv4 ranges are read.
     */
    fun inIran(context: Context, addresses: List<String>): List<Boolean> {
        val ranges = iran ?: loadIran(context).also { if (it.isNotEmpty()) iran = it }
        return addresses.map { address ->
            val ip = DnsTunnelData.hostIpv4(address.trim())
            ip != null && DnsTunnelData.inRanges(ip, ranges)
        }
    }

    private fun loadIran(context: Context): List<LongArray> =
        try {
            BufferedInputStream(context.assets.open("geoip.dat"), 1 shl 16).use {
                DnsTunnelData.iranRanges(it)
            }
        } catch (e: Exception) {
            Log.w("CottenDNS", "geoip.dat unreadable: ${e.message}")
            emptyList()
        } catch (e: OutOfMemoryError) {
            Log.w("CottenDNS", "geoip.dat too large: ${e.message}")
            emptyList()
        }
}
