package org.nebulavpn.nebula_mobile

import android.app.Application
import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.ShortcutInfo
import android.content.pm.ShortcutManager
import android.graphics.drawable.Icon
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.widget.RemoteViews

/**
 * The home-screen widget: whether the tunnel is up, and a tap that connects
 * or disconnects the way the Quick Settings tile does, through the app.
 *
 * What a tap does is decided when it arrives (GuardedInputs.TOGGLE_ACTION),
 * never by what the widget last showed.
 */
class TunnelWidget : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        manager.updateAppWidget(ids, views(context))
    }

    companion object {
        fun toggleIntent(context: Context): Intent = Intent(context, MainActivity::class.java)
            .setAction(GuardedInputs.TOGGLE_ACTION)
            .putExtra(GuardedInputs.TOKEN_EXTRA, GuardedInputs.requestToken(context.filesDir))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

        private fun views(context: Context): RemoteViews {
            val up = VpnState.tunnelUp(context)
            return RemoteViews(context.packageName, R.layout.tunnel_widget).apply {
                setTextViewText(R.id.widget_state, context.getString(if (up) R.string.widget_on else R.string.widget_off))
                setInt(
                    R.id.widget_icon,
                    "setBackgroundResource",
                    if (up) R.drawable.widget_icon_on else R.drawable.widget_icon_off,
                )
                setInt(
                    R.id.widget_icon,
                    "setColorFilter",
                    context.getColor(if (up) R.color.widget_icon_on else R.color.widget_text),
                )
                setOnClickPendingIntent(
                    R.id.widget_root,
                    PendingIntent.getActivity(
                        context,
                        3,
                        toggleIntent(context),
                        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
                    ),
                )
            }
        }

        fun refresh(context: Context) {
            val manager = AppWidgetManager.getInstance(context) ?: return
            val ids = manager.getAppWidgetIds(ComponentName(context, TunnelWidget::class.java))
            if (ids.isNotEmpty()) manager.updateAppWidget(ids, views(context))
        }

        /** The same tap, in the menu of the app's icon. */
        fun offerShortcut(context: Context) {
            try {
                context.getSystemService(ShortcutManager::class.java)?.dynamicShortcuts = listOf(
                    ShortcutInfo.Builder(context, "toggle")
                        .setShortLabel(context.getString(R.string.shortcut_toggle))
                        .setIcon(Icon.createWithResource(context, R.drawable.ic_shortcut_toggle))
                        .setIntent(toggleIntent(context))
                        .build(),
                )
            } catch (error: RuntimeException) {
                // Some launchers and work profiles refuse; the app is the same without it.
                Log.w("TunnelWidget", "No shortcut: ${error.javaClass.simpleName}")
            }
        }
    }
}

/**
 * Keeps the widget right with the app closed: every process of this app, the
 * VPN's own among them, hears a VPN come up and go away.
 */
class NebulaApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        val main = Handler(Looper.getMainLooper())
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) = changed()

            override fun onLost(network: Network) = changed()

            /** Now, and again once Android and the VPN service have settled. */
            private fun changed() {
                main.post { TunnelWidget.refresh(this@NebulaApplication) }
                main.postDelayed({ TunnelWidget.refresh(this@NebulaApplication) }, 1000)
            }
        }
        try {
            getSystemService(ConnectivityManager::class.java)?.registerNetworkCallback(
                NetworkRequest.Builder()
                    .addTransportType(NetworkCapabilities.TRANSPORT_VPN)
                    .removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                    .build(),
                callback,
            )
        } catch (error: RuntimeException) {
            // Android still refreshes the widget every half hour.
            Log.w("TunnelWidget", "Not following the VPN: ${error.javaClass.simpleName}")
        }
    }
}
