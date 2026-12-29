import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nebula_mobile/core/free/free_mode.dart';
import 'package:nebula_mobile/core/free/kept_on_top.dart';
import 'package:nebula_mobile/core/free/subscriptions.dart';
import 'package:nebula_mobile/core/servers/server_latency.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/storage/device_id_store.dart';
import 'package:nebula_mobile/core/storage/protocol_history_store.dart';
import 'package:nebula_mobile/core/storage/selection_store.dart';
import 'package:nebula_mobile/core/storage/storage_providers.dart';
import 'package:nebula_mobile/core/storage/wireguard_key_store.dart';
import 'package:nebula_mobile/core/storage/xray_credential_store.dart';
import 'package:nebula_mobile/core/widgets/country_flag.dart';
import 'package:nebula_mobile/core/wireguard/tunnel_controller.dart';
import 'package:nebula_mobile/core/xray/xray_tunnel_controller.dart';
import 'package:nebula_mobile/features/connect/servers_screen.dart';
import 'package:nebula_mobile/features/devices/devices_controller.dart';
import 'package:nebula_mobile/features/devices/devices_state.dart';
import 'package:nebula_mobile/features/devices/profile_order.dart';
import 'package:nebula_mobile/features/free/free_mode_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/localised_app.dart';
import '../devices/fake_server_repository.dart';
import '../devices/fake_tunnel_controller.dart';
import '../devices/fake_xray_tunnel_controller.dart';

AvailableProfile _profile(
  String code,
  String protocol, {
  int? requiredPort,
  bool requiresUdp = false,
}) => AvailableProfile(
  code: code,
  displayName: code,
  protocolId: protocol,
  protocolCode: protocol,
  adBlock: false,
  requiredPort: requiredPort,
  requiresUdp: requiresUdp,
);

final AvailableServer _frankfurt = AvailableServer(
  code: 'de-fra-1',
  displayName: 'Frankfurt',
  publicHost: 'fra.example.org',
  profiles: <AvailableProfile>[
    _profile('wireguard', 'wireguard'),
    _profile('vless-xhttp', 'vless'),
    _profile('hysteria2', 'hysteria2'),
  ],
);

final AvailableServer _helsinki = AvailableServer(
  code: 'fi-hel-1',
  displayName: 'Helsinki',
  publicHost: 'hel.example.org',
  profiles: <AvailableProfile>[
    _profile('wireguard', 'wireguard'),
    _profile('hysteria2', 'hysteria2'),
  ],
);

/// Latency readings are seeded rather than measured here.
///
/// Measuring opens real sockets, and a widget test runs inside a fake-async
/// zone where real network I/O never completes -- the first version of this
/// hung for ten minutes instead of failing. What the screen owes is correct
/// rendering and ordering of readings it is given; whether the probe itself
/// works is settled against real sockets in
/// test/core/servers/server_latency_test.dart.
class _SeededLatency extends ServerLatencyController {
  _SeededLatency(this._seed);

  final ServerLatencyState _seed;

  @override
  ServerLatencyState build() => _seed;
}

