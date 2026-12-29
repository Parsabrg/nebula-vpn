package org.nebulavpn.nebula_mobile

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class WidgetWordsTest {
    private val saved = mapOf(
        "state" to "Reconnecting", "on" to true, "safe" to false,
        "server" to "Germany", "protocol" to "Trojan",
        "nextServer" to "Germany", "nextProtocol" to "Automatic",
    )

    @Test
    fun androidSaysWhetherItIsUp() {
        val up = widgetWords(saved, true) { it }
        assertEquals("Reconnecting", up.state)
        assertEquals("Trojan", up.protocol)
        assertEquals("disconnect", up.action)
        assertFalse(up.safe)
        // The tunnel went away with the app closed: the old word goes too.
        val down = widgetWords(saved + ("state" to "Protected"), false) { it }
        assertEquals("wordOff", down.state)
        assertEquals("Automatic", down.protocol)
        assertEquals("connect", down.action)
        assertTrue(widgetWords(emptyMap<String, Any>(), true) { it }.safe)
    }
}
