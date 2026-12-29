package org.nebulavpn.nebula_mobile

import java.io.File
import java.security.MessageDigest
import java.security.SecureRandom

/**
 * The checks on what reaches this app from outside it, kept free of Android
 * so they can be tested on a plain JVM.
 */
object GuardedInputs {
    /** What the notification's button and the tile ask the activity for. */
    const val DISCONNECT_ACTION = "FROM_DISCONNECT_BTN"
    const val CONNECT_ACTION = "org.nebulavpn.CONNECT"

    /** The widget's and the icon menu's: whichever of the two applies. */
    const val TOGGLE_ACTION = "org.nebulavpn.TOGGLE"
    const val TOKEN_EXTRA = "NEBULA_DISCONNECT_TOKEN"

    /**
     * What a request from another app asks for, or null: the two public
     * actions, and only while the person allows them (off by default). They
     * carry no token, so any app can send them then.
     */
    fun outsideRequest(action: String?, allowed: Boolean): String? = when {
        !allowed -> null
        action == "org.nebulavpn.action.CONNECT" -> "connect"
        action == "org.nebulavpn.action.DISCONNECT" -> "disconnect"
        else -> null
    }

    /** Where the token lives (V2rayCoreManager.disconnectToken writes it too). */
    const val DISCONNECT_TOKEN_FILE = "disconnect_token"

    /**
     * Whether [given] is this app's own token. MainActivity is exported, so
     * any app can send its actions; only the notification's button and the
     * tile carry the token from the app's private files.
     */
    fun disconnectTokenMatches(filesDir: File, given: String?): Boolean {
        if (given.isNullOrEmpty()) {
            return false
        }
        return try {
            val expected = File(filesDir, DISCONNECT_TOKEN_FILE).readText(Charsets.US_ASCII).trim()
            expected.length == 64 &&
                MessageDigest.isEqual(
                    expected.toByteArray(Charsets.US_ASCII),
                    given.toByteArray(Charsets.US_ASCII),
                )
        } catch (error: Exception) {
            false
        }
    }

    /**
     * The token itself, made here when no tunnel's notification has made it
     * yet. Empty when it cannot be written: the app then only opens.
     */
    fun requestToken(filesDir: File): String {
        val file = File(filesDir, DISCONNECT_TOKEN_FILE)
        return try {
            file.takeIf { it.isFile }?.readText(Charsets.US_ASCII)?.trim()?.takeIf { it.length == 64 }
                ?: ByteArray(32).also { SecureRandom().nextBytes(it) }
                    .joinToString("") { "%02x".format(it) }
                    .also { file.writeText(it, Charsets.US_ASCII) }
        } catch (error: Exception) {
            ""
        }
    }

    /**
     * The update the app may hand to the installer: an existing `.apk`
     * directly inside the cache's `updates` folder, after resolving `..` and
     * links, or null. Anything else Dart passes is refused.
     */
    fun installableUpdate(cacheDir: File, path: String?): File? {
        val folder = File(cacheDir, "updates").canonicalFile
        val file = path?.let { File(it).canonicalFile } ?: return null
        return if (file.parentFile == folder && file.isFile && file.name.endsWith(".apk")) file else null
    }
}
