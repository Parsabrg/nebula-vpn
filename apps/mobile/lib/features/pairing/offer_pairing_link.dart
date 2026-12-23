import 'dart:async';

import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/auth/auth_notifier.dart';
import '../../core/free/free_mode.dart';
import '../../core/pairing/pairing.dart';
import '../../core/pairing/pairing_providers.dart';
import '../../core/widgets/nebula/nebula_controls.dart';
import '../../core/widgets/nebula/nebula_feedback.dart';
import '../../l10n/app_localizations.dart';
import '../devices/devices_controller.dart';
import 'pairing_controller.dart';

/// Asks whether to connect to the server a tapped [input] names, and pairs
/// with it on a yes. True once paired with it.
///
/// The link can come from anybody, and what follows is a sign-in: the address
/// is shown, and nothing is sent to it or changed here before the answer. The
/// server this device uses now is left only once the new one has proved it is
/// the one the link names.
Future<bool> offerPairingLink(
  BuildContext context,
  WidgetRef ref,
  String input,
) async {
  final AppText text = AppText.of(context);
  final Pairing? current = ref.read(pairingProvider);
  final bool free = ref.read(freeModeProvider);
  // Read before the waits: the screen behind the dialog can be gone by then.
  final PairingClient client = ref.read(pairingClientProvider);
  final PairingNotifier pairings = ref.read(pairingProvider.notifier);
  final FreeModeNotifier freeMode = ref.read(freeModeProvider.notifier);
  final AuthNotifier auth = ref.read(authNotifierProvider.notifier);
  final DevicesController devices = ref.read(
    devicesControllerProvider.notifier,
  );
  final NavigatorState navigator = Navigator.of(context, rootNavigator: true);

  bool checking = false;
  try {
    final PairingLink link = PairingLink.parse(
      input,
      allowPlainHttp: !kReleaseMode,
    );
    if (!free &&
        current?.deploymentId != null &&
        current!.deploymentId == link.deploymentId) {
      // Already this server: opening the app is all there is to do.
      return false;
    }
    final bool ok = await showNebulaConfirm(
      context,
      title: text.pairOpenTitle,
      body: <String>[
        link.apiUrl.authority,
        if (free || current != null) text.pairOpenSwitch,
        text.pairOpenTrust,
      ].join('\n\n'),
      action: text.pairAction,
      cancel: text.cancel,
    );
    if (!ok || !navigator.mounted) {
      return false;
    }
    checking = true;
    unawaited(
      showDialog<void>(
        context: navigator.context,
        barrierDismissible: false,
        builder: (_) => PopScope(
          canPop: false,
          child: NebulaDialog(title: text.pairInProgress),
        ),
      ),
    );
    final Pairing pairing = await client.pair(link);
    if (free || current != null) {
      // Disconnect while the session can still tell the old server.
      await devices.disconnectBeforeSignOut();
    }
    if (free) {
      await freeMode.leave();
    }
    if (current != null) {
      await auth.logout();
    }
    await pairings.adopt(pairing);
    return true;
  } on PairingException catch (error) {
    if (checking && navigator.mounted) {
      navigator.pop();
      checking = false;
    }
    if (navigator.mounted) {
      await showDialog<void>(
        context: navigator.context,
        builder: (BuildContext context) => NebulaDialog(
          title: pairingFailureMessage(error.failure, text),
          actions: <Widget>[
            NebulaButton(
              label: MaterialLocalizations.of(context).okButtonLabel,
              onPressed: () => Navigator.of(context).pop(),
            ),
          ],
        ),
      );
    }
    return false;
  } finally {
    if (checking && navigator.mounted) {
      navigator.pop();
    }
  }
}
