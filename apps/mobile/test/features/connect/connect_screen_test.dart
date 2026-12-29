import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nebula_mobile/core/format/bytes.dart';
import 'package:nebula_mobile/core/free/free_mode.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/storage/storage_providers.dart';
import 'package:nebula_mobile/core/theme/color_tokens.dart';
import 'package:nebula_mobile/core/tunnel/android_background_limits.dart';
import 'package:nebula_mobile/core/tunnel/tunnel_traffic.dart';
import 'package:nebula_mobile/core/tunnel/windows_traffic_filters.dart';
import 'package:nebula_mobile/core/widgets/country_flag.dart';
import 'package:nebula_mobile/core/xray/xray_config.dart';
import 'package:nebula_mobile/features/connect/connect_screen.dart';
import 'package:nebula_mobile/features/connect/connect_view.dart';
import 'package:nebula_mobile/features/connect/connection_details_screen.dart';
import 'package:nebula_mobile/features/connect/power_ring.dart';
import 'package:nebula_mobile/features/devices/devices_state.dart';
import 'package:nebula_mobile/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/localised_app.dart';

/// Drives the screen straight from a [DevicesState] rather than through the
/// controller.
///
/// The controller's own behaviour is covered by `devices_controller_test`;
/// what these tests are for is the mapping from a state to what a person sees,
/// and routing every case through a fake repository would make that mapping
/// harder to read, not better tested.
Future<void> _pump(
  WidgetTester tester,
  ConnectView view,
  DevicesState state, {
  TunnelTraffic? traffic,
  SharedPreferences? preferences,
}) {
  return tester.pumpWidget(
    ProviderScope(
      overrides: [
        trafficFiltersProvider.overrideWith(
          (Ref ref) async => const <String>[],
        ),
        if (preferences != null)
          sharedPreferencesProvider.overrideWithValue(preferences),
      ],
      child: localisedApp(
        Scaffold(
          body: ListView(
            children: <Widget>[
              ConnectStateBlock(view: view, state: state, traffic: traffic),
              ConnectMessages(state: state, view: view),
              if (view != ConnectView.loading &&
                  view != ConnectView.unreachable &&
                  view != ConnectView.noServers)
                ConnectServerRow(view: view, state: state),
            ],
          ),
        ),
      ),
    ),
  );
}

const AvailableServer _frankfurt = AvailableServer(
  code: 'de-fra-1',
  displayName: 'Frankfurt',
  publicHost: 'fra.example.org',
  profiles: <AvailableProfile>[],
);

const XrayClientResult _client = XrayClientResult(
  clientId: 'client-1',
  uuid: '6f3b1c8e-0000-0000-0000-00000000d410',
  serverAddress: 'fra.example.org',
  port: 443,
  sni: 'fra.example.org',
  transport: 'xhttp',
  transportSecurity: 'tls',
  adBlock: false,
);

DevicesState _state({
  bool connected = false,
  bool tunnel = false,
  String? actionError,
}) {
  return DevicesState(
    loadStatus: DevicesLoadStatus.loaded,
    servers: const <AvailableServer>[_frankfurt],
    selectedServerCode: 'de-fra-1',
    xrayClient: connected ? _client : null,
    tunnelEstablished: tunnel,
    actionErrorMessage: actionError,
  );
}

/// Finds the colour actually painted on a piece of text.
Color _colorOf(WidgetTester tester, String text) {
  return tester.widget<Text>(find.text(text)).style!.color!;
}

