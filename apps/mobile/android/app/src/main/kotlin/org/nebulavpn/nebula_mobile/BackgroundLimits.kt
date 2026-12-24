package org.nebulavpn.nebula_mobile

import android.app.ActivityManager
import android.content.Context
import android.net.ConnectivityManager
import android.os.Build
import android.os.PowerManager

/**
 * The phone's own settings that can hold the VPN back while Nebula is off
 * screen, as the names BackgroundLimit has in Dart. Only read, never changed.
 */
internal object BackgroundLimits {
    fun on(context: Context): List<String> {
        val power = context.getSystemService(PowerManager::class.java)
        val network = context.getSystemService(ConnectivityManager::class.java)
        val activity = context.getSystemService(ActivityManager::class.java)
        return buildList {
            if (power.isPowerSaveMode && !power.isIgnoringBatteryOptimizations(context.packageName)) {
                add("batterySaver")
            }
            // "Enabled" is for an app without the exception: one allowed
            // unrestricted data is told "whitelisted".
            if (network.restrictBackgroundStatus == ConnectivityManager.RESTRICT_BACKGROUND_STATUS_ENABLED) {
                add("dataSaver")
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P && activity.isBackgroundRestricted) {
                add("background")
            }
        }
    }
}
