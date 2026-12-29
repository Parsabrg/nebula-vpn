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
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.View
import android.widget.RemoteViews
import java.io.File
import java.io.IOException
import org.json.JSONException
import org.json.JSONObject

/**
 * The home-screen widget: whether the tunnel is up, and a tap that connects
 * or disconnects the way the Quick Settings tile does, through the app.
 *
 * What a tap does is decided when it arrives (GuardedInputs.TOGGLE_ACTION),
 * never by what the widget last showed.
 */
class TunnelWidget : AppWidgetProvider() {
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        for (id in ids) manager.updateAppWidget(id, views(context, manager, id))
    }

    /** Resized: the small layout and the large one are two sets of views. */
    override fun onAppWidgetOptionsChanged(
        context: Context,
        manager: AppWidgetManager,
        id: Int,
        options: Bundle,
    ) {
        manager.updateAppWidget(id, views(context, manager, id))
    }

    companion object {
        fun toggleIntent(context: Context): Intent = Intent(context, MainActivity::class.java)
            .setAction(GuardedInputs.TOGGLE_ACTION)
            .putExtra(GuardedInputs.TOKEN_EXTRA, GuardedInputs.requestToken(context.filesDir))
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

        /**
         * A file, not SharedPreferences: the VPN's process draws the widget
         * too, and a preference it read once never changes under it.
         */
        private fun savedFile(context: Context) = File(context.filesDir, "widget.json")

        /** The app's words, kept for when it is closed. */
        fun save(context: Context, words: Map<*, *>) {
            try {
                val next = File(context.filesDir, "widget.json.new")
                next.writeText(JSONObject(words).toString())
                next.renameTo(savedFile(context))
            } catch (error: IOException) {
                Log.w("TunnelWidget", "Not kept: ${error.javaClass.simpleName}")
            }
            refresh(context)
        }

        private fun saved(context: Context): Map<String, Any> = try {
            val words = JSONObject(savedFile(context).readText())
            words.keys().asSequence().associateWith { words.get(it) }
        } catch (error: IOException) {
            emptyMap()
        } catch (error: JSONException) {
            emptyMap()
        }

        private fun views(context: Context, manager: AppWidgetManager, id: Int): RemoteViews {
            // Android 8 has no layouts by size of its own. The phone held
            // upright: the smallest width, the largest height.
            val options = manager.getAppWidgetOptions(id)
            val large = options.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH) >= 200 &&
                options.getInt(AppWidgetManager.OPTION_APPWIDGET_MAX_HEIGHT) >= 110
            val up = VpnState.tunnelUp(context)
            val words = saved(context)
            val shown = widgetWords(
                words, up, System.currentTimeMillis() - savedFile(context).lastModified(),
            ) { key ->
                context.getString(
                    when (key) {
                        "wordOn" -> R.string.widget_on
                        "wordOff" -> R.string.widget_off
                        "connect" -> R.string.widget_connect
                        else -> R.string.widget_disconnect
                    },
                )
            }
            // Two rows need their height, more of it with large system text.
            val font = context.resources.configuration.fontScale
            val height = options.getInt(AppWidgetManager.OPTION_APPWIDGET_MAX_HEIGHT)
            val tall = large && height >= 74 + 80 * font
            val rtl = words["rtl"] == true
            val layout = when {
                tall -> if (rtl) R.layout.tunnel_widget_tall_rtl else R.layout.tunnel_widget_tall
                large -> if (rtl) R.layout.tunnel_widget_large_rtl else R.layout.tunnel_widget_large
                else -> R.layout.tunnel_widget
            }
            return RemoteViews(context.packageName, layout).apply {
                setTextViewText(R.id.widget_state, shown.state)
                setInt(
                    R.id.widget_icon,
                    "setBackgroundResource",
                    if (shown.safe) R.drawable.widget_icon_on else R.drawable.widget_icon_off,
                )
                setInt(
                    R.id.widget_icon,
                    "setColorFilter",
                    context.getColor(if (shown.safe) R.color.widget_icon_on else R.color.widget_text),
                )
                val toggle = PendingIntent.getActivity(context, 3, toggleIntent(context), FLAGS)
                if (large) {
                    // Two lines, one of each colour: a colour set from here would
                    // stay when the phone changes between light and dark.
                    setTextViewText(R.id.widget_state_ok, shown.state)
                    setViewVisibility(R.id.widget_state_ok, if (shown.safe) View.VISIBLE else View.GONE)
                    setViewVisibility(R.id.widget_state, if (shown.safe) View.GONE else View.VISIBLE)
                    // With large system text the words need the icon's room.
                    // Beside the button, a narrow one needs it too.
                    val roomy = font <= 1.1f &&
                        (tall || options.getInt(AppWidgetManager.OPTION_APPWIDGET_MIN_WIDTH) >= 340)
                    setViewVisibility(R.id.widget_icon, if (roomy) View.VISIBLE else View.GONE)
                    setTextViewText(R.id.widget_server, shown.server)
                    setViewVisibility(R.id.widget_server, if (shown.server.isEmpty()) View.GONE else View.VISIBLE)
                    setTextViewText(R.id.widget_protocol, shown.protocol)
                    setViewVisibility(R.id.widget_protocol, if (shown.protocol.isEmpty()) View.GONE else View.VISIBLE)
                    setTextViewText(R.id.widget_button, shown.action)
                    // Shrunk to fit, a single word must not break in two.
                    setInt(R.id.widget_button, "setMaxLines", if (' ' in shown.action) 2 else 1)
                    setOnClickPendingIntent(R.id.widget_button, toggle)
                    val open = Intent(context, MainActivity::class.java)
                        .setAction(Intent.ACTION_MAIN)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    setOnClickPendingIntent(R.id.widget_root, PendingIntent.getActivity(context, 4, open, FLAGS))
                } else {
                    setOnClickPendingIntent(R.id.widget_root, toggle)
                }
            }
        }

        private const val FLAGS = PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT

        fun refresh(context: Context) {
            val manager = AppWidgetManager.getInstance(context) ?: return
            for (id in manager.getAppWidgetIds(ComponentName(context, TunnelWidget::class.java))) {
                manager.updateAppWidget(id, views(context, manager, id))
            }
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
