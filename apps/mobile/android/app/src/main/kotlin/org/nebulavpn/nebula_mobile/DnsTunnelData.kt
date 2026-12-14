package org.nebulavpn.nebula_mobile

import java.io.EOFException
import java.io.IOException
import java.io.InputStream

/**
 * The DNS tunnel's pure helpers, kept apart from Android so plain JVM tests
 * reach them: address parsing, the geoip.dat reader and the scan's tally.
 * geoip.dat ships in the APK but is read as untrusted input all the same: a
 * damaged copy gives no ranges, never a crash or a wrong range.
 */
object DnsTunnelData {
    /** A dotted IPv4 address as a number, or null. Strict: four 0-255 decimals, no signs or spaces. */
    fun ipv4(text: String): Long? {
        val parts = text.split('.')
        if (parts.size != 4) return null
        var value = 0L
        for (part in parts) {
            if (part.isEmpty() || part.length > 3 || !part.all { it in '0'..'9' }) return null
            val octet = part.toInt()
            if (octet > 255) return null
            value = value * 256 + octet
        }
        return value
    }

    /**
     * The IPv4 address of "1.2.3.4" or "1.2.3.4:53", or null. A port must be
     * 1-65535. IPv6 resolvers are not placed (geoip's IR list is read for
     * IPv4 only), so they count as outside.
     */
    fun hostIpv4(address: String): Long? {
        val colon = address.indexOf(':')
        if (colon < 0) return ipv4(address)
        if (colon != address.lastIndexOf(':')) return null
        val port = address.substring(colon + 1)
        if (port.isEmpty() || port.length > 5 || !port.all { it in '0'..'9' } || port.toInt() !in 1..65535) {
            return null
        }
        return ipv4(address.substring(0, colon))
    }

    fun inRanges(ip: Long, ranges: List<LongArray>): Boolean = ranges.any { ip >= it[0] && ip <= it[1] }

    /**
     * Iran's IPv4 ranges from a geoip.dat stream (protobuf GeoIPList:
     * repeated GeoIP (1) of country_code (1) and repeated CIDR (2) of ip
     * bytes (1) and prefix (2)). Throws [IOException] on a damaged file.
     */
    fun iranRanges(input: InputStream): List<LongArray> {
        val ranges = mutableListOf<LongArray>()
        while (true) {
            val key = varint(input) ?: break
            if (key == (1L shl 3 or 2)) {
                parseEntry(bytes(input, MAX_ENTRY), ranges)
                if (ranges.isNotEmpty()) break
            } else {
                skipField(input, key)
            }
        }
        return ranges
    }

    // The largest GeoIP entry read whole; the real file's biggest is ~1 MB.
    private const val MAX_ENTRY = 16 shl 20

    private fun parseEntry(entry: ByteArray, ranges: MutableList<LongArray>) {
        val input = entry.inputStream()
        var country = ""
        val cidrs = mutableListOf<ByteArray>()
        while (true) {
            val key = varint(input) ?: break
            when {
                key == (1L shl 3 or 2) -> country = String(bytes(input, 16), Charsets.US_ASCII)
                key == (2L shl 3 or 2) -> cidrs += bytes(input, 64)
                else -> skipField(input, key)
            }
        }
        if (!country.equals("IR", ignoreCase = true)) return
        for (cidr in cidrs) {
            val inner = cidr.inputStream()
            var ip: ByteArray? = null
            var prefix = -1L
            while (true) {
                val key = varint(inner) ?: break
                when (key) {
                    1L shl 3 or 2 -> ip = bytes(inner, 16)
                    2L shl 3 -> prefix = varint(inner) ?: throw EOFException()
                    else -> skipField(inner, key)
                }
            }
            // An IPv6 entry, or one without a valid prefix, is left out.
            if (ip == null || ip.size != 4 || prefix !in 0..32) continue
            var start = 0L
            for (b in ip) start = start * 256 + (b.toInt() and 0xff)
            val size = 1L shl (32 - prefix.toInt())
            start = start and (size - 1).inv() and 0xffffffffL
            ranges += longArrayOf(start, start + size - 1)
        }
    }

    /** A protobuf varint, or null at a clean end of input. At most ten bytes. */
    fun varint(input: InputStream): Long? {
        var result = 0L
        for (i in 0 until 10) {
            val b = input.read()
            if (b < 0) {
                if (i == 0) return null
                throw EOFException()
            }
            result = result or ((b and 0x7f).toLong() shl (7 * i))
            if (b and 0x80 == 0) return result
        }
        throw IOException("varint too long")
    }

    private fun bytes(input: InputStream, limit: Int): ByteArray {
        val length = varint(input) ?: throw EOFException()
        if (length < 0 || length > limit) throw IOException("field too long")
        val into = ByteArray(length.toInt())
        var read = 0
        while (read < into.size) {
            val n = input.read(into, read, into.size - read)
            if (n < 0) throw EOFException()
            read += n
        }
        return into
    }

    private fun skipField(input: InputStream, key: Long) {
        when ((key and 7L).toInt()) {
            0 -> varint(input) ?: throw EOFException()
            1 -> skip(input, 8)
            2 -> {
                val length = varint(input) ?: throw EOFException()
                if (length < 0) throw IOException("negative length")
                skip(input, length)
            }
            5 -> skip(input, 4)
            else -> throw IOException("wire type ${key and 7L}")
        }
    }

    private fun skip(input: InputStream, count: Long) {
        var left = count
        while (left > 0) {
            val n = input.skip(left)
            if (n <= 0) {
                if (input.read() < 0) throw EOFException()
                left--
            } else {
                left -= n
            }
        }
    }

    /**
     * What a resolver scan found. Each resolver counts once, however often
     * the engine reports it, so tested never passes total.
     */
    class Tally(resolvers: String) {
        val total = resolvers.lineSequence().map { it.trim() }.filter { it.isNotEmpty() }.toSet().size
        private val seen = LinkedHashSet<String>()
        private val valid = LinkedHashSet<String>()

        /** Reads one engine line; true when it named a resolver not seen before. */
        @Synchronized
        fun read(line: String): Boolean {
            val good = after(line, "WD_SCAN event=valid resolver=")
            val bad = if (good == null) after(line, "WD_SCAN event=rejected resolver=") else null
            val resolver = good ?: bad ?: return false
            if (!seen.add(resolver)) {
                // Reported again: a later "valid" still counts as valid.
                if (good != null) valid += good
                return false
            }
            if (good != null) valid += good
            return true
        }

        @get:Synchronized val tested: Int get() = minOf(seen.size, total)
        @get:Synchronized val validList: List<String> get() = valid.toList()
        @get:Synchronized val seenList: List<String> get() = seen.toList()
        @get:Synchronized val validCount: Int get() = valid.size

        private fun after(line: String, marker: String): String? {
            val at = line.indexOf(marker)
            if (at < 0) return null
            return line.substring(at + marker.length).trim().split(' ')[0].takeIf { it.isNotEmpty() }
        }
    }
}
