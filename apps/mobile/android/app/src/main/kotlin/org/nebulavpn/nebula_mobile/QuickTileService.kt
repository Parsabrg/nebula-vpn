package org.nebulavpn.nebula_mobile

import android.annotation.SuppressLint
import android.app.PendingIntent
import android.content.Intent
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService

/**
 * The Quick Settings tile: on while this app's tunnel is up, and a tap
 * connects or disconnects.
 *
 * The tap opens the app and asks there, as the notification's Disconnect
 * does. Disconnecting in the app also takes this device's key off the server,
 * and connecting needs a key the app gets from it: neither can be done from
 * here without keeping a key after a disconnect.
 */
class QuickTileService : TileService() {
    /** The pull-down opened: the only moment the tile is looked at. */
    override fun onStartListening() {
        val tile = qsTile ?: return
        tile.state = if (VpnState.tunnelUp(this)) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
        tile.updateTile()
    }

    override fun onClick() {
        // On a locked phone Android asks for the unlock first: whoever holds
        // it must not be able to turn the VPN off.
        if (isLocked) unlockAndRun { openApp() } else openApp()
    }

    @SuppressLint("StartActivityAndCollapseDeprecated") // The replacement needs Android 14.
    private fun openApp() {
        val intent = Intent(this, MainActivity::class.java)
            .setAction(
                if (VpnState.tunnelUp(this)) GuardedInputs.DISCONNECT_ACTION else GuardedInputs.CONNECT_ACTION,
            )
            .putExtra(GuardedInputs.TOKEN_EXTRA, GuardedInputs.requestToken(filesDir))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startActivityAndCollapse(
                PendingIntent.getActivity(
                    this,
                    2,
                    intent,
                    PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
                ),
            )
        } else {
            @Suppress("DEPRECATION")
            startActivityAndCollapse(intent)
        }
    }
}
