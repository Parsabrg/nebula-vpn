import 'dart:async';
import 'dart:io'
    show
        Directory,
        Platform,
        Process,
        ProcessException,
        ProcessStartMode,
        SecurityContext;

import 'package:flutter/foundation.dart'
    show
        PlatformDispatcher,
        TargetPlatform,
        defaultTargetPlatform,
        kReleaseMode;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

import 'core/auth/auth_notifier.dart';
import 'core/diagnostics/debug_log.dart';
import 'core/free/free_mode.dart';
import 'core/licenses/bundled_licenses.dart';
import 'core/network/public_roots.dart';
import 'core/pairing/app_links.dart';
import 'core/pairing/pairing.dart';
import 'core/pairing/pairing_providers.dart';
import 'core/pairing/pairing_store.dart';
import 'core/settings/locale_controller.dart';
import 'core/storage/storage_providers.dart';
import 'core/tunnel/kill_switch_block.dart';
import 'core/tunnel/windows_temp_sweep.dart';
import 'core/window/desktop_tray_manager.dart';
import 'core/window/login_item.dart';
import 'core/wireguard/native_tunnel_channel.dart';
import 'core/xray/linux_vpn_supervisor.dart';
import 'core/xray/windows_system_proxy.dart';
import 'core/xray/windows_vpn_supervisor.dart';
import 'core/xray/windows_xray_tunnel.dart';
import 'features/connect/tray_menu.dart';
import 'features/connect/widget_content.dart';
import 'l10n/app_localizations.dart';
import 'src/nebula_app.dart';

DesktopTrayManager? _trayManager;

/// Errors nothing else caught: written to the test-build log (type and stack
/// only: messages can hold links with secrets) instead of ending the app, and
/// a broken widget shows a quiet icon in releases, not a red screen.
void _catchUnhandledErrors() {
  FlutterError.onError = (FlutterErrorDetails details) {
    FlutterError.presentError(details);
    debugLog('error: ${details.exception.runtimeType}\n${details.stack}');
  };
  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    debugLog('error: ${error.runtimeType}\n$stack');
    return true;
  };
  if (kReleaseMode) {
    ErrorWidget.builder = (FlutterErrorDetails details) =>
        const Center(child: Icon(Icons.error_outline));
  }
}

/// Takes over the kill switch's block of a run that crashed or was killed:
/// the first screen then says "Blocked", with its ways out.
Future<Set<String>> adoptLeftBlock() => Platform.isWindows
    ? killSwitchBlock.adopt(
        Directory(windowsSessionOutputs('')),
        windowsLeftSession,
      )
    : killSwitchBlock.adopt(
        Directory(linuxSessionOutputs('')),
        linuxLeftSession,
      );

/// Set by Exit, so the close it asks for is not turned into a hide.
bool _exiting = false;

