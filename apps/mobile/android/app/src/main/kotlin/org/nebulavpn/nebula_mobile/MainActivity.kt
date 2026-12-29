package org.nebulavpn.nebula_mobile

import android.app.KeyguardManager
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.BitmapDrawable
import android.graphics.drawable.Drawable
import android.net.TrafficStats
import android.net.VpnService
import android.os.Build
import android.os.Bundle
import android.os.PersistableBundle
import android.view.WindowManager
import android.provider.Settings
import com.wireguard.android.backend.Backend
import com.wireguard.android.backend.GoBackend
import com.wireguard.android.backend.Tunnel
import com.wireguard.config.Config
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.BufferedReader
import java.io.ByteArrayOutputStream
import java.io.StringReader

/**
 * Bridges Dart's connect/disconnect calls to the official WireGuard Android
 * tunnel library (wireguard-go via JNI, [GoBackend]) rather than
 * reimplementing the protocol -- the same reuse-the-real-thing approach the
 * Windows client takes by shelling out to the official wireguard.exe.
 */
class MainActivity : FlutterActivity() {
    private val channelName = "org.nebulavpn/wireguard_tunnel"
    private val vpnPrepareRequestCode = 8743
    private val saveDocumentRequestCode = 8744
    private val confirmOwnerRequestCode = 8745

    private lateinit var backend: Backend

    companion object {
        private var sharedBackend: Backend? = null
    }
    private var pendingPrepareResult: MethodChannel.Result? = null
    private var pendingOwner: MethodChannel.Result? = null
    private var pendingDocument: Pair<ByteArray, MethodChannel.Result>? = null
    private var tunnelChannel: MethodChannel? = null

    /**
     * "connect" or "disconnect" when the Quick Settings tile or the tunnel
     * notification's Disconnect button opened this activity, until the Dart
     * side takes it.
     *
     * The plugin's button launches the app rather than stopping the service
     * itself, and nothing handled that, so the button only ever opened the
     * app. Taken rather than pushed alone: on a cold start the tap arrives
     * before Dart is listening.
     */
    private var tunnelRequest: String? = null

    /** The pairing link that opened this activity, until the Dart side takes
     * it: on a cold start it arrives before Dart is listening. */
    private var openedLink: String? = null
    private var linksChannel: MethodChannel? = null

    /** One fixed tunnel identity -- this app manages exactly one WireGuard
     * peer per device, never multiple concurrent tunnels. */
    private object NebulaTunnel : Tunnel {
        override fun getName(): String = "nebula"

