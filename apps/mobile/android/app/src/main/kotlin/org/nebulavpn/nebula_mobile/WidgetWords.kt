package org.nebulavpn.nebula_mobile

/** What the widget's lines say. */
data class WidgetShown(
    val state: String,
    val server: String,
    val protocol: String,
    val action: String,
    val safe: Boolean,
)

/** Longer than any connect: an app that died mid-connect says it for good. */
private const val BUSY_LIMIT_MS = 5 * 60 * 1000L

/**
 * The app's [saved] words against what Android says now. Whether the VPN is
 * [up] is Android's answer alone: words saved before it came up or went away
 * give way to plain On or Off. [fallback] is used before the app has run.
 */
fun widgetWords(
    saved: Map<String, *>,
    up: Boolean,
    ageMs: Long = 0,
    fallback: (String) -> String,
): WidgetShown {
    fun text(key: String) = saved[key] as? String ?: ""
    fun word(key: String) = text(key).ifEmpty { fallback(key) }
    val stale = saved["busy"] == true && ageMs > BUSY_LIMIT_MS
    val current = saved["on"] == up && !stale
    val connecting = !up && saved["busy"] == true && !stale
    return WidgetShown(
        state = if (current || connecting) word("state".takeIf { text("state").isNotEmpty() } ?: "wordOff")
        else word(if (up) "wordOn" else "wordOff"),
        server = text(if (up || connecting) "server" else "nextServer").ifEmpty { text("nextServer") },
        protocol = text(if (up || connecting) "protocol" else "nextProtocol"),
        action = word(if (up) "disconnect" else "connect"),
        // Lit only for a connection the app last called safe, or one it has
        // not spoken about yet.
        safe = up && (!current || saved["safe"] == true),
    )
}
