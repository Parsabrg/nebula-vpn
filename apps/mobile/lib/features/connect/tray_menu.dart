import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/auth/auth_notifier.dart';
import '../../core/auth/auth_state.dart';
import '../../core/free/free_mode.dart';
import '../../core/settings/locale_controller.dart';
import '../../core/storage/storage_providers.dart';
import '../../l10n/app_localizations.dart';
import '../devices/devices_controller.dart';
import '../devices/devices_state.dart';
import 'connect_screen.dart';
import 'connect_view.dart';

/// What the tray menu says: the state, and the one thing to do about it.
typedef TrayContent = ({String status, String action, bool enabled});

/// The tray's version of the Connect screen, in the same words.
TrayContent trayContentOf(DevicesState state, AppText text) {
  final ConnectView view = connectViewOf(state);
  final String word =
      stateWord(state, text) ??
      (view == ConnectView.noServers ? text.nothingToConnect : text.wordOff);
  final String? place = switch (view) {
    ConnectView.protected ||
    ConnectView.connecting => placeTitleIn(state, text, text.localeName),
    _ => null,
  };
  return (
    // One line: "Nothing to connect to yet" is broken over three on screen.
    status: <String>[word.replaceAll(RegExp(r'\s+'), ' '), ?place].join(' · '),
    action: view.ctaLabel(text) ?? text.ctaConnect,
    enabled: view != ConnectView.loading,
  );
}

bool _signedIn(AuthState auth, bool freeMode) =>
    freeMode || auth is AuthAuthenticated || auth is AuthUnreachable;

/// Signed out there is nothing to connect, and the servers are not asked for:
/// Connect opens the window, which shows the sign-in.
final Provider<TrayContent> trayContentProvider = Provider<TrayContent>((
  Ref ref,
) {
  final AppText text = ref.watch(appTextProvider);
  if (!_signedIn(
    ref.watch(authNotifierProvider),
    ref.watch(freeModeProvider),
  )) {
    return (status: text.wordOff, action: text.ctaConnect, enabled: true);
  }
  return trayContentOf(ref.watch(devicesControllerProvider), text);
});

/// Does what the menu's action says, the way the Connect button does it.
/// The window opens when the person has something to do or to read there:
/// signing in, choosing a server, or why a connect failed.
Future<void> runTrayAction(
  ProviderContainer container,
  VoidCallback showWindow,
) async {
  if (!_signedIn(
    container.read(authNotifierProvider),
    container.read(freeModeProvider),
  )) {
    showWindow();
    return;
  }
  final DevicesState state = container.read(devicesControllerProvider);
  await connectActionFor(
    view: connectViewOf(state),
    state: state,
    controller: container.read(devicesControllerProvider.notifier),
    deviceId: container.read(deviceIdStoreProvider).read(),
    chooseServer: showWindow,
  )?.call();
  if (container.read(devicesControllerProvider).actionErrorMessage != null) {
    showWindow();
  }
}