Future<void> main(List<String> arguments) async {
  WidgetsFlutterBinding.ensureInitialized();
  _catchUnhandledErrors();
  registerBundledLicenses();
  addPublicRoots(SecurityContext.defaultContext);

  VoidCallback? showWindow;
  if (Platform.isWindows || Platform.isLinux) {
    final Window? window = WindowManager.instance.getCurrent();
    if (window != null && Platform.isWindows) {
      // The redesign's desktop window: wide enough for the sidebar layout
      // (900 px and up). Narrower than that it shows the phone layout. The
      // standard title bar stays: what Windows users expect of a utility.
      window.title = 'Nebula VPN';
      window.minimumSize = const Size(380, 640).toNative();
      window.setSize(const Size(1040, 700).toNative(), false);
      window.center();
      // Started at sign-in: stay in the tray until opened from there.
      if (!arguments.contains(startHiddenArgument)) {
        window.show();
        window.focus();
      }
    }
    final bool tray = window != null && await DesktopTrayManager.available();
    window?.addListener((WindowEvent event) {
      if (event is! WindowCloseRequestedEvent) {
        return;
      }
      if (tray && !_exiting) {
        // Close button hides to tray instead of killing the app, so the VPN
        // connection stays up when the user dismisses the window. Exit from
        // the tray lets the close through.
        event.request.cancel();
        window.hide();
      } else {
        // Without this the kill switch would take it for a crash and stay.
        killSwitchBlock.leave();
      }
    });
    if (tray) {
      showWindow = () => _showWindow(window);

      _trayManager = DesktopTrayManager(
        onShowWindow: showWindow,
        onExit: () async {
          killSwitchBlock.leave();
          await stopStaleProbes();
          await _trayManager?.dispose();
          _exiting = true;
          window.close();
        },
      );
      await _trayManager!.init();
    }
  }
  // Set by proxy mode in versions before this one.
  unawaited(WindowsSystemProxy.disable());
  if (Platform.isWindows || Platform.isLinux) {
    // Awaited: whether the internet is blocked is on the first screen.
    final Set<String> held = await adoptLeftBlock();
    // Not awaited: nothing on screen waits for it.
    unawaited(sweepStaleTunnelFolders(keep: held));
    unawaited(stopStaleProbes());
  }

  final SharedPreferences preferences = await SharedPreferences.getInstance();
  // Before the first frame, so the first request already goes to the paired
  // deployment -- or, unpaired, nowhere.
  final Pairing? pairing;
  try {
    pairing = await FlutterSecurePairingStore().read();
  } on PlatformException catch (error) {
    // Linux keeps secrets in the desktop's Secret Service; a desktop without
    // one (a bare window manager, some minimal installs) used to crash here.
    if (!Platform.isLinux) rethrow;
    runApp(_KeyringMissingApp(detail: error.message ?? error.code));
    return;
  }

  final ProviderContainer container = ProviderContainer(
    overrides: <Override>[
      sharedPreferencesProvider.overrideWithValue(preferences),
      storedPairingProvider.overrideWithValue(pairing),
      launchLinkProvider.overrideWithValue(
        arguments
            .where((String argument) => argument.startsWith(appLinkScheme))
            .firstOrNull,
      ),
      storedFreeModeProvider.overrideWithValue(
        preferences.getBool(freeModeKey) ?? false,
      ),
    ],
    // Riverpod 3 retries a failed provider on its own, with backoff, up to ten
    // times. Every load here already has its own failure state and a Try
    // again the person presses, and a silent retry loop would both hide the
    // failure behind a spinner and send the same refused request to the API
    // over and over. Off, which is the behaviour the app was built against.
    retry: (int retryCount, Object error) => null,
  );

  // Deliberately not awaited: the app renders immediately (showing the
  // splash screen, since AuthNotifier.build()'s initial state is
  // AuthAuthenticating) while bootstrap runs in the background. Awaiting it
  // here would block the first frame until the refresh call resolves,
  // defeating the point of having a splash screen at all. Called once, here
  // -- not from any widget's build/initState -- so there is exactly one
  // bootstrap attempt per process start, independent of widget rebuilds.
  unawaited(container.read(authNotifierProvider.notifier).bootstrap());

  // The tray menu in the app's language, following a change made in Settings.
  final DesktopTrayManager? tray = _trayManager;
  if (tray != null) {
    void label(AppText text) =>
        tray.setLabels(open: text.trayOpen, quit: text.trayQuit);
    label(container.read(appTextProvider));
    container.listen<AppText>(
      appTextProvider,
      (_, AppText text) => label(text),
    );
    void connection(TrayContent now) => tray.setConnection(
      status: now.status,
      action: now.action,
      enabled: now.enabled,
    );
    tray.onAction = () => unawaited(runTrayAction(container, showWindow!));
    container.listen<TrayContent>(
      trayContentProvider,
      (_, TrayContent now) => connection(now),
      fireImmediately: true,
    );
  }

  // The home-screen widget keeps the last words it was given.
  if (defaultTargetPlatform == TargetPlatform.android) {
    container.listen<WidgetContent?>(widgetContentProvider, (
      _,
      WidgetContent? now,
    ) {
      if (now != null) {
        unawaited(
          const NativeTunnelChannel().setWidget(<String, Object?>{
            'state': now.state,
            'on': now.on,
            'safe': now.safe,
            'busy': now.busy,
            'server': now.server,
            'protocol': now.protocol,
            'nextServer': now.nextServer,
            'nextProtocol': now.nextProtocol,
            'connect': now.connect,
            'disconnect': now.disconnect,
            'wordOn': now.wordOn,
            'wordOff': now.wordOff,
            'rtl': now.rtl,
          }),
        );
      }
    }, fireImmediately: true);
  }

  runApp(
    UncontrolledProviderScope(container: container, child: const NebulaApp()),
  );
}

/// Shows the window and makes sure it is painted. Started hidden at sign-in
/// and opened from the tray, the window stayed white: Flutter had not drawn
/// into it while it was hidden. On Windows the runner asks for a frame each
/// time the window is shown (flutter_window.cpp); elsewhere a forced frame and
/// a one-pixel size nudge make it draw. On Windows that nudge, two size
/// changes at once, could itself leave the window white for good.
///
/// The window is the one found at start: `getCurrent()` means the active
/// window, and a hidden one is not, so asking again from the tray found none
/// and the tray icon did nothing.
///
/// On Windows the app is also started again, as opening it from its icon
/// does: the runner finds this window, shows it and brings it forward with
/// Win32 itself, then exits (windows/runner/main.cpp). The tray asking only
/// through the window wrapper left the window hidden after the computer had
/// slept, while opening the app from its icon still worked.
Future<void> _showWindow(Window window) async {
  if (Platform.isWindows) {
    try {
      await Process.start(
        Platform.resolvedExecutable,
        const <String>[],
        mode: ProcessStartMode.detached,
      );
    } on ProcessException {
      // The wrapper below is still tried.
    }
  }
  window.show();
  window.focus();
  if (Platform.isWindows) {
    return;
  }
  WidgetsBinding.instance.scheduleForcedFrame();
  final Size size = window.size.toSize();
  window.setSize(Size(size.width + 1, size.height).toNative(), false);
  window.setSize(size.toNative(), false);
}

/// Shown instead of the app when Linux has nowhere safe to keep the pairing.
class _KeyringMissingApp extends StatelessWidget {
  const _KeyringMissingApp({required this.detail});

  final String detail;

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Nebula VPN',
    home: Scaffold(
      body: Padding(
        padding: const EdgeInsets.all(24),
        child: Center(
          child: SelectableText(
            'Nebula VPN needs a keyring to store its sign-in safely.\n\n'
            'Install and start GNOME Keyring or KWallet (the package is '
            'usually "gnome-keyring"), sign out and back in, then open '
            'Nebula VPN again.\n\n$detail',
          ),
        ),
      ),
    ),
  );
}