void main() {
  group('live traffic', _trafficTests);

  testWidgets('a block the kill switch is holding is said, with the way out', (
    WidgetTester tester,
  ) async {
    const String stopped = 'The connection stopped.';
    await _pump(
      tester,
      ConnectView.off,
      _state(actionError: stopped).copyWith(internetBlocked: true),
    );
    expect(find.text('Blocked'), findsOneWidget);
    expect(find.text('Off'), findsNothing);
    expect(find.text(stopped), findsOneWidget);
    expect(find.textContaining('blocking the internet'), findsOneWidget);
    expect(find.text('Unblock the internet'), findsOneWidget);

    await _pump(tester, ConnectView.off, _state());
    expect(find.text('Unblock the internet'), findsNothing);
  });

  testWidgets('a blocked WireGuard offers Extra help, once, and connects', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final SharedPreferences preferences = await SharedPreferences.getInstance();
    final AppText text = lookupAppText(const Locale('en'));
    DevicesState failed(String? profile, String error) => DevicesState(
      loadStatus: DevicesLoadStatus.loaded,
      servers: const <AvailableServer>[
        AvailableServer(
          code: 'de-fra-1',
          displayName: 'Frankfurt',
          publicHost: 'fra.example.org',
          profiles: <AvailableProfile>[
            AvailableProfile(
              code: 'wireguard-native',
              displayName: 'WireGuard',
              protocolId: 'p1',
              protocolCode: 'wireguard',
              adBlock: false,
            ),
            AvailableProfile(
              code: 'vless-xhttp-tls',
              displayName: 'XHTTP',
              protocolId: 'p2',
              protocolCode: 'vless',
              adBlock: false,
            ),
          ],
        ),
      ],
      selectedServerCode: 'de-fra-1',
      selectedProfileCode: profile,
      actionErrorMessage: error,
    );
    int connects = 0;
    Future<void> show(DevicesState state) => tester.pumpWidget(
      ProviderScope(
        overrides: [sharedPreferencesProvider.overrideWithValue(preferences)],
        child: localisedApp(
          Scaffold(
            body: ListView(
              children: <Widget>[
                ConnectStateBlock(
                  view: ConnectView.off,
                  state: state,
                  onRing: () => connects++,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    final Finder offer = find.text(text.extraHelpConnect);

    // Another protocol, or a reason that is not the network's.
    await show(failed('vless-xhttp-tls', text.errorServerUnreachable));
    expect(offer, findsNothing);
    await show(failed('wireguard-native', text.errorOffline));
    expect(offer, findsNothing);
    // Automatic went through WireGuard too.
    await show(failed(null, text.errorNoProtocolWorked));
    expect(offer, findsOneWidget);

    await show(failed('wireguard-native', text.errorWireguardNoHandshake));
    await tester.tap(offer);
    await tester.pumpAndSettle();
    expect(connects, 1);
    expect(
      preferences.getKeys().any((String k) => k.contains('extra_help')),
      isTrue,
    );
    expect(offer, findsNothing);
  });

  group('a failed attempt', () {
    // Found on a real phone, against the real server. The account's data
    // allowance was spent, the API answered 402, the controller recorded the
    // message it is meant to -- and the screen drew nothing, so Connect
    // looked like a button that did not work. Pressing it again was then the
    // only sensible thing to try, and it failed the same silent way.
    const String quotaMessage =
        'Data limit reached. Ask your administrator for more data.';

    testWidgets('says why, instead of looking like a dead button', (
      WidgetTester tester,
    ) async {
      await _pump(tester, ConnectView.off, _state(actionError: quotaMessage));

      expect(find.text(quotaMessage), findsOneWidget);
    });

    testWidgets('nothing is drawn when the last attempt did not fail', (
      WidgetTester tester,
    ) async {
      // A permanent empty box where an error would go reads as something
      // being wrong on a screen where nothing is.
      await _pump(tester, ConnectView.off, _state());

      expect(find.byIcon(Icons.error_outline), findsNothing);
    });

    testWidgets('the whole sentence survives, including the part that helps', (
      WidgetTester tester,
    ) async {
      // The copy ends in the one thing that actually fixes it. A row that
      // ellipsized would drop exactly that half -- the same failure the
      // traffic rows hit on a real phone.
      await _pump(tester, ConnectView.off, _state(actionError: quotaMessage));

      final Text rendered = tester.widget<Text>(find.text(quotaMessage));
      expect(rendered.overflow, isNot(TextOverflow.ellipsis));
      expect(rendered.maxLines, isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('WARP says so in its own words, with its settings', (
      WidgetTester tester,
    ) async {
      // "None of this server's protocols" means nothing for WARP, and what
      // helps there is how WARP connects.
      final AppText en = lookupAppText(const Locale('en'));
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final SharedPreferences preferences =
          await SharedPreferences.getInstance();
      const AvailableServer warp = AvailableServer(
        code: kWarpServerCode,
        displayName: 'Cloudflare WARP',
        publicHost: '',
        profiles: <AvailableProfile>[],
      );
      await _pump(
        tester,
        ConnectView.off,
        DevicesState(
          loadStatus: DevicesLoadStatus.loaded,
          servers: const <AvailableServer>[warp],
          selectedServerCode: kWarpServerCode,
          actionErrorMessage: en.errorNoProtocolWorked,
          automaticReport: en.automaticTried('HTTP/3'),
        ),
        preferences: preferences,
      );
      expect(
        find.text('${en.errorWarpNoWay}\n${en.automaticTried('HTTP/3')}'),
        findsOneWidget,
      );
      expect(find.text(en.errorNoProtocolWorked), findsNothing);
      expect(find.text(en.warpOpenSettings), findsOneWidget);

      // A server of ours keeps its own sentence, and no WARP button.
      await _pump(
        tester,
        ConnectView.off,
        _state(actionError: en.errorNoProtocolWorked),
        preferences: preferences,
      );
      expect(find.text(en.errorNoProtocolWorked), findsOneWidget);
      expect(find.text(en.warpOpenSettings), findsNothing);
    });

    testWidgets('a failure while connected is still reported', (
      WidgetTester tester,
    ) async {
      // Disconnect can fail too, and the screen it fails on is this one.
      await _pump(
        tester,
        ConnectView.protected,
        _state(connected: true, tunnel: true, actionError: quotaMessage),
      );

      expect(find.text(quotaMessage), findsOneWidget);
    });
  });

  testWidgets('off shows the word and both pickable rows', (
    WidgetTester tester,
  ) async {
    await _pump(tester, ConnectView.off, _state());
    expect(find.text('Off'), findsOneWidget);
    // One status line: not "Disconnected" under "Off".
    expect(find.text('Disconnected'), findsNothing);
    // One row: the place, and a chevron that opens the picker for either.
    expect(find.text('Germany'), findsOneWidget);
    expect(find.byIcon(Icons.chevron_right), findsOneWidget);
  });

  testWidgets('off draws no warning: the dot is the neutral one', (
    WidgetTester tester,
  ) async {
    await _pump(tester, ConnectView.off, _state());
    expect(tester.widget<PowerRing>(find.byType(PowerRing)).warn, isFalse);
  });

  testWidgets('protected uses textMax, the brightest token', (
    WidgetTester tester,
  ) async {
    await _pump(
      tester,
      ConnectView.protected,
      _state(connected: true, tunnel: true),
    );
    expect(find.text('Protected'), findsOneWidget);
    expect(_colorOf(tester, 'Protected'), NebulaPalette.dark.textMax);
  });

  group('not protected', () {
    // The state the redesign exists for. Each of these is a separate way the
    // screen could accidentally reassure someone who is not protected.

    testWidgets('says it in words', (WidgetTester tester) async {
      await _pump(tester, ConnectView.notProtected, _state(connected: true));
      expect(find.text('Not protected'), findsOneWidget);
      expect(find.text('Protected'), findsNothing);
    });

    testWidgets('offers the server, as "try another server" says', (
      WidgetTester tester,
    ) async {
      await _pump(tester, ConnectView.notProtected, _state(connected: true));
      // Amber like the protocol row: a value that opens the server list.
      expect(_colorOf(tester, 'Germany'), NebulaPalette.dark.amberText);
    });

    testWidgets('free mode does not speak of peers or registration', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        ProviderScope(
          child: localisedApp(
            Scaffold(
              body: ListView(
                children: <Widget>[
                  ConnectStateBlock(
                    view: ConnectView.notProtected,
                    state: _state(connected: true),
                    freeMode: true,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('VPN off'), findsOneWidget);
      expect(find.textContaining('Peer'), findsNothing);
      expect(find.text('Registered on'), findsNothing);
    });

    testWidgets('the status line names the cause', (WidgetTester tester) async {
      await _pump(tester, ConnectView.notProtected, _state(connected: true));
      expect(find.text('Key registered · VPN off'), findsOneWidget);
    });

    testWidgets('the word is amber, never the success colours', (
      WidgetTester tester,
    ) async {
      await _pump(tester, ConnectView.notProtected, _state(connected: true));
      final Color color = _colorOf(tester, 'Not protected');
      expect(color, NebulaPalette.dark.amberText);
      expect(color, isNot(NebulaPalette.dark.textMax));
      expect(color, isNot(NebulaPalette.dark.blue));
      expect(color, isNot(NebulaPalette.dark.blueText));
    });

    testWidgets('no blue appears anywhere on the screen', (
      WidgetTester tester,
    ) async {
      // Blue is the app's success and activity colour. A single blue accent
      // in this state -- an unthinking chevron, a default link colour -- is
      // enough to make the screen read as working.
      await _pump(tester, ConnectView.notProtected, _state(connected: true));

      final Iterable<Text> texts = tester.widgetList<Text>(find.byType(Text));
      for (final Text text in texts) {
        final Color? color = text.style?.color;
        expect(
          color,
          isNot(NebulaPalette.dark.blue),
          reason: '"${text.data}" is blue',
        );
        expect(
          color,
          isNot(NebulaPalette.dark.blueText),
          reason: '"${text.data}" is blue',
        );
      }
    });
  });

  testWidgets('unreachable explains itself rather than showing rows', (
    WidgetTester tester,
  ) async {
    await _pump(
      tester,
      ConnectView.unreachable,
      const DevicesState(loadStatus: DevicesLoadStatus.failed),
    );
    expect(find.text('Unreachable'), findsOneWidget);
    expect(find.text('NO CONNECTION'), findsOneWidget);
    expect(find.text('check your network'), findsOneWidget);
    expect(find.text('Server'), findsNothing);
  });

  testWidgets('no servers reads as a state, not an error', (
    WidgetTester tester,
  ) async {
    await _pump(
      tester,
      ConnectView.noServers,
      const DevicesState(loadStatus: DevicesLoadStatus.loaded),
    );
    expect(find.textContaining('Nothing'), findsOneWidget);
    expect(find.text('0 SERVERS'), findsOneWidget);
  });

  testWidgets('loading is a skeleton, never a spinner', (
    WidgetTester tester,
  ) async {
    // The handoff is explicit about this, and the screen it replaces used a
    // CircularProgressIndicator.
    await _pump(tester, ConnectView.loading, DevicesState.initial);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('Off'), findsNothing);
  });
}

/// The live traffic figures.
///
/// Both hazards here are silent. A swapped direction shows believable numbers
/// that are exactly backwards -- the client's download named as its upload --
/// and no amount of looking at the screen reveals it. And a missing reading
/// drawn as zero is indistinguishable from a tunnel carrying nothing, on a
/// screen that has just said "Protected".
void _trafficTests() {
  const int kib = 1024;
  const int mib = kib * 1024;

  testWidgets('shows what the tunnel has actually carried', (
    WidgetTester tester,
  ) async {
    await _pump(
      tester,
      ConnectView.protected,
      _state(connected: true, tunnel: true),
      traffic: const TunnelTraffic(
        rxBytes: 340 * mib,
        txBytes: 12 * mib,
        elapsed: Duration(minutes: 7, seconds: 4),
      ),
    );

    // Down is what arrived on this device, and is the larger of the two for
    // anyone browsing. Reversed, this reads as a device that uploaded 340 MB.
    // One line under the ring, down first; the session clock in the ring.
    expect(
      find.textContaining('↓ 340 MB   ↑ 12 MB', findRichText: true),
      findsOneWidget,
    );
    expect(find.textContaining('7:04'), findsOneWidget);
  });

  testWidgets('no reading yet is an em dash, not a zero', (
    WidgetTester tester,
  ) async {
    // The moment after a tunnel comes up and before its first report.
    await _pump(
      tester,
      ConnectView.protected,
      _state(connected: true, tunnel: true),
    );

    expect(
      find.textContaining('↓ —   ↑ —', findRichText: true),
      findsOneWidget,
    );
    expect(find.textContaining('0 B', findRichText: true), findsNothing);
  });

  testWidgets('a reading of zero is shown as zero, not as no reading', (
    WidgetTester tester,
  ) async {
    // A tunnel that is up and has carried nothing is a real answer, and a
    // different one from having no reading at all.
    await _pump(
      tester,
      ConnectView.protected,
      _state(connected: true, tunnel: true),
      traffic: const TunnelTraffic(rxBytes: 0, txBytes: 0),
    );

    expect(
      find.textContaining('↓ 0 B   ↑ 0 B', findRichText: true),
      findsOneWidget,
    );
  });

  testWidgets('an unknown session length is an em dash, not a clock at zero', (
    WidgetTester tester,
  ) async {
    // WireGuard counts bytes, not time. A clock that started when the screen
    // opened would be a plausible number that is simply wrong.
    await _pump(
      tester,
      ConnectView.protected,
      _state(connected: true, tunnel: true),
      traffic: const TunnelTraffic(rxBytes: 5 * mib, txBytes: mib),
    );

    expect(find.textContaining('0:00'), findsNothing);
    expect(find.text('tap to disconnect'), findsOneWidget);
  });

  testWidgets('traffic is not offered on a screen with no tunnel', (
    WidgetTester tester,
  ) async {
    // notProtected means provisioned with nothing running. A byte counter
    // there would be the single most misleading thing this screen can draw.
    await _pump(tester, ConnectView.notProtected, _state(connected: true));

    expect(find.text('Downloaded'), findsNothing);
    expect(find.text('Uploaded'), findsNothing);
    expect(find.text('Session'), findsNothing);
  });

  testWidgets('sanctions-only mode does not claim the device is protected', (
    WidgetTester tester,
  ) async {
    // Most traffic is leaving directly in this mode, and the largest word on
    // the screen is the last place to suggest otherwise.
    await _pump(
      tester,
      ConnectView.protected,
      const DevicesState(
        loadStatus: DevicesLoadStatus.loaded,
        servers: <AvailableServer>[_frankfurt],
        selectedServerCode: 'de-fra-1',
        xrayClient: _client,
        tunnelEstablished: true,
        sanctionsOnly: true,
      ),
    );

    expect(find.text('Protected'), findsNothing);
    expect(find.text('On'), findsOneWidget);
    expect(find.textContaining('sanctioned services only'), findsOneWidget);
  });

  testWidgets('a link that encrypts nothing is not called protected', (
    WidgetTester tester,
  ) async {
    await _pump(
      tester,
      ConnectView.protected,
      const DevicesState(
        loadStatus: DevicesLoadStatus.loaded,
        servers: <AvailableServer>[_frankfurt],
        selectedServerCode: 'de-fra-1',
        xrayClient: XrayClientResult(
          clientId: 'imported',
          uuid: '0f1e2d3c-4b5a-4968-8776-655443322110',
          serverAddress: '203.0.113.7',
          port: 80,
          sni: '',
          transport: 'websocket',
          transportSecurity: 'none',
          adBlock: false,
        ),
        tunnelEstablished: true,
      ),
    );

    expect(find.text('Protected'), findsNothing);
    expect(find.text('On'), findsOneWidget);
    expect(find.textContaining('not encrypted'), findsOneWidget);
  });

  testWidgets('the protocol has its own row where there is one to choose', (
    WidgetTester tester,
  ) async {
    AvailableProfile profile(String code) => AvailableProfile(
      code: code,
      displayName: code,
      protocolId: code,
      protocolCode: code,
      adBlock: false,
      requiredPort: null,
      requiresUdp: false,
    );
    // Not protected too: a blocked protocol can be swapped from there.
    for (final (ConnectView view, List<String> codes, bool fastest, bool shown)
        in <(ConnectView, List<String>, bool, bool)>[
          (
            ConnectView.notProtected,
            <String>['vless-xhttp', 'hysteria2'],
            false,
            true,
          ),
          (ConnectView.off, <String>['vless-xhttp', 'hysteria2'], false, true),
          // Fastest picks its own.
          (ConnectView.off, <String>['vless-xhttp', 'hysteria2'], true, false),
          // One protocol: "Automatic" beside it is the same thing twice.
          (ConnectView.off, <String>['vless-xhttp'], false, false),
        ]) {
      await _pump(
        tester,
        view,
        DevicesState(
          loadStatus: DevicesLoadStatus.loaded,
          servers: <AvailableServer>[
            AvailableServer(
              code: 'de-fra-1',
              displayName: 'Frankfurt',
              publicHost: 'fra.example.org',
              profiles: codes.map(profile).toList(),
            ),
          ],
          selectedServerCode: 'de-fra-1',
          selectedProfileCode: 'vless-xhttp',
          autoServer: fastest,
        ),
      );
      final Matcher once = shown ? findsOneWidget : findsNothing;
      expect(find.text('Protocol'), once, reason: '$codes $fastest');
      expect(find.text('vless-xhttp'), once, reason: '$codes $fastest');
    }
  });

  testWidgets('a working connection lists the settings that change it', (
    WidgetTester tester,
  ) async {
    // After the protocol, only what applies to this connection: a setting
    // this protocol skips (WARP for Hysteria2, say) is simply not there.
    for (final (ConnectionTraits traits, String? expected)
        in <(ConnectionTraits, String?)>[
          (
            const ConnectionTraits(on: <ConnectionTrait>{ConnectionTrait.warp}),
            'through WARP',
          ),
          (
            const ConnectionTraits(
              on: <ConnectionTrait>{
                ConnectionTrait.sanctionsOnly,
                ConnectionTrait.iranDirect,
              },
              bypassSites: 2,
              bypassApps: 1,
            ),
            'sanctioned services only · Iranian sites direct · 2 websites skip'
                ' · 1 app skips the VPN',
          ),
          (ConnectionTraits.none, null),
        ]) {
      await _pump(
        tester,
        ConnectView.protected,
        DevicesState(
          loadStatus: DevicesLoadStatus.loaded,
          servers: const <AvailableServer>[_frankfurt],
          selectedServerCode: 'de-fra-1',
          xrayClient: _client,
          tunnelEstablished: true,
          traits: traits,
        ),
      );
      if (expected == null) {
        expect(find.textContaining('WARP'), findsNothing);
        expect(find.textContaining('direct'), findsNothing);
      } else {
        expect(find.textContaining(expected), findsOneWidget);
      }
    }
    // Not while it is not answering: the line says what is running, and
    // "Reconnecting" says it is not.
    await _pump(
      tester,
      ConnectView.protected,
      DevicesState(
        loadStatus: DevicesLoadStatus.loaded,
        servers: const <AvailableServer>[_frankfurt],
        selectedServerCode: 'de-fra-1',
        xrayClient: _client,
        tunnelEstablished: true,
        stall: TunnelStall.recovering,
        traits: const ConnectionTraits(
          on: <ConnectionTrait>{ConnectionTrait.warp},
        ),
      ),
    );
    expect(find.textContaining('through WARP'), findsNothing);
    expect(find.text('Reconnecting'), findsOneWidget);
  });

  testWidgets('a silent DNS tunnel says it stays on', (
    WidgetTester tester,
  ) async {
    await _pump(
      tester,
      ConnectView.protected,
      const DevicesState(
        loadStatus: DevicesLoadStatus.loaded,
        servers: <AvailableServer>[_frankfurt],
        selectedServerCode: 'de-fra-1',
        xrayClient: _client,
        tunnelEstablished: true,
        stall: TunnelStall.dnsTunnelSilent,
      ),
    );
    expect(find.textContaining('stays on until you turn it off'), findsOne);
  });

  testWidgets('on a phone, the settings that can hold it back are named', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          trafficFiltersProvider.overrideWith(
            (Ref ref) async => const <String>[],
          ),
          backgroundLimitsProvider.overrideWith(
            (Ref ref) async => <BackgroundLimit>[
              BackgroundLimit.batterySaver,
              BackgroundLimit.background,
            ],
          ),
        ],
        child: localisedApp(
          const Scaffold(
            body: ConnectStateBlock(
              view: ConnectView.protected,
              state: DevicesState(
                loadStatus: DevicesLoadStatus.loaded,
                servers: <AvailableServer>[_frankfurt],
                selectedServerCode: 'de-fra-1',
                xrayClient: _client,
                tunnelEstablished: true,
                stall: TunnelStall.silent,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(
      find.textContaining('on: Battery Saver, background limits for Nebula.'),
      findsOne,
    );
  });

  testWidgets('a VPN nothing gets through stays on and offers the ways out', (
    WidgetTester tester,
  ) async {
    int turnedOff = 0;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          trafficFiltersProvider.overrideWith(
            (Ref ref) async => <String>['Example Corp (Fast Net)'],
          ),
        ],
        child: localisedApp(
          Scaffold(
            body: ConnectStateBlock(
              view: ConnectView.protected,
              state: const DevicesState(
                loadStatus: DevicesLoadStatus.loaded,
                servers: <AvailableServer>[_frankfurt],
                selectedServerCode: 'de-fra-1',
                xrayClient: _client,
                tunnelEstablished: true,
                stall: TunnelStall.silent,
              ),
              onRing: () => turnedOff++,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Reconnecting'), findsOne);
    expect(find.textContaining('stays on and keeps trying'), findsOne);
    expect(
      find.textContaining('traffic too: Example Corp (Fast Net).'),
      findsOne,
    );
    expect(find.text('Choose another protocol'), findsOne);
    await tester.tap(find.text('Turn off VPN'));
    expect(turnedOff, 1);
  });

  testWidgets('details: an unknown session is a dash, a known one a clock', (
    WidgetTester tester,
  ) async {
    Future<void> details(TunnelTraffic traffic) => tester.pumpWidget(
      ProviderScope(
        child: localisedApp(
          Scaffold(
            body: ListView(
              children: <Widget>[
                ConnectionDetailsBody(
                  state: _state(connected: true, tunnel: true),
                  traffic: traffic,
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await details(const TunnelTraffic(rxBytes: 5 * mib, txBytes: mib));
    expect(find.text('Session'), findsOneWidget);
    expect(find.text('0:00'), findsNothing);
    expect(find.text(formatBytes(6 * mib)), findsOneWidget);
    expect(
      find.text('↓ ${formatBytes(5 * mib)} · ↑ ${formatBytes(mib)}'),
      findsOneWidget,
    );

    await details(
      const TunnelTraffic(
        rxBytes: 0,
        txBytes: 0,
        elapsed: Duration(minutes: 7, seconds: 4),
      ),
    );
    expect(find.text('7:04'), findsOneWidget);
    expect(find.text('0 B'), findsOneWidget);
  });

  testWidgets('details: through WARP, the exit country and address', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        child: localisedApp(
          Scaffold(
            body: ListView(
              children: <Widget>[
                ConnectionDetailsBody(
                  state: _state(connected: true, tunnel: true),
                  exit: (country: 'PL', address: '203.0.113.7'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    expect(find.text('Exit'), findsOneWidget);
    expect(find.text('Poland · 203.0.113.7'), findsOneWidget);
    // The place card's flag, and the exit's.
    expect(find.byType(CountryFlag), findsNWidgets(2));
  });
}