        override fun onStateChange(newState: Tunnel.State) {
            // No UI currently reads live tunnel state beyond connect/disconnect
            // completing; add a state stream here if that becomes needed.
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // One backend for the whole process, not one per activity. The
        // backend is what knows which tunnel it brought up, and the tunnel
        // outlives the activity: a fresh backend in a reopened app answered
        // "nothing running" and could not take the tunnel down.
        TunnelWidget.offerShortcut(this)
        backend = sharedBackend ?: GoBackend(applicationContext).also { sharedBackend = it }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "org.nebulavpn/links")
            .also { linksChannel = it }
            .setMethodCallHandler { call: MethodCall, result: MethodChannel.Result ->
                if (call.method == "takeLink") {
                    result.success(openedLink)
                    openedLink = null
                } else {
                    result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .also { tunnelChannel = it }
            .setMethodCallHandler { call: MethodCall, result: MethodChannel.Result ->
                when (call.method) {
                    "requestPermission" -> requestPermission(result)
                    "hasPermission" -> result.success(VpnState.consentHeld(this))
                    "vpnOwner" -> result.success(VpnState.owner(this))
                    "hasNetwork" -> result.success(VpnState.hasNetwork(this))
                    "backgroundLimits" -> result.success(BackgroundLimits.on(this))
                    "copySensitive" -> {
                        copySensitive(call.argument<String>("text") ?: "")
                        result.success(null)
                    }
                    "saveDocument" -> saveDocument(
                        call.argument<String>("name"), call.argument<ByteArray>("bytes"), result,
                    )
                    "setWidget" -> {
                        TunnelWidget.save(this, call.arguments as Map<*, *>)
                        result.success(null)
                    }
                    "setSecure" -> {
                        // Keeps links and keys out of screenshots and the
                        // recent-apps preview while such a screen is open.
                        if (call.argument<Boolean>("secure") == true) {
                            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        } else {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        }
                        result.success(null)
                    }
                    "confirmOwner" -> confirmOwner(call.argument<String>("title"), result)
                    "takeTunnelRequest" -> {
                        result.success(tunnelRequest)
                        tunnelRequest = null
                    }
                    "connect" -> connect(call.argument("config"), result)
                    "disconnect" -> disconnect(result)
                    "readTraffic" -> readTraffic(result)
                    "wireguardHandshake" -> wireguardHandshake(result)
                    "readTunTraffic" -> readTunTraffic(result)
                    "openVpnSettings" -> openVpnSettings(result)
                    "killSwitch" -> result.success(killSwitchState())
                    "appVersion" -> result.success(
                        packageManager.getPackageInfo(packageName, 0).versionName,
                    )
                    "openUrl" -> openUrl(call.argument("url"), result)
                    "primaryAbi" -> result.success(Build.SUPPORTED_ABIS.firstOrNull())
                    "updateDirectory" -> result.success(
                        java.io.File(cacheDir, "updates").also { it.mkdirs() }.absolutePath,
                    )
                    // Where a newer list of local sites is kept (Utilities).
                    "listsDirectory" -> result.success(
                        java.io.File(filesDir, "lists").absolutePath,
                    )
                    // Where Aether keeps its WARP identities (V2rayCoreManager).
                    "aetherDirectory" -> result.success(
                        java.io.File(filesDir, "aether").absolutePath,
                    )
                    "shareApp" -> inBackground(result, "share_failed") {
                        shareApp(call.argument<String>("title"))
                        null
                    }
                    "installApk" -> installApk(call.argument("path"), result)
                    "installedApps" -> inBackground(result, "unreadable") { installedApps() }
                    "onWifi" -> result.success(DnsTunnelNative.onWifi(this))
                    "networkKey" -> result.success(DnsTunnelNative.networkKey(this))
                    "dnsTunnelActive" -> result.success(DnsTunnelNative.active(this))
                    // Waits for the scan before it to end, up to two seconds.
                    "dnsTunnelScanStart" -> inBackground(result, "scan_failed") {
                        DnsTunnelNative.start(
                            this,
                            call.argument<String>("config")!!,
                            call.argument<String>("resolvers")!!,
                            call.argument<Int>("stopAfter") ?: Int.MAX_VALUE,
                        )
                        null
                    }
                    "dnsTunnelScanProgress" -> result.success(DnsTunnelNative.progress())
                    "dnsTunnelScanStop" -> inBackground(result, "scan_failed") {
                        DnsTunnelNative.stop()
                        null
                    }
                    "inIran" -> inBackground(result, "unreadable") {
                        DnsTunnelNative.inIran(this, call.argument<List<String>>("addresses").orEmpty())
                    }
                    // Kept across reinstalls (per signing key and user); the
                    // Dart side hashes it before it leaves the phone.
                    "hardwareId" -> result.success(
                        Settings.Secure.getString(contentResolver, Settings.Secure.ANDROID_ID),
                    )
                    // The name a new device is given in Devices: maker and
                    // model, e.g. "Xiaomi 2201117TG", the maker left out when
                    // the model already starts with it ("Pixel 8" stays).
                    "deviceModel" -> {
                        val maker = Build.MANUFACTURER.replaceFirstChar { it.uppercase() }
                        val model = Build.MODEL.trim()
                        result.success(
                            if (model.startsWith(maker, ignoreCase = true)) model else "$maker $model",
                        )
                    }
                    "appIcon" -> inBackground(result, "unreadable") {
                        appIcon(call.argument<String>("packageName"))
                    }
                    else -> result.notImplemented()
                }
            }
    }

    /**
     * Answers a call from a thread of its own, so slow work never holds up
     * the screen. An OutOfMemoryError (a huge app icon) fails the one call,
     * not the app.
     */
    private fun inBackground(result: MethodChannel.Result, code: String, work: () -> Any?) {
        Thread {
            try {
                val answer = work()
                runOnUiThread { result.success(answer) }
            } catch (error: Exception) {
                runOnUiThread { result.error(code, error.message, null) }
            } catch (error: OutOfMemoryError) {
                runOnUiThread { result.error(code, "out of memory", null) }
            }
        }.start()
    }

    /** Android requires per-app, per-install user consent before any
     * VpnService can run -- this must complete (and be granted) before
     * `connect` is ever called. */
    private fun requestPermission(result: MethodChannel.Result) {
        val intent = VpnService.prepare(this)
        if (intent == null) {
            result.success(true)
            return
        }
        // Asked again while the dialog is up: the first question still gets an
        // answer, or its caller would wait forever.
        pendingPrepareResult?.success(false)
        pendingPrepareResult = result
        startActivityForResult(intent, vpnPrepareRequestCode)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // A recreated activity is handed its original intent again; only a
        // fresh launch can be a tap.
        if (savedInstanceState == null) {
            noteTunnelRequest(intent)
            // Reopened from the recent apps, the old link comes along again.
            if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY == 0) {
                openedLink = pairingLink(intent)
            }
        }
    }