Future<void> _pump(
  WidgetTester tester,
  List<AvailableServer> servers, {
  Map<String, ServerLatency>? latency,
  String? selected,
  FakeServerRepository? repository,
  String? deviceId,
  List<Override> extra = const <Override>[],
  Widget screen = const ServersScreen(),
}) async {
  repository ??= FakeServerRepository();
  repository.servers = servers;
  final InMemoryDeviceIdStore deviceIds = InMemoryDeviceIdStore();
  if (deviceId != null) {
    await deviceIds.write(deviceId);
  }
  // Tall enough for both lists and the footer button, as on a phone.
  tester.view.physicalSize = const Size(800, 1400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final SharedPreferences preferences = await SharedPreferences.getInstance();
  await tester.pumpWidget(
    ProviderScope(
      overrides: <Override>[
        serverRepositoryProvider.overrideWithValue(repository),
        deviceIdStoreProvider.overrideWithValue(deviceIds),
        ...extra,
        // The devices controller remembers the last choice, which reaches
        // SharedPreferences. Overriding the store keeps this a widget test.
        selectionStoreProvider.overrideWithValue(InMemorySelectionStore()),
        // The screen reads the advanced settings (the decoy's marks), and a
        // chosen server's protocols test themselves: through a fake engine,
        // as the real one never answers here.
        sharedPreferencesProvider.overrideWithValue(preferences),
        xrayTunnelControllerProvider.overrideWithValue(
          FakeXrayTunnelController(),
        ),
        echServerRefreshProvider.overrideWithValue((String? _) async {}),
        xrayCredentialStoreProvider.overrideWithValue(
          InMemoryXrayCredentialStore(),
        ),
        wireGuardKeyStoreProvider.overrideWithValue(
          InMemoryWireGuardKeyStore(),
        ),
        tunnelControllerProvider.overrideWithValue(FakeTunnelController()),
        protocolHistoryStoreProvider.overrideWithValue(
          InMemoryProtocolHistoryStore(),
        ),
        if (latency != null)
          serverLatencyProvider.overrideWith(
            () => _SeededLatency(ServerLatencyState(results: latency)),
          ),
      ],
      child: localisedApp(screen),
    ),
  );
  await tester.pumpAndSettle();

  // The screen does not load on its own: it is pushed from a connect screen
  // that has already loaded, and refetching on push would flash the list.
  await ProviderScope.containerOf(tester.element(find.byType(ServersScreen)))
      .read(devicesControllerProvider.notifier)
      .load();
  if (selected != null) {
    _container(tester)
        .read(devicesControllerProvider.notifier)
        .choose(selected, automaticProfileCode);
    // A chosen server's protocols test themselves, and a test in flight
    // animates: settle on frames, not on silence.
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    return;
  }
  await tester.pumpAndSettle();
}

ProviderContainer _container(WidgetTester tester) =>
    ProviderScope.containerOf(tester.element(find.byType(ServersScreen)));

DevicesState _devices(WidgetTester tester) =>
    _container(tester).read(devicesControllerProvider);

void main() {
  test('tests are offered while connected where they still go direct', () {
    DevicesState up(String protocol) => DevicesState.initial.copyWith(
      tunnelEstablished: true,
      activeProtocolCode: () => protocol,
    );
    expect(testsGoDirect(DevicesState.initial, TargetPlatform.windows), isTrue);
    expect(testsGoDirect(up('vless'), TargetPlatform.android), isTrue);
    expect(testsGoDirect(up('hysteria2'), TargetPlatform.android), isTrue);
    // WireGuard and the desktop tunnels carry the app's own sockets.
    expect(testsGoDirect(up('wireguard'), TargetPlatform.android), isFalse);
    expect(testsGoDirect(up('vless'), TargetPlatform.windows), isFalse);
    expect(testsGoDirect(up('vless'), TargetPlatform.linux), isFalse);
  });

  testWidgets('own connections are searched, and kept on top', (
    WidgetTester tester,
  ) async {
    final AvailableServer list = AvailableServer(
      code: 'free-list',
      displayName: 'Theirs',
      publicHost: '',
      profiles: <AvailableProfile>[
        for (int i = 1; i < 9; i++) _profile('free-$i', 'vless'),
      ],
    );
    double top(String name) => tester.getTopLeft(find.text(name)).dy;
    await _pump(
      tester,
      <AvailableServer>[list, _frankfurt],
      screen: const ServersScreen.protocols(),
      selected: 'free-list',
    );
    expect(top('free-7'), greaterThan(top('free-1')));
    await tester.tap(find.byIcon(Icons.star_border).at(6));
    await tester.pump();
    expect(top('free-7'), lessThan(top('free-1')));
    expect(_container(tester).read(keptOnTopProvider), <String>{'free-7'});

    await tester.enterText(find.byType(EditableText), 'FREE-3');
    await tester.pump();
    expect(find.text('free-3'), findsOneWidget);
    expect(find.text('free-7'), findsNothing);
    await tester.enterText(find.byType(EditableText), 'x');
    await tester.pump();
    expect(find.text('No connection matches that name'), findsOneWidget);

    // A server's own protocols are few: neither is there.
    _container(tester)
        .read(devicesControllerProvider.notifier)
        .choose('de-fra-1', automaticProfileCode);
    await tester.pump(const Duration(seconds: 1));
    expect(find.byIcon(Icons.star_border), findsNothing);
    expect(find.byType(EditableText), findsNothing);
  });

  group('orderedProfiles', () {
    final List<AvailableProfile> cdn = <AvailableProfile>[
      _profile('vless-grpc-tls', 'vless'),
      _profile('vless-ws-tls', 'vless'),
      _profile('vless-xhttp-tls', 'vless'),
    ];
    List<String> codes(List<AvailableProfile> list) =>
        list.map((AvailableProfile p) => p.code).toList();

    // gRPC through Cloudflare cut every large upload tried; XHTTP did not.
    test('lists gRPC last until a test says otherwise', () {
      expect(
        codes(
          orderedProfiles(cdn, const <String, ProtocolDelay>{}, pinging: false),
        ),
        <String>['vless-ws-tls', 'vless-xhttp-tls', 'vless-grpc-tls'],
      );
    });

    test('after a test: fastest first, no answer last', () {
      final Map<String, ProtocolDelay> delays = <String, ProtocolDelay>{
        'vless-grpc-tls': const ProtocolDelay.measured(120),
        'vless-ws-tls': const ProtocolDelay.failed(),
        'vless-xhttp-tls': const ProtocolDelay.measured(340),
      };

      expect(codes(orderedProfiles(cdn, delays, pinging: false)), <String>[
        'vless-grpc-tls',
        'vless-xhttp-tls',
        'vless-ws-tls',
      ]);
    });

    test('holds still while a test is running', () {
      final Map<String, ProtocolDelay> delays = <String, ProtocolDelay>{
        'vless-grpc-tls': const ProtocolDelay.measured(120),
        'vless-ws-tls': const ProtocolDelay.testing(),
        'vless-xhttp-tls': const ProtocolDelay.failed(),
      };

      expect(codes(orderedProfiles(cdn, delays, pinging: true)), <String>[
        'vless-ws-tls',
        'vless-xhttp-tls',
        'vless-grpc-tls',
      ]);
    });
  });

  testWidgets('lists every location by country, with its flag', (
    WidgetTester tester,
  ) async {
    await _pump(tester, <AvailableServer>[_frankfurt, _helsinki]);

    // A city or a lower-case name in the panel reads as the country.
    expect(find.text('Germany'), findsOneWidget);
    expect(find.text('Finland'), findsOneWidget);
    expect(find.byType(CountryFlag), findsNWidgets(2));
    // No count over the list: "5 permitted" sat above six entries.
    expect(find.textContaining('PERMITTED'), findsNothing);
    // The server's code means nothing to the reader; the name says it.
    expect(find.textContaining('de-fra-1'), findsNothing);
  });

  testWidgets('Fastest sits on top and needs no protocol', (
    WidgetTester tester,
  ) async {
    await _pump(tester, <AvailableServer>[_frankfurt, _helsinki]);

    expect(
      tester.getTopLeft(find.text('Fastest')).dy,
      lessThan(tester.getTopLeft(find.text('Germany')).dy),
    );
    // A tap on Fastest uses it at once: no protocol to pick, no button.
    await tester.tap(find.text('Fastest'));
    await tester.pumpAndSettle();
    expect(_devices(tester).autoServer, isTrue);
  });

  testWidgets('the protocols have a page of their own', (
    WidgetTester tester,
  ) async {
    await _pump(
      tester,
      <AvailableServer>[_frankfurt, _helsinki],
      selected: 'de-fra-1',
      screen: const ServersScreen.protocols(),
    );

    expect(find.text('GERMANY'), findsOneWidget);
    // Automatic first, then the server's three.
    expect(find.byType(Radio<String>), findsNWidgets(4));
  });

  testWidgets('a protocol tapped is kept without another button', (
    WidgetTester tester,
  ) async {
    // The bug this prevents: the pick lived only on this screen until a
    // "Use Germany" button, so going back and tapping Connect lost it.
    await _pump(
      tester,
      <AvailableServer>[_frankfurt, _helsinki],
      selected: 'de-fra-1',
      screen: const ServersScreen.protocols(),
    );
    await tester.tap(find.text('vless-xhttp'));
    await tester.pumpAndSettle();

    expect(_devices(tester).selectedServerCode, 'de-fra-1');
    expect(_devices(tester).selectedProfileCode, 'vless-xhttp');
    expect(find.text('Use Germany'), findsNothing);
  });

  testWidgets('switching servers clears a protocol the new one lacks', (
    WidgetTester tester,
  ) async {
    // The bug this prevents: pick vless-xhttp on Frankfurt, switch to
    // Helsinki which only offers wireguard, and connect with a profile that
    // server does not serve.
    await _pump(tester, <AvailableServer>[
      _frankfurt,
      _helsinki,
    ], selected: 'de-fra-1');
    ProviderScope.containerOf(tester.element(find.byType(ServersScreen)))
        .read(devicesControllerProvider.notifier)
        .choose('de-fra-1', 'vless-xhttp');
    await tester.pumpAndSettle();
    expect(_devices(tester).selectedProfileCode, 'vless-xhttp');

    await tester.tap(find.text('Finland'));
    await tester.pumpAndSettle();

    expect(_devices(tester).selectedServerCode, 'fi-hel-1');
    // The app chooses until the person does.
    expect(_devices(tester).selectedProfileCode, automaticProfileCode);
  });

  testWidgets('a place names a protocol only after a speed test', (
    WidgetTester tester,
  ) async {
    // It named the quickest to answer, WireGuard, and connected with another.
    await _pump(tester, <AvailableServer>[_frankfurt, _helsinki]);
    final DevicesController devices = ProviderScope.containerOf(
      tester.element(find.byType(ServersScreen)),
    ).read(devicesControllerProvider.notifier);
    for (final (double? megabits, String shown) in <(double?, String)>[
      (null, '80 ms'),
      (30, 'wireguard · 80 ms · 30 Mbit/s'),
    ]) {
      // ignore: invalid_use_of_protected_member
      devices.state = devices.state.copyWith(
        protocolDelaysServer: () => 'de-fra-1',
        protocolDelays: <String, ProtocolDelay>{
          'wireguard': ProtocolDelay.measured(80, megabits: megabits),
        },
      );
      await tester.pump();
      expect(find.text(shown), findsOneWidget);
    }
  });

  testWidgets('a tap on a location uses it', (WidgetTester tester) async {
    await _pump(tester, <AvailableServer>[_frankfurt, _helsinki]);
    await tester.tap(find.text('Finland'));
    await tester.pumpAndSettle();
    expect(_devices(tester).selectedServerCode, 'fi-hel-1');
    expect(_devices(tester).autoServer, isFalse);
  });

  testWidgets('a tap on a location does not connect', (
    WidgetTester tester,
  ) async {
    // It used to connect at once; the person taps Connect on Connect.
    final FakeServerRepository repository = FakeServerRepository();
    final _CountingDevices devices = _CountingDevices();
    await _pump(
      tester,
      <AvailableServer>[_frankfurt, _helsinki],
      repository: repository,
      deviceId: 'device-1',
      extra: <Override>[devicesControllerProvider.overrideWith(() => devices)],
    );
    await tester.tap(find.text('Finland'));
    await tester.pumpAndSettle();
    expect(_devices(tester).selectedServerCode, 'fi-hel-1');
    expect(_devices(tester).isSubmitting, isFalse);
    expect(_devices(tester).isConnected, isFalse);
    expect(devices.connects, 0);
    expect(repository.requestXrayClientCalls, 0);
    expect(repository.requestPeerCalls, 0);
  });

  testWidgets('a long list can be searched', (WidgetTester tester) async {
    final List<AvailableServer> many = <AvailableServer>[
      for (final String name in <String>[
        'Frankfurt',
        'Helsinki',
        'Amsterdam',
        'Paris',
        'Warsaw',
        'Stockholm',
        'Tehran',
      ])
        AvailableServer(
          code: name,
          displayName: name,
          publicHost: 'x.example.org',
          profiles: <AvailableProfile>[_profile('wireguard', 'wireguard')],
        ),
    ];
    await _pump(tester, many);

    await tester.enterText(find.byType(TextField), 'swe');
    await tester.pumpAndSettle();
    expect(find.text('Sweden'), findsOneWidget);
    expect(find.text('France'), findsNothing);

    await tester.enterText(find.byType(TextField), 'zz');
    await tester.pumpAndSettle();
    expect(find.text('No location matches that name'), findsOneWidget);
  });

  testWidgets('no latency is shown until something has been measured', (
    WidgetTester tester,
  ) async {
    // Filling a figure in before anybody asked would make a number that was
    // never measured look measured.
    await _pump(tester, <AvailableServer>[_frankfurt]);

    expect(find.textContaining('ms'), findsNothing);
    expect(find.text('Test'), findsOneWidget);
  });

  testWidgets('readings are shown and the fastest is listed first', (
    WidgetTester tester,
  ) async {
    await _pump(
      tester,
      <AvailableServer>[_frankfurt, _helsinki],
      latency: <String, ServerLatency>{
        'de-fra-1': const ServerLatency.reachable(210),
        'fi-hel-1': const ServerLatency.reachable(35),
      },
    );

    expect(find.text('210 ms'), findsOneWidget);
    expect(find.text('35 ms'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Finland')).dy,
      lessThan(tester.getTopLeft(find.text('Germany')).dy),
    );
    expect(find.text('Test again'), findsOneWidget);
  });

  testWidgets('a server that did not answer sinks but stays listed', (
    WidgetTester tester,
  ) async {
    // The user is still entitled to it. Dropping it would look like the
    // account had lost access rather than like a port being blocked today.
    await _pump(
      tester,
      <AvailableServer>[_frankfurt, _helsinki],
      latency: <String, ServerLatency>{
        'de-fra-1': const ServerLatency.reachable(90),
        'fi-hel-1': const ServerLatency.unreachable(),
      },
    );

    expect(find.text('Finland'), findsOneWidget);
    expect(find.text('no answer'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Germany')).dy,
      lessThan(tester.getTopLeft(find.text('Finland')).dy),
    );
  });

  for (final (Widget screen, bool tap) in <(Widget, bool)>[
    (const ServersScreen(), true),
    // Refreshes what is due on its own.
    (const FreeModeScreen(ownLinks: true), false),
  ]) {
    testWidgets('left while subscriptions refresh, $screen still updates the '
        'list', (WidgetTester tester) async {
      _HeldSubscriptions.gate = Completer<void>();
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final SharedPreferences preferences =
          await SharedPreferences.getInstance();
      final FakeServerRepository repository = FakeServerRepository()
        ..servers = <AvailableServer>[_frankfurt];
      final ProviderContainer container = ProviderContainer(
        overrides: <Override>[
          serverRepositoryProvider.overrideWithValue(repository),
          deviceIdStoreProvider.overrideWithValue(InMemoryDeviceIdStore()),
          selectionStoreProvider.overrideWithValue(InMemorySelectionStore()),
          sharedPreferencesProvider.overrideWithValue(preferences),
          xrayTunnelControllerProvider.overrideWithValue(
            FakeXrayTunnelController(),
          ),
          tunnelControllerProvider.overrideWithValue(FakeTunnelController()),
          freeLinkStoreProvider.overrideWithValue(InMemoryFreeLinkStore()),
          subscriptionsProvider.overrideWith(_HeldSubscriptions.new),
        ],
      );
      addTearDown(container.dispose);
      Widget app(Widget home) => UncontrolledProviderScope(
        container: container,
        child: localisedApp(home),
      );
      await tester.pumpWidget(app(screen));
      await tester.pump(const Duration(seconds: 1));
      if (tap) {
        await tester.tap(find.byIcon(Icons.refresh));
        await tester.pump();
      }

      // Back to Connect before the lists have answered.
      await tester.pumpWidget(app(const SizedBox()));
      repository.servers = <AvailableServer>[_frankfurt, _helsinki];
      _HeldSubscriptions.gate.complete();
      await tester.pump(const Duration(seconds: 1));

      expect(container.read(devicesControllerProvider).servers, hasLength(2));
    });
  }

  testWidgets('a server nothing can measure shows no figure', (
    WidgetTester tester,
  ) async {
    // A UDP connect() succeeds against nothing at all, so a number here
    // would report a dead port as instant.
    await _pump(
      tester,
      <AvailableServer>[_frankfurt],
      latency: <String, ServerLatency>{
        'de-fra-1': const ServerLatency.unmeasurable(),
      },
    );

    expect(find.text('--'), findsOneWidget);
    expect(find.textContaining('ms'), findsNothing);
  });
}

/// A refresh that ends when the test says so.
class _HeldSubscriptions extends SubscriptionsNotifier {
  static Completer<void> gate = Completer<void>();

  @override
  Future<List<Subscription>> build() async => const <Subscription>[
    Subscription(url: 'https://lists.example.test/s'),
  ];

  @override
  Future<void> refresh({bool force = false, String? only}) => gate.future;
}

/// Counts connects: the picker must leave connecting to the Connect page.
class _CountingDevices extends DevicesController {
  int connects = 0;

  @override
  Future<void> connect(String deviceId) async {
    connects++;
  }
}
