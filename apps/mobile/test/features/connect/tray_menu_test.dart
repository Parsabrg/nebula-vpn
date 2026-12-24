import 'dart:ui' show Locale;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/auth/auth_notifier.dart';
import 'package:nebula_mobile/core/auth/auth_state.dart';
import 'package:nebula_mobile/core/free/free_mode.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/settings/locale_controller.dart';
import 'package:nebula_mobile/features/connect/tray_menu.dart';
import 'package:nebula_mobile/features/devices/devices_controller.dart';
import 'package:nebula_mobile/features/devices/devices_state.dart';
import 'package:nebula_mobile/l10n/app_localizations.dart';

const AvailableServer _server = AvailableServer(
  code: 'one',
  displayName: 'Frankfurt',
  publicHost: 'one.example.org',
  profiles: <AvailableProfile>[],
);

const XrayClientResult _client = XrayClientResult(
  clientId: 'client-1',
  uuid: '6f3b1c8e-0000-0000-0000-00000000d410',
  serverAddress: 'one.example.org',
  port: 443,
  sni: 'one.example.org',
  transport: 'xhttp',
  transportSecurity: 'tls',
  adBlock: false,
);

final AppText _en = lookupAppText(const Locale('en'));

DevicesState _state({
  bool submitting = false,
  bool tunnel = false,
  TunnelStall? stall,
  bool blocked = false,
}) => DevicesState(
  loadStatus: DevicesLoadStatus.loaded,
  servers: const <AvailableServer>[_server],
  selectedServerCode: 'one',
  xrayClient: tunnel ? _client : null,
  tunnelEstablished: tunnel,
  isSubmitting: submitting,
  stall: stall,
  internetBlocked: blocked,
);

class _SignedOut extends AuthNotifier {
  @override
  AuthState build() => const AuthUnauthenticated();
}

class _NoFreeMode extends FreeModeNotifier {
  @override
  bool build() => false;
}

void main() {
  test('each state has its word and the one action for it', () {
    final TrayContent off = trayContentOf(_state(), _en);
    expect(off, (status: 'Off', action: 'Connect', enabled: true));

    final TrayContent connecting = trayContentOf(_state(submitting: true), _en);
    expect(connecting.status, startsWith('Connecting · '));
    expect(connecting.action, 'Cancel');

    final TrayContent on = trayContentOf(_state(tunnel: true), _en);
    expect(on.status, 'Protected · Germany', reason: 'the place as on Connect');
    expect(on.action, 'Disconnect');

    expect(
      trayContentOf(DevicesState.initial, _en).enabled,
      isFalse,
      reason: 'nothing can be done while the servers load',
    );
  });

  test('a tunnel that is not answering is never called protected', () {
    for (final (TunnelStall stall, String word) in <(TunnelStall, String)>[
      (TunnelStall.noNetwork, 'No network'),
      (TunnelStall.dnsTunnelSilent, 'Reconnecting'),
    ]) {
      final TrayContent now = trayContentOf(
        _state(tunnel: true, stall: stall),
        _en,
      );
      expect(now.status, startsWith(word));
      expect(now.action, 'Disconnect');
    }
    expect(trayContentOf(_state(blocked: true), _en).status, 'Blocked');
  });

  test('no servers is said on one line, in every language', () {
    for (final Locale locale in AppText.supportedLocales) {
      final TrayContent now = trayContentOf(
        const DevicesState(loadStatus: DevicesLoadStatus.loaded),
        lookupAppText(locale),
      );
      expect(now.status, isNot(contains('\n')), reason: '$locale');
      expect(now.action, isNotEmpty);
    }
  });

  test(
    'signed out: Connect opens the window and asks for no servers',
    () async {
      final ProviderContainer container = ProviderContainer(
        overrides: <Override>[
          authNotifierProvider.overrideWith(_SignedOut.new),
          freeModeProvider.overrideWith(_NoFreeMode.new),
          appTextProvider.overrideWithValue(_en),
          devicesControllerProvider.overrideWith(
            () => throw StateError('the servers were asked for'),
          ),
        ],
      );
      addTearDown(container.dispose);
      expect(container.read(trayContentProvider), (
        status: 'Off',
        action: 'Connect',
        enabled: true,
      ));
      int shown = 0;
      await runTrayAction(container, () => shown++);
      expect(shown, 1);
    },
  );
}
