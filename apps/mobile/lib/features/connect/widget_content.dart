import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart' show Bidi;

import '../../core/auth/auth_notifier.dart';
import '../../core/auth/auth_state.dart';
import '../../core/free/free_mode.dart';
import '../../core/servers/server_place.dart';
import '../../core/servers/server_repository.dart';
import '../../core/settings/locale_controller.dart';
import '../../core/settings/protection_controller.dart';
import '../../l10n/app_localizations.dart';
import '../devices/devices_controller.dart';
import '../devices/devices_state.dart';
import 'connect_screen.dart';
import 'connect_view.dart';

/// What the Android home-screen widget shows, in the Connect screen's words.
///
/// `server` and `protocol` are the ones in use, `nextServer` and
/// `nextProtocol` what a tap would connect to. The widget picks by whether
/// the VPN is up, which it asks Android itself: these words may be old.
typedef WidgetContent = ({
  String state,
  bool on,
  bool safe,
  bool busy,
  String server,
  String protocol,
  String nextServer,
  String nextProtocol,
  String connect,
  String disconnect,
  String wordOn,
  String wordOff,
  bool rtl,
});

WidgetContent _words(
  AppText text, {
  required String state,
  bool on = false,
  bool safe = false,
  bool busy = false,
  String server = '',
  String protocol = '',
  String nextServer = '',
  String nextProtocol = '',
}) => (
  state: state,
  on: on,
  safe: safe,
  busy: busy,
  server: server,
  protocol: protocol,
  nextServer: nextServer,
  nextProtocol: nextProtocol,
  connect: text.ctaConnect,
  disconnect: text.ctaDisconnect,
  wordOn: text.wordOn,
  wordOff: text.wordOff,
  rtl: Bidi.isRtlLanguage(text.localeName),
);

/// [code] ("nl") as its flag, which Android draws.
String flagOf(String code) => String.fromCharCodes(
  code.toUpperCase().codeUnits.map((int letter) => 0x1F1A5 + letter),
);

/// Null while there is nothing to say yet, so the widget keeps what it has.
/// With the app locked, only on or off: no server, no protocol.
WidgetContent? widgetContentOf(
  DevicesState state,
  AppText text, {
  required bool appLock,
}) {
  final ConnectView view = connectViewOf(state);
  if (view == ConnectView.loading) {
    return null;
  }
  final bool on = view == ConnectView.protected;
  final bool safe =
      on &&
      state.stall == null &&
      !state.unencrypted &&
      !state.sanctionsOnly &&
      state.localProxy == null;
  final bool busy = view == ConnectView.connecting;
  if (appLock) {
    return _words(
      text,
      state: on ? text.wordOn : text.wordOff,
      on: on,
      safe: safe,
    );
  }
  if (view == ConnectView.noServers) {
    final String nothing = text.nothingToConnect.replaceAll('\n', ' ');
    return _words(text, state: text.wordOff, nextServer: nothing);
  }
  final String? place = placeTitleIn(state, text, text.localeName);
  // Fastest before it has connected anywhere is a choice, not a server.
  final bool fastest = state.autoServer && !on && !busy;
  final AvailableServer? server = state.selectedServer;
  final String? country = server == null ? null : placeOf(server).country;
  final String? flagged = place == null || country == null
      ? place
      : '${flagOf(country)} $place';
  final String next = fastest
      ? text.serversFastest
      : flagged ?? text.chooseLocation;
  final String? chosen = state.selectedProfileCode;
  final String nextProtocol = fastest
      ? ''
      : chosen == null || chosen == automaticProfileCode
      ? text.protocolAutomatic
      : state.profileLabel(chosen);
  final String? used = state.activeProfileCode;
  return _words(
    text,
    state: stateWord(state, text) ?? text.wordOff,
    on: on,
    safe: safe,
    busy: busy,
    server: flagged ?? next,
    protocol: <String>[
      if (used != null) state.profileLabel(used),
      if (state.unencrypted) text.linkNotEncrypted,
    ].join(' · '),
    nextServer: next,
    nextProtocol: nextProtocol,
  );
}

final Provider<WidgetContent?> widgetContentProvider = Provider<WidgetContent?>(
  (Ref ref) {
    final AppText text = ref.watch(appTextProvider);
    final AuthState auth = ref.watch(authNotifierProvider);
    final bool free = ref.watch(freeModeProvider);
    if (!free && auth is! AuthAuthenticated && auth is! AuthUnreachable) {
      // Signed out there is nothing to connect, and nothing is asked for.
      return auth is AuthUnauthenticated || auth is AuthSessionExpired
          ? _words(text, state: text.wordOff, nextServer: text.signInTitle)
          : null;
    }
    return widgetContentOf(
      ref.watch(devicesControllerProvider),
      text,
      appLock: ref.watch(protectionControllerProvider).appLock,
    );
  },
);