    private fun pairingLink(intent: Intent): String? =
        intent.data?.takeIf { intent.action == Intent.ACTION_VIEW && it.scheme == "nebula" }?.toString()

    /**
     * Back on the first screen leaves the app running, as Home does.
     *
     * Closing it ended the Dart side while the VPN service ran on: pressed
     * during a connect, the tunnel still came up with nothing on record of
     * it, and the reopened app said "Off" over a running VPN.
     */
    override fun popSystemNavigator(): Boolean = moveTaskToBack(true)

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        if (noteTunnelRequest(intent)) {
            // Already running: tell Dart there is something to take.
            tunnelChannel?.invokeMethod("tunnelRequested", null)
        }
        pairingLink(intent)?.let { linksChannel?.invokeMethod("linkOpened", it) }
    }

    /**
     * A credential on the clipboard, marked sensitive: Android 13 and later
     * keep it out of the clipboard preview and keyboard suggestions.
     * Cleared after a minute from Dart.
     */
    private fun copySensitive(text: String) {
        val clipboard = getSystemService(ClipboardManager::class.java) ?: return
        val clip = ClipData.newPlainText("Nebula", text)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            clip.description.extras = PersistableBundle().apply {
                putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true)
            }
        }
        clipboard.setPrimaryClip(clip)
    }

    private fun noteTunnelRequest(intent: Intent?): Boolean {
        // Reopened from the recent apps, an old request comes along again.
        val fresh = intent != null && intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY == 0
        val allowed = getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
            .getBoolean("flutter.nebula.other_apps", false)
        GuardedInputs.outsideRequest(intent?.action, allowed && fresh)?.let {
            intent?.action = Intent.ACTION_MAIN
            tunnelRequest = it
            return true
        }
        val request = when (intent?.action) {
            GuardedInputs.DISCONNECT_ACTION -> "disconnect"
            GuardedInputs.CONNECT_ACTION -> "connect"
            GuardedInputs.TOGGLE_ACTION -> if (VpnState.tunnelUp(this)) "disconnect" else "connect"
            else -> return false
        }
        intent.action = Intent.ACTION_MAIN
        // This activity is exported: any app can send these actions. Only the
        // notification's button, the tile, the widget and the icon's menu carry
        // the token from this app's private files.
        if (!GuardedInputs.disconnectTokenMatches(filesDir, intent.getStringExtra(GuardedInputs.TOKEN_EXTRA))) {
            return false
        }
        tunnelRequest = request
        return true
    }

    /**
     * Asks for this phone's own unlock (fingerprint, PIN, pattern or
     * password): "yes" or "no", or "none" where the phone has no lock. The
     * system draws the question and checks the answer; the app never sees it.
     */
    private fun confirmOwner(title: String?, result: MethodChannel.Result) {
        val keyguard = getSystemService(KeyguardManager::class.java)
        // Deprecated for BiometricPrompt, whose fallback to the phone's PIN
        // needs Android 10 or 11; this one shows the same question on all.
        @Suppress("DEPRECATION")
        val ask = keyguard.createConfirmDeviceCredentialIntent(title, null)
        if (ask == null) {
            result.success("none")
            return
        }
        pendingOwner?.success("no")
        pendingOwner = result
        try {
            startActivityForResult(ask, confirmOwnerRequestCode)
        } catch (_: ActivityNotFoundException) {
            pendingOwner = null
            result.success("no")
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == vpnPrepareRequestCode) {
            pendingPrepareResult?.success(resultCode == RESULT_OK)
            pendingPrepareResult = null
            return
        }
        if (requestCode == confirmOwnerRequestCode) {
            pendingOwner?.success(if (resultCode == RESULT_OK) "yes" else "no")
            pendingOwner = null
            return
        }
        if (requestCode == saveDocumentRequestCode) {
            val (bytes, result) = pendingDocument ?: return
            pendingDocument = null
            val uri = data?.data
            if (resultCode != RESULT_OK || uri == null) {
                result.success(false)
                return
            }
            // Off the main thread: the place chosen may be a cloud drive.
            Thread {
                val error = runCatching {
                    contentResolver.openOutputStream(uri, "wt")!!.use { it.write(bytes) }
                }.exceptionOrNull()
                runOnUiThread {
                    if (error == null) result.success(true)
                    else result.error("not_saved", error.javaClass.simpleName, null)
                }
            }.start()
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    /** Asks where to keep a file and writes it there (onActivityResult). */
    private fun saveDocument(name: String?, bytes: ByteArray?, result: MethodChannel.Result) {
        if (name == null || bytes == null) {
            result.success(false)
            return
        }
        pendingDocument?.second?.success(false)
        pendingDocument = Pair(bytes, result)
        try {
            @Suppress("DEPRECATION")
            startActivityForResult(
                Intent(Intent.ACTION_CREATE_DOCUMENT)
                    .addCategory(Intent.CATEGORY_OPENABLE)
                    .setType("application/json")
                    .putExtra(Intent.EXTRA_TITLE, name),
                saveDocumentRequestCode,
            )
        } catch (error: android.content.ActivityNotFoundException) {
            pendingDocument = null
            result.error("not_saved", "no file picker", null)
        }
    }

    /** Hands an update the Dart side downloaded and checked (signed checksum
     * list, hash) to the system installer, which asks the person to confirm.
     * Only files in this app's update folder. */
    private fun installApk(path: String?, result: MethodChannel.Result) {
        val file = GuardedInputs.installableUpdate(cacheDir, path)
        if (file == null) {
            result.success(false)
            return
        }
        try {
            val uri = androidx.core.content.FileProvider.getUriForFile(
                this, "$packageName.updates", file,
            )
            startActivity(
                Intent(Intent.ACTION_VIEW)
                    .setDataAndType(uri, "application/vnd.android.package-archive")
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK),
            )
            result.success(true)
        } catch (error: Exception) {
            result.success(false)
        }
    }

    /**
     * Hands this app's own installer to the system's share sheet: Bluetooth,
     * nearby sharing, a chat. Copied first, under a name that says what it is;
     * the next share replaces it, and Android may clear the cache.
     */
    private fun shareApp(title: String?) {
        val version = packageManager.getPackageInfo(packageName, 0).versionName
        val copy = java.io.File(cacheDir, "updates").also { it.mkdirs() }
            .resolve("nebula-vpn-$version-share.apk")
        java.io.File(applicationInfo.sourceDir).copyTo(copy, overwrite = true)
        val uri = androidx.core.content.FileProvider.getUriForFile(this, "$packageName.updates", copy)
        startActivity(
            Intent.createChooser(
                Intent(Intent.ACTION_SEND)
                    .setType("application/vnd.android.package-archive")
                    .putExtra(Intent.EXTRA_STREAM, uri)
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION),
                title,
            ),
        )
    }

    /** Opens an https page in the browser. The caller has already checked
     * where it points; this only refuses anything that is not https. */
    private fun openUrl(url: String?, result: MethodChannel.Result) {
        if (url == null || !url.startsWith("https://")) {
            result.success(false)
            return
        }
        try {
            startActivity(
                Intent(Intent.ACTION_VIEW, android.net.Uri.parse(url))
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
            result.success(true)
        } catch (error: ActivityNotFoundException) {
            result.success(false)
        }
    }

    /**
     * Android's always-on and block-without-VPN switches for this app, "1" or
     * "0" each, as the running tunnel service last asked Android -- it does
     * every few seconds. Null while this app's VPN is not up: only that
     * service can ask (the system setting reads back empty to an app, which
     * showed "off" over both switches on), and a reading from an earlier
     * session may be out of date.
     */
    private fun killSwitchState(): String? {
        if (VpnState.owner(this) != "own") {
            return null
        }
        return java.io.File(filesDir, "vpn_kill_switch").takeIf { it.exists() }?.readText()
    }

    /**
     * Opens Android's own VPN settings, where the always-on and
     * block-connections-without-VPN switches live.
     *
     * Those two together are the only real kill switch on Android, and an app
     * cannot turn them on for itself: once this app's VpnService is gone there
     * is nothing left of it running to block anything, which is exactly why
     * the platform owns the setting. Only a device-owner/MDM app can set it
     * programmatically. So the honest thing an ordinary app can do is explain
     * the gap and take the user straight to the switch.
     */
    private fun openVpnSettings(result: MethodChannel.Result) {
        try {
            startActivity(
                Intent(Settings.ACTION_VPN_SETTINGS)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
            result.success(true)
        } catch (error: ActivityNotFoundException) {
            // Some OEM builds do not expose this screen under the standard
            // action; report it rather than crashing so the UI can fall back
            // to telling the user where to look.
            result.success(false)
        }
    }

    private fun connect(configText: String?, result: MethodChannel.Result) {
        if (configText == null) {
            result.error("invalid_argument", "config is required", null)
            return
        }
        val config: Config
        try {
            config = Config.parse(BufferedReader(StringReader(configText)))
        } catch (error: Exception) {
            result.error("invalid_config", error.message, null)
            return
        }
        // GoBackend.setState does JNI/IPC work and must not run on the UI thread.
        Thread {
            try {
                backend.setState(NebulaTunnel, Tunnel.State.UP, config)
                runOnUiThread { result.success(null) }
            } catch (error: Exception) {
                runOnUiThread { result.error("tunnel_error", error.message, null) }
            }
        }.start()
    }

    private fun disconnect(result: MethodChannel.Result) {
        Thread {
            try {
                backend.setState(NebulaTunnel, Tunnel.State.DOWN, null)
                runOnUiThread { result.success(null) }
            } catch (error: Exception) {
                runOnUiThread { result.error("tunnel_error", error.message, null) }
            }
        }.start()
    }

    /**
     * Byte counters for this app, or null when the device will not report them.
     *
     * For transports this app does not run in-process there is nothing to
     * ask: Hysteria2 is a child process, and the Xray core that would hold
     * counters is never started on that path.
     *
     * The first attempt read /proc/net/dev, which counts the tunnel
     * interface exactly and is what the shell sees. It cannot work here:
     * that path is labelled proc_net, apps run as untrusted_app, and
     * Android has denied that combination since API 29. The denial is
     * dontaudit'd, so the read fails silently and every reading came back
     * empty -- which on screen is indistinguishable from a tunnel carrying
     * nothing.
     *
     * TrafficStats is what Android offers instead. It counts what this app's
     * UID moved over the real network, which while a tunnel is up is
     * overwhelmingly that tunnel: tun2socks and the transport child process
     * share this UID, and loopback between them is not counted. Two caveats,
     * both small and neither worth a wrong number instead: it counts wire
     * bytes rather than payload, so it runs a little above what the server
     * records, and it includes this app's own calls to the control plane.
     *
     * Counted since boot, so the caller subtracts a baseline taken when the
     * session began.
     */
    private fun readTunTraffic(result: MethodChannel.Result) {
        val uid = android.os.Process.myUid()
        val rx = TrafficStats.getUidRxBytes(uid)
        val tx = TrafficStats.getUidTxBytes(uid)
        // UNSUPPORTED (-1) on a device that declines to report per-UID
        // figures. Null rather than a zero, so the screen shows no reading
        // instead of claiming nothing was transferred.
        if (rx == TrafficStats.UNSUPPORTED.toLong() || tx == TrafficStats.UNSUPPORTED.toLong()) {
            result.success(null)
            return
        }
        result.success(mapOf("rxBytes" to rx, "txBytes" to tx))
    }

    /**
     * When the running WireGuard tunnel last completed a handshake, in epoch
     * milliseconds: 0 when it never has, null when no tunnel is up.
     *
     * A WireGuard tunnel is "up" on this side the moment its interface
     * exists, whether or not the server ever answered. Only a completed
     * handshake shows that it did -- on a network that drops WireGuard, the
     * interface comes up, every packet goes nowhere, and nothing else says so.
     */
    private fun wireguardHandshake(result: MethodChannel.Result) {
        Thread {
            try {
                val running = backend.runningTunnelNames.contains(NebulaTunnel.getName())
                if (!running) {
                    runOnUiThread { result.success(null) }
                    return@Thread
                }
                val statistics = backend.getStatistics(NebulaTunnel)
                val latest = statistics.peers()
                    .maxOfOrNull { statistics.peer(it)?.latestHandshakeEpochMillis() ?: 0L }
                    ?: 0L
                runOnUiThread { result.success(latest) }
            } catch (error: Exception) {
                runOnUiThread { result.error("tunnel_error", error.message, null) }
            }
        }.start()
    }

    /**
     * Byte counters for the running tunnel, or null when nothing is up.
     *
     * Null rather than zeroes: a tunnel that is down and a tunnel that has
     * carried nothing are different things, and the caller renders them
     * differently. Returning zeroes here would draw a live counter sitting
     * at zero over a tunnel that does not exist.
     *
     * `getStatistics` crosses into wireguard-go over JNI like `setState`
     * does, so it gets the same treatment: off the UI thread, answered back
     * on it.
     */
    private fun readTraffic(result: MethodChannel.Result) {
        Thread {
            try {
                val running = backend.runningTunnelNames.contains(NebulaTunnel.getName())
                if (!running) {
                    runOnUiThread { result.success(null) }
                    return@Thread
                }
                val statistics = backend.getStatistics(NebulaTunnel)
                // Named from this device's side, matching what the Dart layer
                // expects: rx is what arrived here.
                val traffic = mapOf(
                    "rxBytes" to statistics.totalRx(),
                    "txBytes" to statistics.totalTx(),
                )
                runOnUiThread { result.success(traffic) }
            } catch (error: Exception) {
                runOnUiThread { result.error("tunnel_error", error.message, null) }
            }
        }.start()
    }

    /**
     * Every app on the device that can be launched, so a person can choose
     * which ones bypass the tunnel.
     *
     * Launchable rather than simply installed: the full package list on a
     * modern phone is several hundred entries, nearly all of them vendor
     * services nobody recognises, and a picker that long is one nobody
     * finishes reading. Anything without a launcher icon is not something a
     * user thinks of as an app.
     *
     * This app is excluded from its own list. Routing it around the tunnel
     * is already the case -- it has to reach the control plane to fetch the
     * credentials the tunnel is built from -- and offering it as a choice
     * suggests a decision that is not actually available.
     */
    private fun installedApps(): List<Map<String, Any>> {
        val manager: PackageManager = packageManager
        val launchable: Set<String> =
            manager
                .queryIntentActivities(
                    Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER),
                    0,
                )
                .mapNotNull { it.activityInfo?.packageName }
                .toSet()

        return manager
            .getInstalledApplications(0)
            .asSequence()
            .filter { it.packageName in launchable }
            .filter { it.packageName != packageName }
            .map { info: ApplicationInfo ->
                mapOf(
                    "packageName" to info.packageName,
                    "label" to manager.getApplicationLabel(info).toString(),
                    // Reported rather than filtered on. A browser that
                    // shipped with the phone is a system app and is also
                    // exactly the kind of thing somebody wants to route
                    // around the tunnel; the caller decides, not this.
                    "isSystem" to ((info.flags and ApplicationInfo.FLAG_SYSTEM) != 0),
                )
            }
            .sortedBy { (it["label"] as String).lowercase() }
            .toList()
    }

    /**
     * One app's icon as PNG bytes, or null for an app uninstalled between
     * listing and drawing: the row simply draws without one.
     *
     * Fetched per app rather than returned with the list above: several
     * hundred icons is a few megabytes across a method channel, which turns
     * opening the picker into a visible pause. The caller asks for the ones
     * it is about to draw.
     */
    private fun appIcon(target: String?): ByteArray? =
        try {
            packageManager.getApplicationIcon(target.orEmpty()).toPngBytes()
        } catch (_: PackageManager.NameNotFoundException) {
            null
        }

    /**
     * Adaptive icons are not bitmaps, so [BitmapDrawable] casting fails on
     * most modern apps. Drawing the drawable into a bitmap handles both.
     */
    private fun Drawable.toPngBytes(): ByteArray {
        val source = this
        val rendered: Bitmap =
            if (source is BitmapDrawable && source.bitmap != null) {
                source.bitmap
            } else {
                val width = source.intrinsicWidth.coerceAtLeast(1)
                val height = source.intrinsicHeight.coerceAtLeast(1)
                Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888).also {
                    val canvas = Canvas(it)
                    source.setBounds(0, 0, canvas.width, canvas.height)
                    source.draw(canvas)
                }
            }
        return ByteArrayOutputStream().use { stream ->
            rendered.compress(Bitmap.CompressFormat.PNG, 100, stream)
            stream.toByteArray()
        }
    }
}
