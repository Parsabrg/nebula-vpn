package org.nebulavpn.nebula_mobile

import java.io.ByteArrayOutputStream
import java.io.IOException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class DnsTunnelDataTest {
    private fun varint(v: Long, out: ByteArrayOutputStream) {
        var x = v
        while (x >= 0x80) { out.write(((x and 0x7f) or 0x80).toInt()); x = x ushr 7 }
        out.write(x.toInt())
    }

    private fun field(tag: Int, wire: Int, out: ByteArrayOutputStream) = varint((tag.toLong() shl 3) or wire.toLong(), out)

    private fun bytesField(tag: Int, body: ByteArray, out: ByteArrayOutputStream) {
        field(tag, 2, out); varint(body.size.toLong(), out); out.write(body)
    }

    private fun cidr(ip: ByteArray, prefix: Long, extra: (ByteArrayOutputStream) -> Unit = {}): ByteArray {
        val out = ByteArrayOutputStream()
        bytesField(1, ip, out)
        field(2, 0, out); varint(prefix, out)
        extra(out)
        return out.toByteArray()
    }

    private fun geoip(country: String, vararg cidrs: ByteArray, extra: (ByteArrayOutputStream) -> Unit = {}): ByteArray {
        val entry = ByteArrayOutputStream()
        bytesField(1, country.toByteArray(), entry)
        extra(entry)
        for (c in cidrs) bytesField(2, c, entry)
        val out = ByteArrayOutputStream()
        bytesField(1, entry.toByteArray(), out)
        return out.toByteArray()
    }

    private fun ip(vararg b: Int) = ByteArray(b.size) { b[it].toByte() }

    @Test
    fun addressesAreStrict() {
        assertEquals(0x01020304L, DnsTunnelData.ipv4("1.2.3.4"))
        for (bad in listOf("+1.2.3.4", "1.2.3", "1.2.3.4.5", "256.1.1.1", "1..3.4", " 1.2.3.4", "1.2.3.-4", "0001.2.3.4")) {
            assertNull(bad, DnsTunnelData.ipv4(bad))
        }
        assertEquals(0x01020304L, DnsTunnelData.hostIpv4("1.2.3.4:53"))
        for (bad in listOf("1.2.3.4:abc", "1.2.3.4:", "1.2.3.4:0", "1.2.3.4:65536", "1.2.3.4:+53", "[::1]:53", "2001:db8::1")) {
            assertNull(bad, DnsTunnelData.hostIpv4(bad))
        }
    }

    @Test
    fun readsIransRanges() {
        val file = geoip("US", cidr(ip(8, 8, 8, 0), 24)) +
            geoip("IR", cidr(ip(5, 160, 0, 0), 14), cidr(ip(2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0), 32))
        val ranges = DnsTunnelData.iranRanges(file.inputStream())
        assertEquals(1, ranges.size)
        assertTrue(DnsTunnelData.inRanges(DnsTunnelData.ipv4("5.163.255.255")!!, ranges))
        assertFalse(DnsTunnelData.inRanges(DnsTunnelData.ipv4("5.164.0.0")!!, ranges))
        assertFalse(DnsTunnelData.inRanges(DnsTunnelData.ipv4("8.8.8.8")!!, ranges))
    }

    @Test
    fun aPrefixOutside0To32IsLeftOut() {
        for (prefix in listOf(33L, 64L, 1L shl 40)) {
            val ranges = DnsTunnelData.iranRanges(geoip("IR", cidr(ip(5, 160, 0, 0), prefix)).inputStream())
            assertTrue("prefix $prefix", ranges.isEmpty())
        }
        val all = DnsTunnelData.iranRanges(geoip("IR", cidr(ip(5, 160, 0, 0), 0)).inputStream())
        assertEquals(0L, all.single()[0]); assertEquals(0xffffffffL, all.single()[1])
    }

    @Test
    fun otherWireTypesAreSkipped() {
        // Fields a newer geoip.dat may add (fixed64, fixed32, varint), at every level.
        val extras: (ByteArrayOutputStream) -> Unit = { out ->
            field(9, 1, out); out.write(ByteArray(8))
            field(10, 5, out); out.write(ByteArray(4))
            field(11, 0, out); varint(300, out)
        }
        val top = ByteArrayOutputStream()
        extras(top)
        val file = top.toByteArray() + geoip("IR", cidr(ip(5, 160, 0, 0), 14, extras), extra = extras)
        assertEquals(1, DnsTunnelData.iranRanges(file.inputStream()).size)
    }

    @Test
    fun aDamagedFileFailsCleanly() {
        val good = geoip("IR", cidr(ip(5, 160, 0, 0), 14))
        val huge = ByteArrayOutputStream().also { field(1, 2, it); varint(1L shl 40, it) }.toByteArray()
        val longVarint = ByteArray(11) { 0xff.toByte() }
        val badWire = ByteArrayOutputStream().also { field(1, 3, it) }.toByteArray()
        for (bad in listOf(good.copyOf(good.size - 3), huge, longVarint, badWire)) {
            try {
                DnsTunnelData.iranRanges(bad.inputStream())
                fail("read a damaged file")
            } catch (_: IOException) {
            }
        }
    }

    @Test
    fun eachResolverCountsOnce() {
        val tally = DnsTunnelData.Tally("1.1.1.1\n\n8.8.8.8\n8.8.8.8\n 9.9.9.9 \n")
        assertEquals(3, tally.total)
        assertTrue(tally.read("x WD_SCAN event=valid resolver=1.1.1.1 rtt=3"))
        assertFalse(tally.read("WD_SCAN event=valid resolver=1.1.1.1"))
        assertTrue(tally.read("WD_SCAN event=rejected resolver=8.8.8.8"))
        assertFalse(tally.read("WD_SCAN event=rejected resolver=8.8.8.8"))
        assertFalse(tally.read("unrelated line"))
        assertFalse(tally.read("WD_SCAN event=valid resolver="))
        assertTrue(tally.read("WD_SCAN event=valid resolver=4.4.4.4"))
        assertEquals(1 + 1, tally.validCount)
        assertEquals(3, tally.tested)
        tally.read("WD_SCAN event=valid resolver=5.5.5.5")
        // Never more tested than there were resolvers.
        assertEquals(3, tally.tested)
    }
}
