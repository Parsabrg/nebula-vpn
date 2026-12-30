import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/account/account_repository.dart';
import 'package:nebula_mobile/core/diagnostics/server_reach.dart';
import 'package:nebula_mobile/core/free/free_mode.dart';
import 'package:nebula_mobile/core/network/api_client.dart';
import 'package:nebula_mobile/core/network/api_exception.dart';
import 'package:nebula_mobile/core/network/dns_tunnel_resolvers.dart';
import 'package:nebula_mobile/core/network/dns_tunnel_sync.dart';
import 'package:nebula_mobile/core/routing/local_site_list.dart';
import 'package:nebula_mobile/core/routing/local_sites_update.dart';
import 'package:nebula_mobile/core/servers/server_latency.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/settings/advanced_settings_controller.dart';
import 'package:nebula_mobile/core/settings/locale_controller.dart';
import 'package:nebula_mobile/core/settings/protection_controller.dart';
import 'package:nebula_mobile/core/storage/advanced_settings_store.dart';
import 'package:nebula_mobile/core/storage/connection_record_store.dart';
import 'package:nebula_mobile/core/storage/locale_store.dart';
import 'package:nebula_mobile/core/storage/protection_preference_store.dart';
import 'package:nebula_mobile/core/storage/protocol_history_store.dart';
import 'package:nebula_mobile/core/storage/selection_store.dart';
import 'package:nebula_mobile/core/storage/split_tunnel_store.dart';
import 'package:nebula_mobile/core/storage/storage_providers.dart';
import 'package:nebula_mobile/core/storage/tunnel_restore_store.dart';
import 'package:nebula_mobile/core/storage/wireguard_key_store.dart';
import 'package:nebula_mobile/core/storage/wireguard_peer_store.dart';
import 'package:nebula_mobile/core/storage/xray_credential_store.dart';
import 'package:nebula_mobile/core/tunnel/kill_switch_block.dart';
import 'package:nebula_mobile/core/tunnel/tunnel_traffic.dart';
import 'package:nebula_mobile/core/warp/warp_settings.dart';
import 'package:nebula_mobile/core/warp/warp_xray.dart';
import 'package:nebula_mobile/core/wireguard/tunnel_controller.dart';
import 'package:nebula_mobile/core/xray/cdn_dial_store.dart';
import 'package:nebula_mobile/core/xray/local_proxy.dart';
import 'package:nebula_mobile/core/xray/xray_config.dart';
import 'package:nebula_mobile/core/xray/xray_tunnel_controller.dart';
import 'package:nebula_mobile/features/devices/devices_controller.dart';
import 'package:nebula_mobile/features/devices/devices_state.dart';
import 'package:nebula_mobile/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/account/fake_account_repository.dart';
import 'fake_server_repository.dart';
import 'fake_tunnel_controller.dart';
import 'fake_xray_tunnel_controller.dart';

const String _deviceId = 'device-1';

WireGuardPeerResult _peerResult() {
  return const WireGuardPeerResult(
    peerId: 'peer-1',
    assignedAddress: '10.77.0.2',
    serverPublicKey: 'SSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSS=',
    listenPort: 51820,
    publicEndpoint: 'vps1.example.test:51820',
    clientDns: '10.77.0.1',
    clientAllowedIps: '0.0.0.0/0,::/0',
    persistentKeepaliveSeconds: 25,
  );
}

XrayClientResult _xrayClientResult({
  String address = 'ams-1.example.test',
  String? realityKey,
}) {
  return XrayClientResult(
    clientId: 'client-1',
    uuid: 'a1b2c3d4-0000-0000-0000-000000000000',
    serverAddress: address,
    realityPublicKey: realityKey,
    port: 443,
    sni: 'ams-1.example.test',
    transport: 'xhttp',
    transportSecurity: 'tls',
    adBlock: false,
    path: '/xhttp-path',
  );
}

const List<String> _kinds = <String>[
  'xhttp',
  'ws',
  'grpc',
  'tcp',
  'httpupgrade',
  'raw',
  'kcp',
  'hysteria2',
];

XrayClientResult _hysteriaClientResult() {
  return const XrayClientResult(
    clientId: 'client-2',
    uuid: 'b2c3d4e5-0000-0000-0000-000000000000',
    serverAddress: 'ams-3.example.test',
    port: 8450,
    sni: 'ams-3.example.test',
    transport: 'hysteria',
    transportSecurity: 'tls',
    adBlock: false,
  );
}

const AvailableServer _wireGuardOnlyServer = AvailableServer(
  code: 'ams-1',
  displayName: 'Amsterdam 1',
  publicHost: 'ams-1.example.test',
  profiles: <AvailableProfile>[
    AvailableProfile(
      code: 'wg-default',
      displayName: 'WireGuard default',
      protocolId: 'protocol-1',
      protocolCode: 'wireguard',
      adBlock: false,
    ),
  ],
);

const AvailableServer _xrayOnlyServer = AvailableServer(
  code: 'ams-2',
  displayName: 'Amsterdam 2',
  publicHost: 'ams-2.example.test',
  profiles: <AvailableProfile>[
    AvailableProfile(
      code: 'vless-xhttp-tls',
      displayName: 'VLESS XHTTP TLS',
      protocolId: 'protocol-2',
      protocolCode: 'vless',
      adBlock: false,
    ),
  ],
);

// Five Xray protocols: more than Automatic tries in one connect.
final AvailableServer _manyXrayServer = AvailableServer(
  code: 'ams-5',
  displayName: 'Amsterdam 5',
  publicHost: 'ams-5.example.test',
  profiles: <AvailableProfile>[
    for (final String code in <String>[
      'vless-a-tls',
      'vless-b-tls',
      'vless-c-tls',
      'vless-d-tls',
      'vless-e-tls',
    ])
      AvailableProfile(
        code: code,
        displayName: code,
        protocolId: 'protocol-2',
        protocolCode: 'vless',
        adBlock: false,
      ),
  ],
);

// Hysteria2 is its own protocol code (not "vless"), confirming the
// controller's dispatch routes any non-WireGuard protocol through the Xray
// path rather than special-casing "vless" alone.
const AvailableServer _hysteriaOnlyServer = AvailableServer(
  code: 'ams-3',
  displayName: 'Amsterdam 3',
  publicHost: 'ams-3.example.test',
  profiles: <AvailableProfile>[
    AvailableProfile(
      code: 'hysteria2',
      displayName: 'Hysteria2',
      protocolId: 'protocol-3',
      protocolCode: 'hysteria2',
      adBlock: false,
    ),
  ],
);

typedef _Harness = ({
  ProviderContainer container,
  FakeServerRepository repository,
  InMemoryWireGuardKeyStore keyStore,
  FakeTunnelController tunnel,
  FakeXrayTunnelController xrayTunnel,
  InMemorySelectionStore selections,
  InMemorySplitTunnelStore splitTunnel,
  InMemoryProtectionStore protection,
  InMemoryAdvancedSettingsStore advanced,
});

/// What a connect over the DNS tunnel needs: its details and a resolver list.
Future<List<Override>> _dnsTunnelOverrides() async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final SharedPreferences preferences = await SharedPreferences.getInstance();
  return <Override>[
    dnsTunnelStoreProvider.overrideWithValue(
      InMemoryDnsTunnelStore()
        ..tunnels = const <DnsTunnelDetails>[
          DnsTunnelDetails(
            domains: <String>['nt.example.test'],
            key: '0123456789abcdef0123456789abcdef',
            encryptionMethod: 5,
            serverCode: 'ams-2',
          ),
        ],
    ),
    dnsTunnelResolversProvider.overrideWithValue(
      DnsTunnelResolvers(
        preferences,
        platform: _ScannedDnsPlatform(),
        bundled: () async => '1.0.0.1\n',
        pollEvery: Duration.zero,
      ),
    ),
  ];
}

Future<DevicesController> _selectDnsTunnel(_Harness harness) async {
  harness.repository
    ..servers = <AvailableServer>[
      const AvailableServer(
        code: 'ams-2',
        displayName: 'Amsterdam 2',
        publicHost: 'ams-2.example.test',
        profiles: <AvailableProfile>[
          AvailableProfile(
            code: 'vless-enc-dns',
            displayName: 'DNS tunnel',
            protocolId: 'protocol-2',
            protocolCode: 'vless',
            adBlock: false,
          ),
        ],
      ),
    ]
    ..requestXrayClientResult = _xrayClientResult();
  final DevicesController notifier = harness.container.read(
    devicesControllerProvider.notifier,
  );
  await notifier.load();
  notifier.selectServer('ams-2');
  notifier.selectProfile('vless-enc-dns');
  return notifier;
}

/// The kill switch on, on Windows or Linux: tests run as Android otherwise.
Future<void> _killSwitchOnAComputer(ProviderContainer container) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.linux;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
  // Before that: a check still running would find itself on Android again.
  addTearDown(container.dispose);
  await container
      .read(protectionControllerProvider.notifier)
      .setBlockWhenVpnDrops(enabled: true);
}

_Harness _harness({
  InMemorySelectionStore? selections,
  Duration? watchInterval,
  InMemoryConnectionRecordStore? records,
  Future<bool> Function(int port)? portProbe,
  Duration? accessInterval,
  FakeAccountRepository? accounts,
  InMemoryTunnelRestoreStore? restores,
  Future<bool> Function(LocalProxy?, {bool slow})? tunnelCarries,
  Future<bool> Function(LocalProxy, InternetAddress, {bool slow})?
  tunnelResolves,
  bool Function()? moveRoute,
  Future<bool> Function()? online,
  Duration? automaticBudget,
  ServerReachCheck? reach,
  Duration? trafficInterval,
  Duration? trafficRecheck,
  Future<bool> Function(LocalProxy?)? tunnelMovesData,
  Future<bool> Function(LocalProxy?)? tunnelMovesBulkData,
  Duration? deadWindow,
  Future<bool?> Function()? hasNetwork,
  bool stillSignedIn = false,
  bool trafficMeaningful = true,
  bool Function()? appInFront,
  List<void Function()>? onResume,
  ServerRepository? servers,
  bool freeMode = false,
  List<Override> extra = const <Override>[],
}) {
  final FakeServerRepository repository = FakeServerRepository();
  final InMemoryWireGuardKeyStore keyStore = InMemoryWireGuardKeyStore();
  final FakeTunnelController tunnel = FakeTunnelController();
  final FakeXrayTunnelController xrayTunnel = FakeXrayTunnelController();
  final InMemorySelectionStore selectionStore =
      selections ?? InMemorySelectionStore();
  final InMemorySplitTunnelStore splitTunnelStore = InMemorySplitTunnelStore();
  final InMemoryProtectionStore protectionStore = InMemoryProtectionStore();
  final InMemoryAdvancedSettingsStore advancedStore =
      InMemoryAdvancedSettingsStore();
  final ProviderContainer container = ProviderContainer(
    overrides: <Override>[
      serverRepositoryProvider.overrideWithValue(servers ?? repository),
      storedFreeModeProvider.overrideWithValue(freeMode),
      // Read back through the container where a test needs it: adding it to
      // the harness record would mean spelling the record's type out again
      // in every group that takes one.
      xrayCredentialStoreProvider.overrideWithValue(
        InMemoryXrayCredentialStore(),
      ),
      wireGuardKeyStoreProvider.overrideWithValue(keyStore),
      tunnelControllerProvider.overrideWithValue(tunnel),
      xrayTunnelControllerProvider.overrideWithValue(xrayTunnel),
      echServerRefreshProvider.overrideWithValue((String? _) async {}),
      killSwitchBlockProvider.overrideWithValue(KillSwitchBlock()),
      serverAddressLookupProvider.overrideWithValue(
        (String? host) async => host,
      ),
      selectionStoreProvider.overrideWithValue(selectionStore),
      // Each protocol's record, which Automatic orders by; preferences
      // otherwise.
      protocolHistoryStoreProvider.overrideWithValue(
        InMemoryProtocolHistoryStore(),
      ),
      // Split tunnelling is read at connect time, and its store reaches
      // SharedPreferences. Without this the connect throws before the
      // tunnel is ever asked to come up.
      splitTunnelStoreProvider.overrideWithValue(splitTunnelStore),
      // Error messages are written in the app's language, and the chosen
      // language is read from a store that reaches SharedPreferences too.
      localeStoreProvider.overrideWithValue(InMemoryLocaleStore()),
      // The route list is derived from the protection preferences at connect
      // time, and that store reaches SharedPreferences too.
      protectionPreferenceStoreProvider.overrideWithValue(protectionStore),
      // The Xray config is built from these at connect time, and the store
      // behind them reaches SharedPreferences.
      advancedSettingsStoreProvider.overrideWithValue(advancedStore),
      // The list of local sites remembers its release in SharedPreferences.
      localSitesProvider.overrideWith(_LocalSites.new),
      // Waiting out a stopped tunnel is real time on a phone and none here.
      tunnelSettleStepProvider.overrideWithValue(Duration.zero),
      wireGuardPeerStoreProvider.overrideWithValue(
        InMemoryWireGuardPeerStore(),
      ),
      // A fixed proxy rather than a bound socket per connect.
      localProxyFactoryProvider.overrideWithValue(
        () async => const LocalProxy(
          port: 20443,
          username: 'n0011223344556677',
          password: '00112233445566778899aabbccddeeff',
        ),
      ),
      // What a tunnel came up on is kept in secure storage, which is a
      // platform channel here.
      connectionRecordStoreProvider.overrideWithValue(
        records ?? InMemoryConnectionRecordStore(),
      ),
      // Local proxy mode's account lives in secure storage, and whether its
      // port is open is a real socket; neither belongs in a unit test.
      localProxyAccountStoreProvider.overrideWithValue(
        InMemoryLocalProxyAccountStore(),
      ),
      loopbackPortProbeProvider.overrideWithValue(
        portProbe ?? (int port) async => false,
      ),
      if (watchInterval != null)
        tunnelWatchIntervalProvider.overrideWithValue(watchInterval),
      // A connected tunnel asks the account whether its allowance is spent.
      // Unset, the fake has no account and every answer is a failure, which
      // the check ignores.
      accountRepositoryProvider.overrideWithValue(
        accounts ?? FakeAccountRepository(),
      ),
      if (accessInterval != null)
        accessCheckIntervalProvider.overrideWithValue(accessInterval),
      if (trafficInterval != null)
        trafficCheckIntervalProvider.overrideWithValue(trafficInterval),
      // Out of the way unless a test is about it.
      trafficRecheckDelayProvider.overrideWithValue(
        trafficRecheck ?? const Duration(hours: 1),
      ),
      // Short, so the tests that wait it out do not take a minute each.
      if (automaticBudget != null)
        automaticBudgetProvider.overrideWithValue(automaticBudget),
      silentAfterProvider.overrideWithValue(
        deadWindow ?? const Duration(milliseconds: 40),
      ),
      // The platform cannot tell unless a test says otherwise.
      deviceHasNetworkProvider.overrideWithValue(
        hasNetwork ?? () async => null,
      ),
      // Signed out unless a test says otherwise: a 401 ends the tunnel.
      stillSignedInProvider.overrideWithValue(() => stillSignedIn),
      // No real download in a unit test.
      tunnelMovesDataProvider.overrideWithValue(
        tunnelMovesData ?? (_) async => true,
      ),
      tunnelMovesBulkDataProvider.overrideWithValue(
        tunnelMovesBulkData ?? (_) async => false,
      ),
      // No app lifecycle in a unit test.
      trafficCheckMeaningfulProvider.overrideWithValue(
        appInFront ?? () => trafficMeaningful,
      ),
      appResumedProvider.overrideWithValue((void Function() callback) {
        final List<void Function()> listeners = onResume ?? <void Function()>[];
        listeners.add(callback);
        return () => listeners.remove(callback);
      }),
      tunnelRestoreStoreProvider.overrideWithValue(
        restores ?? InMemoryTunnelRestoreStore(),
      ),
      // A real request otherwise; a tunnel that carries traffic unless a
      // test says it does not.
      tunnelCarriesTrafficProvider.overrideWithValue(
        tunnelCarries ?? (_, {bool slow = false}) async => true,
      ),
      tunnelResolvesProvider.overrideWithValue(
        tunnelResolves ?? (_, _, {bool slow = false}) async => true,
      ),
      // The API's other routes; none unless a test gives one.
      moveApiRouteProvider.overrideWithValue(moveRoute ?? () => false),
      // A real request otherwise; online unless a test says not.
      deviceOnlineProvider.overrideWithValue(online ?? () async => true),
      // Real connections otherwise; the server reachable unless a test says
      // otherwise.
      serverReachProvider.overrideWithValue(
        reach ?? (XrayClientResult _) async => ServerReach.reachable,
      ),
      ...extra,
    ],
  );
  return (
    container: container,
    repository: repository,
    keyStore: keyStore,
    tunnel: tunnel,
    xrayTunnel: xrayTunnel,
    selections: selectionStore,
    splitTunnel: splitTunnelStore,
    protection: protectionStore,
    advanced: advancedStore,
  );
}

/// One of everything, for the per-protocol test: two VLESS profiles, one
/// Hysteria2, and two WireGuard profiles sharing the device's one peer.
const AvailableServer _mixedServer = AvailableServer(
  code: 'ams-9',
  displayName: 'Amsterdam 9',
  publicHost: 'ams-9.example.test',
  profiles: <AvailableProfile>[
    AvailableProfile(
      code: 'vless-ws-tls',
      displayName: 'VLESS WS',
      protocolId: 'protocol-2',
      protocolCode: 'vless',
      adBlock: false,
    ),
    AvailableProfile(
      code: 'vless-grpc-tls',
      displayName: 'VLESS gRPC',
      protocolId: 'protocol-2',
      protocolCode: 'vless',
      adBlock: false,
    ),
    AvailableProfile(
      code: 'hysteria2',
      displayName: 'Hysteria2',
      protocolId: 'protocol-3',
      protocolCode: 'hysteria2',
      adBlock: false,
    ),
    AvailableProfile(
      code: 'wg-default',
      displayName: 'WireGuard',
      protocolId: 'protocol-1',
      protocolCode: 'wireguard',
      adBlock: false,
    ),
    AvailableProfile(
      code: 'wg-adblock',
      displayName: 'WireGuard ad block',
      protocolId: 'protocol-1',
      protocolCode: 'wireguard',
      adBlock: true,
    ),
  ],
);

/// A network the way the app meets one in Iran: one switch per hostile
/// failure condition. A connection is described by the Xray
/// config the app writes for it, so the model judges exactly what the app
/// would send -- the address it dials, the TLS name it shows, UDP or not.
class _HostileNetwork {
  /// UDP blocked or throttled to nothing: Hysteria2 is UDP-only.
  bool udpBlocked = false;

  /// Addresses and TLS names that are dropped: the server's own IP, a
  /// filtered SNI, a blocked CDN address.
  final Set<String> blocked = <String>{};

  /// Random loss the size of one attempt: each connection's first try is
  /// lost, its second gets through.
  bool firstTryLost = false;
  final Set<String> _tried = <String>{};

  bool carries(String? config) {
    if (config == null) {
      return false;
    }
    if (udpBlocked && config.contains('nebulaHysteriaConfig')) {
      return false;
    }
    // Hysteria2's client names its server with the port.
    if (blocked.any(
      (String name) => config.contains('"$name"') || config.contains('"$name:'),
    )) {
      return false;
    }
    // By the credential in use: a test config also carries a fresh local
    // port each time, which is not a different connection.
    final String key = <String>[
      'b2c3d4e5',
      'c3d4e5f6',
      'd4e5f6a7',
    ].firstWhere(config.contains, orElse: () => config);
    if (firstTryLost && _tried.add(key)) {
      return false;
    }
    return true;
  }
}

/// A server offering one protocol of each kind the network treats
/// differently: UDP and raw TLS to the server's own address, WebSocket
/// through the CDN.
const AvailableServer _ir1 = AvailableServer(
  code: 'ir-1',
  displayName: 'Iran test',
  publicHost: 'direct.example.test',
  profiles: <AvailableProfile>[
    AvailableProfile(
      code: 'hysteria2',
      displayName: 'Hysteria2',
      protocolId: 'protocol-3',
      protocolCode: 'hysteria2',
      adBlock: false,
    ),
    AvailableProfile(
      code: 'vless-tcp-tls',
      displayName: 'VLESS TCP',
      protocolId: 'protocol-2',
      protocolCode: 'vless',
      adBlock: false,
    ),
    AvailableProfile(
      code: 'vless-ws-tls',
      displayName: 'VLESS WebSocket',
      protocolId: 'protocol-2',
      protocolCode: 'vless',
      adBlock: false,
    ),
  ],
);

XrayClientResult _ir1Credential(String profile) => switch (profile) {
  'hysteria2' => const XrayClientResult(
    clientId: 'c-hy',
    uuid: 'b2c3d4e5-0000-0000-0000-000000000000',
    serverAddress: 'direct.example.test',
    port: 8450,
    sni: 'direct.example.test',
    transport: 'hysteria',
    transportSecurity: 'tls',
    adBlock: false,
  ),
  'vless-tcp-tls' => const XrayClientResult(
    clientId: 'c-tcp',
    uuid: 'c3d4e5f6-0000-0000-0000-000000000000',
    serverAddress: 'direct.example.test',
    port: 8449,
    sni: 'direct.example.test',
    transport: 'raw',
    transportSecurity: 'tls',
    adBlock: false,
  ),
  _ => const XrayClientResult(
    clientId: 'c-ws',
    uuid: 'd4e5f6a7-0000-0000-0000-000000000000',
    serverAddress: 'cdn.example.test',
    port: 443,
    sni: 'cdn.example.test',
    transport: 'websocket',
    transportSecurity: 'tls',
    adBlock: false,
    path: '/ws',
  ),
};

/// The built-in list, and how often a connect used it and had it updated.
class _LocalSites extends LocalSitesController {
  int used = 0;
  int asked = 0;

  @override
  LocalSitesState build() =>
      (release: builtInLocalSites, update: LocalSitesUpdate.idle);

  @override
  Future<String> applyTo(String config) async {
    used++;
    return config;
  }

  @override
  Future<void> updateIfOld() async => asked++;
}

void main() {
  group('automatic WARP', _automaticWarpTests);
  group('the data check', _dataCheckTests);

  group('pingProtocols', () {
    Future<DevicesController> selectMixed(
      ({
        ProviderContainer container,
        FakeServerRepository repository,
        InMemoryWireGuardKeyStore keyStore,
        FakeTunnelController tunnel,
        FakeXrayTunnelController xrayTunnel,
        InMemorySelectionStore selections,
        InMemorySplitTunnelStore splitTunnel,
        InMemoryProtectionStore protection,
        InMemoryAdvancedSettingsStore advanced,
      })
      harness,
    ) async {
      harness.repository.servers = <AvailableServer>[_mixedServer];
      harness.repository.requestXrayClientResult = _xrayClientResult();
      harness.repository.requestXrayClientResultFor = (String profile) =>
          profile == 'hysteria2' ? _hysteriaClientResult() : null;
      harness.repository.requestPeerResult = _peerResult();
      await harness.container.read(devicesControllerProvider.notifier).load();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      notifier.selectServer('ams-9');
      return notifier;
    }

    test('Automatic looks for another site when nothing gets through, and '
        'remembers it for this network', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final SharedPreferences preferences =
          await SharedPreferences.getInstance();
      final _ScannedDnsPlatform platform = _ScannedDnsPlatform()
        ..network = 'mobile-00101';
      late final FakeXrayTunnelController xray;
      // The filter here lets nothing naming www.google.com through.
      bool passes(String config) =>
          RegExp(r'Decoy222\.auto\.(?!www\.google\.com)[a-z]').hasMatch(config);
      final harness = _harness(
        tunnelCarries: (_, {bool slow = false}) async =>
            passes(xray.lastConnectConfig ?? ''),
        extra: <Override>[
          foundOnNetworkProvider.overrideWithValue(FoundOnNetwork(preferences)),
          dnsTunnelResolversProvider.overrideWithValue(
            DnsTunnelResolvers(
              preferences,
              platform: platform,
              bundled: () async => '1.0.0.1\n',
              pollEvery: Duration.zero,
            ),
          ),
        ],
      );
      xray = harness.xrayTunnel;
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await selectMixed(harness);
      final AdvancedSettingsController settings = harness.container.read(
        advancedSettingsControllerProvider.notifier,
      );
      await settings.setDecoySniEnabled(enabled: true);
      xray.delayFor = (String config) => passes(config) ? 80 : -1;
      String site() => harness.container
          .read(advancedSettingsControllerProvider)
          .decoySni
          .site;

      await notifier.connect(_deviceId);

      expect(
        harness.container.read(devicesControllerProvider).tunnelEstablished,
        isTrue,
      );
      expect(site(), decoySiteCandidates[1]);

      // Another site found elsewhere since: here, this one is used again.
      await notifier.disconnect(_deviceId);
      await settings.setFoundDecoySite('www.google.com');
      final int before = xray.connectCalls;
      await notifier.connect(_deviceId);
      expect(site(), decoySiteCandidates[1]);
      expect(xray.connectCalls - before, 1);
    });

    test(
      'finds a decoy site that gets through, then measures with it',
      () async {
        // The filter here lets nothing naming www.google.com through.
        {
          final harness = _harness();
          addTearDown(harness.container.dispose);
          final DevicesController notifier = await selectMixed(harness);
          await harness.container
              .read(advancedSettingsControllerProvider.notifier)
              .setDecoySniEnabled(enabled: true);
          final List<String> tried = <String>[];
          harness.xrayTunnel.delayFor = (String config) {
            final String? mode = RegExp(r'Decoy222\.auto\.([a-z.]+)')
                .firstMatch(config)
                ?.group(1);
            if (mode != null) {
              tried.add(mode);
            }
            return mode == 'www.google.com' ? -1 : 80;
          };

          await notifier.pingProtocols(_deviceId, measureSpeed: false);

          final AdvancedSettings after = harness.container.read(
            advancedSettingsControllerProvider,
          );
          expect(after.decoySni.site, decoySiteCandidates[1]);
          expect(after.decoySni.auto, isTrue);
          // The current site first; only after it failed, the next one,
          // and no further once one answers.
          expect(tried.first, decoySiteCandidates[0]);
          expect(tried, contains(decoySiteCandidates[1]));
          expect(tried, isNot(contains(decoySiteCandidates[2])));
          expect(
            harness.container
                .read(devicesControllerProvider)
                .protocolDelays['vless-ws-tls']
                ?.milliseconds,
            80,
          );
        }
      },
    );

    test(
      'a Cloudflare route is failed only if no dial of a connect answers',
      () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await selectMixed(harness);
        harness.repository.requestXrayClientResultFor = (String profile) =>
            profile == 'vless-ws-tls'
            ? const XrayClientResult(
                clientId: 'c',
                uuid: '6f1c2a7e-3b9d-4c55-9a0e-2d1f00e2e2e2',
                serverAddress: 'cdn.example.org',
                port: 443,
                sni: 'cdn.example.org',
                transport: 'websocket',
                transportSecurity: 'tls',
                adBlock: false,
                path: '/ws',
                echConfigList: kCloudflareEch,
              )
            : _hysteriaClientResult();
        ProtocolDelay? delay() => harness.container
            .read(devicesControllerProvider)
            .protocolDelays['vless-ws-tls'];
        bool cloudflare(String c) => c.contains('cdn.example.org');
        bool ff(String c) => c.contains(kSemiPythonCipherSuites);

        // ECH is stopped here; only the split hello gets through.
        harness.xrayTunnel.delayFor = (String c) =>
            cloudflare(c) && !ff(c) ? -1 : 90;
        harness.xrayTunnel.downloadFor = (String _) => 12;
        await notifier.pingProtocols(_deviceId);

        expect(delay()?.milliseconds, 90);
        expect(delay()?.megabits, 12);
        // The download goes by the dial that answered.
        expect(
          harness.xrayTunnel.downloadConfigs.where(cloudflare).every(ff),
          isTrue,
        );
        expect(
          harness.xrayTunnel.downloadConfigs.where(cloudflare),
          isNotEmpty,
        );

        harness.xrayTunnel.delayFor = (String c) => cloudflare(c) ? -1 : 90;
        await notifier.pingProtocols(_deviceId, measureSpeed: false);
        expect(delay()?.outcome, DelayOutcome.failed);

        // The first dial answers: no other is tried.
        harness.xrayTunnel.measuredConfigs.clear();
        harness.xrayTunnel.delayFor = (String _) => 90;
        await notifier.pingProtocols(_deviceId, measureSpeed: false);
        expect(
          harness.xrayTunnel.measuredConfigs.where(cloudflare),
          hasLength(1),
        );
      },
    );

    test(
      'a changed dial forgets failures and the hold-back, keeps answers',
      () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await selectMixed(harness);
        harness.xrayTunnel.delayFor = (String _) => -1;
        await notifier.pingProtocols(_deviceId, measureSpeed: false);
        await harness.container
            .read(protocolHistoryStoreProvider)
            .record('ams-9', 'vless-ws-tls', ProtocolOutcome.failure);
        expect(
          harness.container.read(devicesControllerProvider).delaysFor('ams-9'),
          isNotEmpty,
        );

        await harness.container
            .read(advancedSettingsControllerProvider.notifier)
            .setDecoySniEnabled(enabled: true);
        await Future<void>.delayed(Duration.zero);

        expect(
          harness.container.read(devicesControllerProvider).delaysFor('ams-9'),
          isEmpty,
        );
        final ProtocolHistory? history = harness.container
            .read(protocolHistoryStoreProvider)
            .forServer('ams-9')['vless-ws-tls'];
        expect(history?.failures, 1);
        expect(history?.lastFailureAt, isNull);

        // What answered is kept, so an Automatic connect need not re-test.
        harness.xrayTunnel.delayFor = (String _) => 80;
        await notifier.pingProtocols(_deviceId, measureSpeed: false);
        await harness.container
            .read(advancedSettingsControllerProvider.notifier)
            .setDecoySniEnabled(enabled: false);
        await Future<void>.delayed(Duration.zero);
        expect(
          harness.container
              .read(devicesControllerProvider)
              .delaysFor('ams-9')['vless-ws-tls']
              ?.milliseconds,
          80,
        );
      },
    );

    test('reads the server list again before testing', () async {
      // A route the server changed after launch is tested as it is now.
      final harness = _harness();
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await selectMixed(harness);
      harness.repository.servers = <AvailableServer>[
        AvailableServer(
          code: _mixedServer.code,
          displayName: _mixedServer.displayName,
          publicHost: _mixedServer.publicHost,
          profiles: _mixedServer.profiles
              .where((AvailableProfile p) => p.code == 'vless-ws-tls')
              .toList(),
        ),
      ];

      await notifier.pingProtocols(_deviceId);

      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(state.servers.single.profiles, hasLength(1));
      expect(state.protocolDelays.keys, contains('vless-ws-tls'));
      expect(harness.xrayTunnel.measuredConfigs, hasLength(1));
    });

    test(
      'a saved credential from another route is replaced, not tested',
      () async {
        // Issued while the app reached the server directly, it names the
        // direct port; the server now lists the protocol on Cloudflare's.
        final harness = _harness();
        addTearDown(harness.container.dispose);
        const AvailableServer moved = AvailableServer(
          code: 'ams-7',
          displayName: 'Amsterdam 7',
          publicHost: 'ams-7.example.test',
          profiles: <AvailableProfile>[
            AvailableProfile(
              code: 'vless-ws-tls',
              displayName: 'VLESS WS',
              protocolId: 'protocol-2',
              protocolCode: 'vless',
              adBlock: false,
              requiredPort: 443,
            ),
          ],
        );
        harness.repository.servers = <AvailableServer>[moved];
        harness.repository.requestXrayClientResult = _xrayClientResult();
        await harness.container.read(devicesControllerProvider.notifier).load();
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        notifier.selectServer('ams-7');
        final XrayClientResult stale = _xrayClientResult();
        await harness.container
            .read(xrayCredentialStoreProvider)
            .write(
              serverCode: 'ams-7',
              profileCode: 'vless-ws-tls',
              credential: XrayClientResult(
                clientId: stale.clientId,
                uuid: stale.uuid,
                serverAddress: 'direct.example.test',
                port: 8448,
                sni: stale.sni,
                transport: stale.transport,
                transportSecurity: stale.transportSecurity,
                adBlock: false,
              ),
            );

        await notifier.pingProtocols(_deviceId);

        expect(harness.repository.requestXrayClientCalls, 1);
        expect(
          harness.xrayTunnel.measuredConfigs.single,
          isNot(contains('direct.example.test')),
        );
      },
    );

    test('tests every protocol for real, each the way it connects', () async {
      // A real request per protocol, as v2ray does: gRPC through nginx once
      // answered a port check and carried nothing, which only this catches.
      final harness = _harness();
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await selectMixed(harness);

      await notifier.pingProtocols(_deviceId);

      final Map<String, ProtocolDelay> delays = harness.container
          .read(devicesControllerProvider)
          .protocolDelays;
      expect(delays['vless-ws-tls']?.milliseconds, 120);
      expect(delays['vless-grpc-tls']?.outcome, DelayOutcome.measured);
      expect(delays['hysteria2']?.outcome, DelayOutcome.measured);
      expect(delays['wg-default']?.outcome, DelayOutcome.measured);
      final List<String> configs = harness.xrayTunnel.measuredConfigs;
      expect(configs, hasLength(4));
      // Hysteria2 through the reference client, which keeps Salamander;
      // WireGuard through Xray's own WireGuard client.
      expect(
        configs.where((String c) => c.contains('nebulaHysteriaConfig')),
        hasLength(1),
      );
      expect(
        configs.where((String c) => c.contains('"protocol":"wireguard"')),
        hasLength(1),
      );
      // One peer and one measurement answer for both WireGuard profiles:
      // asked again per profile, the server refused while applying the first.
      expect(delays['wg-adblock']?.outcome, DelayOutcome.measured);
      // The WireGuard peer is kept, as a connect keeps it.
      expect(harness.repository.requestPeerCalls, 1);
      expect(harness.repository.revokePeerCalls, 0);
      expect(
        harness.container.read(devicesControllerProvider).pinging,
        isFalse,
      );
    });

    test(
      'measures the profiles at once, not one timeout after another',
      () async {
        // One after another, every unreachable profile cost its full timeout
        // in turn, and a server of twelve took over a minute.
        final harness = _harness();
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await selectMixed(harness);
        final Completer<void> gate = Completer<void>();
        harness.xrayTunnel.measureGate = gate;

        final Future<void> pinging = notifier.pingProtocols(_deviceId);
        // All four, or as many as ever start while none may finish.
        for (
          int wait = 0;
          wait < 100 && harness.xrayTunnel.measuredConfigs.length < 4;
          wait++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }

        // Every profile is being measured together.
        expect(harness.xrayTunnel.measuredConfigs, hasLength(4));
        gate.complete();
        await pinging;
      },
    );

    test(
      'a credential already on the phone is tested without asking',
      () async {
        // As v2ray tests the configs it holds. Asked all at once, the server
        // takes a device's requests in turn and the later ones time out.
        final harness = _harness();
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await selectMixed(harness);
        await notifier.pingProtocols(_deviceId);
        final int asked = harness.repository.requestXrayClientCalls;

        await notifier.pingProtocols(_deviceId);

        expect(harness.repository.requestXrayClientCalls, asked);
      },
    );

    test('tests the server the picker shows, before it is chosen', () async {
      // Seen on Windows: a first-time user, who had not pressed "Use" yet,
      // pressed Test and nothing happened -- it tested only the selection.
      final harness = _harness();
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[_mixedServer];
      harness.repository.requestXrayClientResult = _xrayClientResult();
      harness.repository.requestPeerResult = _peerResult();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      await notifier.load();

      await notifier.pingProtocols(_deviceId, server: _mixedServer);

      expect(harness.xrayTunnel.measuredConfigs, isNotEmpty);
      expect(
        harness.container
            .read(devicesControllerProvider)
            .protocolDelays['vless-ws-tls']
            ?.outcome,
        DelayOutcome.measured,
      );
    });

    test('credentials requested for the test are kept and saved', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await selectMixed(harness);

      await notifier.pingProtocols(_deviceId);

      expect(harness.repository.revokeXrayClientCalls, 0);
      final InMemoryXrayCredentialStore saved = harness.container.read(
        xrayCredentialStoreProvider,
      ) as InMemoryXrayCredentialStore;
      expect(saved.entries, hasLength(3));
    });

    test('a saved credential that fails is tested again as the server now '
        'gives it', () async {
      // The server's IPv4 was swapped: the saved Hysteria2 credential named
      // the old address and tested -1 while connecting worked.
      final harness = _harness();
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await selectMixed(harness);
      await harness.container
          .read(xrayCredentialStoreProvider)
          .write(
            serverCode: 'ams-9',
            profileCode: 'hysteria2',
            credential: const XrayClientResult(
              clientId: 'client-2',
              uuid: 'b2c3d4e5-0000-0000-0000-000000000000',
              serverAddress: '203.0.113.9',
              port: 8450,
              sni: 'ams-3.example.test',
              transport: 'hysteria',
              transportSecurity: 'tls',
              adBlock: false,
            ),
          );
      harness.xrayTunnel.delayFor = (String config) =>
          config.contains('203.0.113.9') ? -1 : 80;

      await notifier.pingProtocols(_deviceId);

      expect(
        harness.container
            .read(devicesControllerProvider)
            .protocolDelays['hysteria2']
            ?.milliseconds,
        80,
      );
      // And the fresh one is what is kept.
      expect(
        (await harness.container
                .read(xrayCredentialStoreProvider)
                .read(serverCode: 'ams-9', profileCode: 'hysteria2'))
            ?.serverAddress,
        'ams-3.example.test',
      );
    });

    test('then measures a download for each protocol that answered', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await selectMixed(harness);
      harness.xrayTunnel.delayFor = (String _) => 90;
      harness.xrayTunnel.downloadFor = (String _) => 12.5;

      await notifier.pingProtocols(_deviceId);

      final ProtocolDelay? ws = harness.container
          .read(devicesControllerProvider)
          .protocolDelays['vless-ws-tls'];
      expect(ws?.milliseconds, 90);
      expect(ws?.megabits, 12.5);
      expect(harness.xrayTunnel.downloadConfigs, isNotEmpty);
    });

    test('a failed protocol is not downloaded through', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await selectMixed(harness);
      harness.xrayTunnel.delayFor = (String _) => -1;
      harness.xrayTunnel.downloadFor = (String _) => 12.5;

      await notifier.pingProtocols(_deviceId);

      expect(harness.xrayTunnel.downloadConfigs, isEmpty);
    });

    test(
      'where downloads cannot be measured, the delay stands alone',
      () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await selectMixed(harness);
        harness.xrayTunnel.delayFor = (String _) => 90;

        await notifier.pingProtocols(_deviceId);

        final ProtocolDelay? ws = harness.container
            .read(devicesControllerProvider)
            .protocolDelays['vless-ws-tls'];
        expect(ws?.milliseconds, 90);
        expect(ws?.megabits, isNull);
      },
    );

    test('a request that does not come back is a failure', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await selectMixed(harness);
      harness.xrayTunnel.delayFor = (String _) => -1;

      await notifier.pingProtocols(_deviceId);

      expect(
        harness.container
            .read(devicesControllerProvider)
            .protocolDelays['vless-ws-tls']
            ?.outcome,
        DelayOutcome.failed,
      );
    });

    test(
      'a platform that cannot measure shows the profile as unreachable',
      () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await selectMixed(harness);
        harness.xrayTunnel.delayFor = (String _) => null;

        await notifier.pingProtocols(_deviceId);

        expect(
          harness.container
              .read(devicesControllerProvider)
              .protocolDelays['vless-ws-tls']
              ?.outcome,
          DelayOutcome.failed,
        );
      },
    );

    test('no credential from the server means the test failed', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await selectMixed(harness);
      harness.repository.requestXrayClientError =
          const NebulaConnectivityException('connection refused');

      await notifier.pingProtocols(_deviceId);

      expect(
        harness.container
            .read(devicesControllerProvider)
            .protocolDelays['vless-ws-tls']
            ?.outcome,
        DelayOutcome.failed,
      );
    });
  });
  test('the controller survives being built again', () async {
    // Changing server rebuilds it on the same object; its dependencies were
    // set once only, and the second build threw. The app drew a grey screen
    // after re-pairing.
    final harness = _harness();
    addTearDown(harness.container.dispose);
    harness.container.read(devicesControllerProvider);

    harness.container.invalidate(devicesControllerProvider);

    expect(
      () => harness.container.read(devicesControllerProvider),
      returnsNormally,
    );
    await harness.container.read(devicesControllerProvider.notifier).load();
  });

  group('selection memory', _selectionMemoryTests);
  group('connect on launch', _connectOnLaunchTests);
  group('a tunnel that is not there', _tunnelHonestyTests);
  group('access that ends', _accessTests);
  group('Disconnect in the notification', _notificationDisconnectTests);
  group('a tunnel from an earlier run', _adoptionTests);
  group('local proxy mode', _localProxyModeTests);
  group('Cancel while connecting', _cancelTests);
  group('on a hostile network', _hostileNetworkTests);
  _fastestTests();

  group('DevicesController.load', () {
    test('populates servers on success', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];

      await harness.container.read(devicesControllerProvider.notifier).load();

      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(state.loadStatus, DevicesLoadStatus.loaded);
      expect(state.servers, hasLength(1));
    });

    test('surfaces a generic message on failure', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      harness.repository.listError = const NebulaApiException(
        statusCode: 500,
        detail: 'Request was not accepted',
      );

      await harness.container.read(devicesControllerProvider.notifier).load();

      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(state.loadStatus, DevicesLoadStatus.failed);
      expect(state.loadErrorMessage, isNotNull);
    });
  });

  group('DevicesController.connect (WireGuard)', () {
    test('does nothing without both a server and profile selected', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );

      await notifier.connect(_deviceId);

      expect(harness.repository.requestPeerCalls, 0);
    });

    test('extra help runs the WireGuard of a server on the client that can '
        'get it through, and starts from the saved key next time', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      await harness.advanced.write(
        AdvancedSettings.defaults.copyWith(extraHelp: true),
      );
      harness.repository
        ..servers = <AvailableServer>[_wireGuardOnlyServer]
        ..requestPeerResult = _peerResult();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      await notifier.load();
      notifier.selectServer('ams-1');
      notifier.selectProfile('wg-default');

      await notifier.connect(_deviceId);

      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(state.tunnelEstablished, isTrue);
      expect(harness.tunnel.connectCalls, 0);
      expect(harness.repository.requestPeerCalls, 1);
      expect(harness.repository.requestXrayClientCalls, 0);
      // Not the system client's name: its handshake would be asked for.
      expect(state.activeProtocolCode, isNot('wireguard'));
      final String config = harness.xrayTunnel.lastConnectConfig!;
      expect(config, contains('"endpoint":"vps1.example.test:51820"'));
      expect(config, contains('"10.77.0.2/32"'));
      expect(config, contains('"noise"'));

      await notifier.disconnect(_deviceId);
      expect(harness.xrayTunnel.disconnectCalls, 1);
      harness.repository.requestPeerError = const NebulaConnectivityException(
        'offline',
      );
      await notifier.connect(_deviceId);
      expect(
        harness.container.read(devicesControllerProvider).tunnelEstablished,
        isTrue,
      );
    });

    test('rules apply to the WireGuard of a server', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      await harness.advanced.write(
        AdvancedSettings.defaults.copyWith(iranDirect: true),
      );
      harness.repository
        ..servers = <AvailableServer>[_wireGuardOnlyServer]
        ..requestPeerResult = _peerResult();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      await notifier.load();
      notifier.selectServer('ams-1');
      notifier.selectProfile('wg-default');

      await notifier.connect(_deviceId);

      expect(harness.tunnel.connectCalls, 0);
      final String config = harness.xrayTunnel.lastConnectConfig!;
      expect(config, contains('geoip:ir'));
      // Only extra help changes how the connection itself looks.
      expect(config, isNot(contains('"noise"')));
    });

    test('the system client runs WireGuard only where no rule is on', () {
      const AdvancedSettings off = AdvancedSettings.defaults;
      expect(wireGuardOnXray(off), isFalse);
      for (final AdvancedSettings on in <AdvancedSettings>[
        off.copyWith(extraHelp: true),
        off.copyWith(blockAds: true),
        off.copyWith(iranDirect: true),
        off.copyWith(routingMode: RoutingMode.sanctionedOnly),
        off.copyWith(bypassDomains: <String>['example.com']),
      ]) {
        expect(wireGuardOnXray(on), isTrue);
      }
    });

    test(
      'sends a freshly generated public key and stores the peer result',
      () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
        await harness.container.read(devicesControllerProvider.notifier).load();
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        notifier.selectServer('ams-1');
        notifier.selectProfile('wg-default');
        harness.repository.requestPeerResult = _peerResult();

        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(harness.repository.requestPeerCalls, 1);
        expect(harness.repository.lastRequestedServerCode, 'ams-1');
        expect(harness.repository.lastRequestedPublicKey, isNotEmpty);
        expect(state.isConnected, isTrue);
        expect(state.connectedServerCode, 'ams-1');
        expect(state.activeProtocolCode, 'wireguard');
        // The generated private key must have been persisted so a later
        // connect attempt reuses this device's identity instead of minting a
        // new one.
        expect(await harness.keyStore.readPrivateKey(), isNotNull);
        // A real local tunnel was requested and brought up.
        expect(state.tunnelEstablished, isTrue);
        expect(harness.tunnel.requestPermissionCalls, 1);
        expect(harness.tunnel.connectCalls, 1);
        expect(harness.tunnel.lastConnectConfig, contains('[Interface]'));
        expect(harness.tunnel.lastConnectConfig, contains('10.77.0.2/32'));
        // The Xray path must not have been touched.
        expect(harness.xrayTunnel.connectCalls, 0);
      },
    );

    test('a server that never answers is not called Protected', () async {
      // What a network that drops WireGuard looks like from here: the
      // interface comes up, and no handshake ever completes. Measured on the
      // production phone -- every retry left over Wi-Fi, none arrived.
      final harness = _harness();
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
      await harness.container.read(devicesControllerProvider.notifier).load();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      notifier.selectServer('ams-1');
      notifier.selectProfile('wg-default');
      harness.repository.requestPeerResult = _peerResult();
      harness.tunnel.handshake = false;

      await notifier.connect(_deviceId);

      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(state.isConnected, isFalse);
      expect(state.tunnelEstablished, isFalse);
      expect(state.isSubmitting, isFalse);
      // Undone on both ends, not merely hidden.
      expect(harness.tunnel.disconnectCalls, 1);
      expect(harness.repository.revokePeerCalls, 1);
      expect(state.actionErrorMessage, contains('blocking'));
      // Three attempts' worth of waiting, not one look.
      expect(harness.tunnel.hasHandshakeCalls, greaterThan(1));

      // Doing what the message says takes the message away.
      notifier.selectProfile('wg-default');
      expect(
        harness.container.read(devicesControllerProvider).actionErrorMessage,
        isNull,
      );
    });

    test('a handshake that carries nothing is undone too', () async {
      // The server's handshakes get in, the device's traffic does not,
      // and the screen must not say Protected.
      final harness = _harness(
        tunnelCarries: (_, {bool slow = false}) async => false,
      );
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
      await harness.container.read(devicesControllerProvider.notifier).load();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      notifier.selectServer('ams-1');
      notifier.selectProfile('wg-default');
      harness.repository.requestPeerResult = _peerResult();
      harness.tunnel.handshake = true;

      await notifier.connect(_deviceId);

      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(state.tunnelEstablished, isFalse);
      expect(harness.tunnel.disconnectCalls, 1);
      expect(state.actionErrorMessage, contains('blocking'));
    });

    test(
      'a picked protocol is up once it answers, before data moves',
      () async {
        // As in v2rayNG: the 128 KB check runs in the background for a protocol
        // the person picked; only Automatic waits for it.
        final harness = _harness(tunnelMovesData: (_) async => false);
        addTearDown(harness.container.dispose);
        harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
        await harness.container.read(devicesControllerProvider.notifier).load();
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        notifier.selectServer('ams-1');
        notifier.selectProfile('wg-default');
        harness.repository.requestPeerResult = _peerResult();
        harness.tunnel.handshake = true;

        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.tunnelEstablished, isTrue);
        expect(harness.tunnel.disconnectCalls, 0);
      },
    );

    test(
      'a server under maintenance is not connected to, and says why',
      () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        harness.repository.servers = <AvailableServer>[
          AvailableServer(
            code: _wireGuardOnlyServer.code,
            displayName: _wireGuardOnlyServer.displayName,
            publicHost: _wireGuardOnlyServer.publicHost,
            profiles: _wireGuardOnlyServer.profiles,
            maintenance: true,
          ),
        ];
        await harness.container.read(devicesControllerProvider.notifier).load();
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        notifier.selectServer('ams-1');
        notifier.selectProfile('wg-default');

        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(harness.repository.requestPeerCalls, 0);
        expect(state.tunnelEstablished, isFalse);
        expect(
          state.actionErrorMessage,
          harness.container.read(appTextProvider).errorServerMaintenance,
        );
      },
    );

    test('a server that answers on a retry is connected', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
      await harness.container.read(devicesControllerProvider.notifier).load();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      notifier.selectServer('ams-1');
      notifier.selectProfile('wg-default');
      harness.repository.requestPeerResult = _peerResult();
      harness.tunnel.handshakeAnswers.addAll(<bool?>[false, false, false]);

      await notifier.connect(_deviceId);

      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(state.tunnelEstablished, isTrue);
      expect(state.actionErrorMessage, isNull);
      expect(harness.tunnel.hasHandshakeCalls, 4);
      expect(harness.repository.revokePeerCalls, 0);
    });

    test(
      'a platform that cannot tell keeps the tunnel it brought up',
      () async {
        // Not knowing is not the same as knowing it failed.
        final harness = _harness();
        addTearDown(harness.container.dispose);
        harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
        await harness.container.read(devicesControllerProvider.notifier).load();
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        notifier.selectServer('ams-1');
        notifier.selectProfile('wg-default');
        harness.repository.requestPeerResult = _peerResult();
        harness.tunnel.handshake = null;

        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.tunnelEstablished, isTrue);
        expect(harness.tunnel.disconnectCalls, 0);
      },
    );

    test(
      'records the peer but not a tunnel when VPN permission is denied',
      () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
        await harness.container.read(devicesControllerProvider.notifier).load();
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        notifier.selectServer('ams-1');
        notifier.selectProfile('wg-default');
        harness.repository.requestPeerResult = _peerResult();
        harness.tunnel.permissionGranted = false;

        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        // The server-side peer is still recorded -- the server did accept
        // this device, even though no local tunnel could come up.
        expect(state.isConnected, isTrue);
        expect(state.tunnelEstablished, isFalse);
        expect(state.actionErrorMessage, 'VPN permission was not granted.');
        expect(harness.tunnel.connectCalls, 0);
      },
    );

    test('records the peer but not a tunnel when the platform tunnel fails to start', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
      await harness.container.read(devicesControllerProvider.notifier).load();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      notifier.selectServer('ams-1');
      notifier.selectProfile('wg-default');
      harness.repository.requestPeerResult = _peerResult();
      harness.tunnel.connectError = StateError('wireguard.exe failed');

      await notifier.connect(_deviceId);

      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(state.isConnected, isTrue);
      expect(state.tunnelEstablished, isFalse);
      expect(state.actionErrorMessage, isNotNull);
    });

    test(
      'reuses an existing stored key instead of generating a new one',
      () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        await harness.keyStore.writePrivateKey(
          'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
        );
        harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
        await harness.container.read(devicesControllerProvider.notifier).load();
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        notifier.selectServer('ams-1');
        notifier.selectProfile('wg-default');
        harness.repository.requestPeerResult = _peerResult();

        await notifier.connect(_deviceId);

        expect(
          await harness.keyStore.readPrivateKey(),
          'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
        );
      },
    );

    test(
      'a failed request surfaces an error and leaves the peer unset',
      () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
        await harness.container.read(devicesControllerProvider.notifier).load();
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        notifier.selectServer('ams-1');
        notifier.selectProfile('wg-default');
        harness.repository.requestPeerError = const NebulaApiException(
          statusCode: 409,
          detail: 'Device already has a WireGuard peer',
        );

        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.isConnected, isFalse);
        expect(state.actionErrorMessage, 'Device already has a WireGuard peer');
      },
    );
  });

  group('DevicesController.connect (Xray)', () {
    Future<DevicesController> setUpXraySelection(
      ({
        ProviderContainer container,
        FakeServerRepository repository,
        InMemoryWireGuardKeyStore keyStore,
        FakeTunnelController tunnel,
        FakeXrayTunnelController xrayTunnel,
        InMemorySelectionStore selections,
        InMemorySplitTunnelStore splitTunnel,
        InMemoryProtectionStore protection,
        InMemoryAdvancedSettingsStore advanced,
      })
      harness,
    ) async {
      harness.repository.servers = <AvailableServer>[_xrayOnlyServer];
      await harness.container.read(devicesControllerProvider.notifier).load();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      notifier.selectServer('ams-2');
      notifier.selectProfile('vless-xhttp-tls');
      return notifier;
    }

    test(
      'a server that cannot be reached connects on the saved credential',
      () async {
        // The whole point of the saved credential: when the API's address is
        // blocked, the tunnel is the only way back to it, and the credential
        // for that tunnel is already on the phone.
        final harness = _harness();
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpXraySelection(harness);
        // Saved by an earlier run whose tunnel ended without Disconnect -- a
        // drop, a reboot. Disconnect revokes, and so forgets it too.
        await harness.container
            .read(xrayCredentialStoreProvider)
            .write(
              serverCode: 'ams-2',
              profileCode: 'vless-xhttp-tls',
              credential: _xrayClientResult(),
            );
        harness.repository.requestXrayClientResult = _xrayClientResult();

        harness.repository.requestXrayClientError =
            const NebulaConnectivityException('connection refused');
        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.tunnelEstablished, isTrue);
        expect(state.xrayClient?.uuid, _xrayClientResult().uuid);
        // Recorded, so the screen can say the server did not confirm this.
        expect(state.fromSavedCredential, isTrue);
        expect(state.actionErrorMessage, isNull);
      },
    );

    group('connecting from the saved credential', () {
      // The server hands each device the same credential every time, so the
      // saved one starts the tunnel without a round trip first -- what
      // v2rayNG does with its saved config. The server is asked afterwards.
      Future<DevicesController> saved(
        ({
          ProviderContainer container,
          FakeServerRepository repository,
          InMemoryWireGuardKeyStore keyStore,
          FakeTunnelController tunnel,
          FakeXrayTunnelController xrayTunnel,
          InMemorySelectionStore selections,
          InMemorySplitTunnelStore splitTunnel,
          InMemoryProtectionStore protection,
          InMemoryAdvancedSettingsStore advanced,
        })
        harness,
      ) async {
        final DevicesController notifier = await setUpXraySelection(harness);
        await harness.container
            .read(xrayCredentialStoreProvider)
            .write(
              serverCode: 'ams-2',
              profileCode: 'vless-xhttp-tls',
              credential: _xrayClientResult(),
            );
        harness.repository.requestXrayClientResult = _xrayClientResult();
        return notifier;
      }

      test('the tunnel starts before the server is asked', () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await saved(harness);
        int callsWhenStarted = -1;
        harness.xrayTunnel.onConnect = () =>
            callsWhenStarted = harness.repository.requestXrayClientCalls;

        await notifier.connect(_deviceId);
        await Future<void>.delayed(Duration.zero);

        expect(callsWhenStarted, 0);
        expect(harness.repository.requestXrayClientCalls, 1);
        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.tunnelEstablished, isTrue);
        expect(state.fromSavedCredential, isFalse);
      });

      test(
        'a refusal that arrives afterwards takes it down, with the reason',
        () async {
          final harness = _harness();
          addTearDown(harness.container.dispose);
          final DevicesController notifier = await saved(harness);
          harness.repository.requestXrayClientError = const NebulaApiException(
            statusCode: 402,
            detail: 'quota',
          );

          await notifier.connect(_deviceId);
          // The refusal arrives in the background; then the disconnect runs.
          for (int i = 0; i < 60; i++) {
            if (!harness.container
                .read(devicesControllerProvider)
                .tunnelEstablished) {
              break;
            }
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }

          final DevicesState state = harness.container.read(
            devicesControllerProvider,
          );
          expect(state.tunnelEstablished, isFalse);
          expect(
            state.actionErrorMessage,
            harness.container.read(appTextProvider).errorQuotaExhausted,
          );
        },
      );

      test('with the kill switch on, the refusal is only said', () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        await _killSwitchOnAComputer(harness.container);
        final DevicesController notifier = await saved(harness);
        harness.repository.requestXrayClientError = const NebulaApiException(
          statusCode: 402,
          detail: 'quota',
        );
        DevicesState state() =>
            harness.container.read(devicesControllerProvider);

        await notifier.connect(_deviceId);
        for (int i = 0; i < 60 && state().actionErrorMessage == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }

        expect(
          state().actionErrorMessage,
          harness.container.read(appTextProvider).errorQuotaExhausted,
        );
        expect(state().tunnelEstablished, isTrue);
      });

      test('a sign-in that cannot be renewed leaves the tunnel up', () async {
        // A token refresh that fails on a flaky network, followed by a 401,
        // must not be taken for a refusal: that dropped a working tunnel
        // again and again.
        final harness = _harness();
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await saved(harness);
        harness.repository.requestXrayClientError = const NebulaApiException(
          statusCode: 401,
          detail: 'Authentication was not accepted',
        );

        await notifier.connect(_deviceId);
        await Future<void>.delayed(const Duration(milliseconds: 300));

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.tunnelEstablished, isTrue);
        expect(state.actionErrorMessage, isNull);
      });

      test(
        'a saved credential that carries nothing is replaced by a new one',
        () async {
          int probes = 0;
          // The first tunnel (old credential) carries nothing; the next does.
          final harness = _harness(
            tunnelCarries: (_, {bool slow = false}) async => ++probes > 6,
          );
          addTearDown(harness.container.dispose);
          final DevicesController notifier = await saved(harness);
          const XrayClientResult rotated = XrayClientResult(
            clientId: 'client-1',
            uuid: 'ffffffff-0000-0000-0000-000000000000',
            serverAddress: 'ams-1.example.test',
            port: 443,
            sni: 'ams-1.example.test',
            transport: 'xhttp',
            transportSecurity: 'tls',
            adBlock: false,
            path: '/xhttp-path',
          );
          harness.repository.requestXrayClientResult = rotated;
          // The screen stays on Connecting from the tap to the end: it
          // flashed Off between the two tries.
          final List<bool> submitting = <bool>[];
          harness.container.listen<DevicesState>(
            devicesControllerProvider,
            (_, DevicesState next) => submitting.add(next.isSubmitting),
          );

          await notifier.connect(_deviceId);

          final DevicesState state = harness.container.read(
            devicesControllerProvider,
          );
          expect(harness.xrayTunnel.connectCalls, 2);
          expect(state.tunnelEstablished, isTrue);
          expect(state.xrayClient?.uuid, rotated.uuid);
          final int last = submitting.lastIndexOf(true);
          expect(
            submitting.sublist(0, last + 1),
            everyElement(isTrue),
            reason: 'Off shown between the tries',
          );
        },
      );

      test(
        'a revoked saved credential that fails the start is replaced too',
        () async {
          // Hysteria2 logs in as it starts: a revoked credential failed the
          // start itself, and the phone retried it on every connect.
          final harness = _harness();
          addTearDown(harness.container.dispose);
          final DevicesController notifier = await saved(harness);
          const XrayClientResult rotated = XrayClientResult(
            clientId: 'client-1',
            uuid: 'eeeeeeee-0000-0000-0000-000000000000',
            serverAddress: 'ams-1.example.test',
            port: 443,
            sni: 'ams-1.example.test',
            transport: 'xhttp',
            transportSecurity: 'tls',
            adBlock: false,
            path: '/xhttp-path',
          );
          harness.repository.requestXrayClientResult = rotated;
          harness.xrayTunnel.connectError = Exception('auth error');
          harness.xrayTunnel.onConnect = () {
            if (harness.xrayTunnel.connectCalls == 2) {
              harness.xrayTunnel.connectError = null;
            }
          };

          await notifier.connect(_deviceId);

          final DevicesState state = harness.container.read(
            devicesControllerProvider,
          );
          expect(harness.xrayTunnel.connectCalls, 2);
          expect(state.tunnelEstablished, isTrue);
          expect(state.xrayClient?.uuid, rotated.uuid);
        },
      );

      test('a start that fails with the server\'s own credential is not '
          'retried', () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await saved(harness);
        harness.xrayTunnel.connectError = Exception('blocked');

        await notifier.connect(_deviceId);

        expect(harness.xrayTunnel.connectCalls, 1);
        expect(
          harness.container.read(devicesControllerProvider).tunnelEstablished,
          isFalse,
        );
      });

      test('through Cloudflare, a tunnel that carries nothing is redialled '
          'without ECH before giving up', () async {
        // Iran stopped answering ECH's public name on 2026-10-21; the same
        // credential through a clean address with another hello got through.
        late final FakeXrayTunnelController tunnel;
        final harness = _harness(
          tunnelCarries: (_, {bool slow = false}) async =>
              !(tunnel.lastConnectConfig ?? '').contains('echConfigList'),
        );
        tunnel = harness.xrayTunnel;
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpXraySelection(harness);
        harness.repository.requestXrayClientResult = const XrayClientResult(
          clientId: 'client-1',
          uuid: '11111111-2222-3333-4444-555555555555',
          serverAddress: 'cdn.example.test',
          port: 443,
          sni: 'cdn.example.test',
          transport: 'websocket',
          transportSecurity: 'tls',
          adBlock: false,
          path: '/ws',
          echConfigList: 'cloudflare-ech.com+https://dns.example/dns-query',
        );

        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.tunnelEstablished, isTrue);
        expect(harness.xrayTunnel.connectCalls, 2);
        expect(harness.xrayTunnel.lastConnectConfig, contains('http/1.1'));
        // The second dial: plain, no ECH, the WebSocket's own ALPN.
        expect(
          harness.xrayTunnel.lastConnectConfig,
          isNot(contains('echConfigList')),
        );
        expect(harness.xrayTunnel.lastConnectConfig, contains('"chrome"'));
      });

      XrayClientResult twoRoutes({bool first = true}) => XrayClientResult(
        clientId: 'client-1',
        uuid: '11111111-2222-3333-4444-555555555555',
        serverAddress: 'cdn.example.test',
        port: 443,
        sni: 'cdn.example.test',
        transport: 'websocket',
        transportSecurity: 'tls',
        adBlock: false,
        path: '/ws',
        echConfigList: 'cloudflare-ech.com+https://dns.example/dns-query',
        direct: (
          address: 'de.example.test',
          port: 8448,
          sni: 'de.example.test',
          first: first,
        ),
      );

      Future<LastCdnDial> noDialsYet() async {
        SharedPreferences.setMockInitialValues(<String, Object>{});
        return LastCdnDial(await SharedPreferences.getInstance());
      }

      test('the server itself is dialled before its CDN', () async {
        final harness = _harness(
          tunnelCarries: (_, {bool slow = false}) async => true,
        );
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpXraySelection(harness);
        harness.repository.requestXrayClientResult = twoRoutes();

        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.tunnelEstablished, isTrue);
        expect(harness.xrayTunnel.connectCalls, 1);
        expect(
          harness.xrayTunnel.lastConnectConfig,
          contains('de.example.test'),
        );
        expect(
          harness.xrayTunnel.lastConnectConfig,
          isNot(contains('cdn.example.test')),
        );
        expect(state.xrayClient?.serverAddress, 'de.example.test');
      });

      test('with the CDN put first by the administrator, the server itself is '
          'the backup', () async {
        late final FakeXrayTunnelController tunnel;
        final harness = _harness(
          extra: <Override>[
            lastCdnDialProvider.overrideWithValue(await noDialsYet()),
          ],
          tunnelCarries: (_, {bool slow = false}) async =>
              (tunnel.lastConnectConfig ?? '').contains('de.example.test'),
        );
        tunnel = harness.xrayTunnel;
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpXraySelection(harness);
        harness.repository.requestXrayClientResult = twoRoutes(first: false);

        await notifier.connect(_deviceId);
        // The CDN once, then the server itself: none of the CDN's other
        // shapes in between.
        expect(harness.xrayTunnel.connectCalls, 2);
        expect(
          harness.container.read(devicesControllerProvider).tunnelEstablished,
          isTrue,
        );
      });

      test('a direct route that carries nothing gives way to the CDN, which '
          'the next connect starts with', () async {
        late final FakeXrayTunnelController tunnel;
        final harness = _harness(
          extra: <Override>[
            lastCdnDialProvider.overrideWithValue(await noDialsYet()),
          ],
          tunnelCarries: (_, {bool slow = false}) async =>
              (tunnel.lastConnectConfig ?? '').contains('cdn.example.test'),
        );
        tunnel = harness.xrayTunnel;
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpXraySelection(harness);
        harness.repository.requestXrayClientResult = twoRoutes();

        await notifier.connect(_deviceId);
        expect(harness.xrayTunnel.connectCalls, 2);
        expect(
          harness.container.read(devicesControllerProvider).tunnelEstablished,
          isTrue,
        );
        expect(harness.xrayTunnel.lastConnectConfig, contains('echConfigList'));

        await notifier.disconnect(_deviceId);
        await notifier.connect(_deviceId);
        expect(harness.xrayTunnel.connectCalls, 3);
      });

      group('Prefer IPv6', () {
        const String ip = '2001:db8::7';
        Future<
          ({
            FakeXrayTunnelController tunnel,
            ProviderContainer container,
            DevicesController notifier,
          })
        >
        prefers({
          bool on = true,
          bool deviceHas = true,
          bool carries = true,
          String? address = ip,
        }) async {
          serverIpv6Addresses.clear();
          late final FakeXrayTunnelController tunnel;
          final harness = _harness(
            extra: <Override>[
              deviceHasIpv6Provider.overrideWithValue(() async => deviceHas),
              ipv6LookupProvider.overrideWithValue((String _) async => address),
            ],
            tunnelCarries: (_, {bool slow = false}) async =>
                carries || !(tunnel.lastConnectConfig ?? '').contains(ip),
          );
          tunnel = harness.xrayTunnel;
          harness.repository.requestXrayClientResult = twoRoutes();
          addTearDown(harness.container.dispose);
          await harness.advanced.write(
            AdvancedSettings.defaults.copyWith(preferIpv6: on),
          );
          return (
            tunnel: tunnel,
            container: harness.container,
            notifier: await setUpXraySelection(harness),
          );
        }

        test(
          'dials the server at its IPv6 address, keeping its TLS name',
          () async {
            final h = await prefers();
            await h.notifier.connect(_deviceId);
            expect(h.tunnel.connectCalls, 1);
            expect(h.tunnel.lastConnectConfig, contains('"address":"$ip"'));
            expect(
              h.container.read(devicesControllerProvider).tunnelEstablished,
              isTrue,
            );
          },
        );

        test('an address that carries nothing gives way to IPv4, first the '
            'next time too', () async {
          final h = await prefers(carries: false);
          await h.notifier.connect(_deviceId);
          expect(h.tunnel.connectCalls, 2);
          expect(h.tunnel.lastConnectConfig, isNot(contains(ip)));
          expect(
            h.container.read(devicesControllerProvider).tunnelEstablished,
            isTrue,
          );
          await h.notifier.disconnect(_deviceId);
          await h.notifier.connect(_deviceId);
          expect(h.tunnel.connectCalls, 3);
          expect(h.tunnel.lastConnectConfig, isNot(contains(ip)));
        });

        test(
          'an engine that cannot start over IPv6 starts over IPv4',
          () async {
            final h = await prefers();
            h.tunnel.onConnect = () => h.tunnel.connectError =
                h.tunnel.connectCalls == 1 ? StateError('stopped') : null;
            await h.notifier.connect(_deviceId);
            expect(h.tunnel.connectCalls, 2);
            expect(h.tunnel.lastConnectConfig, isNot(contains(ip)));
            expect(
              h.container.read(devicesControllerProvider).tunnelEstablished,
              isTrue,
            );
          },
        );

        test(
          'IPv4 as before: switched off, or no IPv6 on either side',
          () async {
            for (final Future<
                  ({
                    FakeXrayTunnelController tunnel,
                    ProviderContainer container,
                    DevicesController notifier,
                  })
                >
                setting
                in [
                  prefers(on: false),
                  prefers(deviceHas: false),
                  prefers(address: null),
                ]) {
              final h = await setting;
              await h.notifier.connect(_deviceId);
              expect(h.tunnel.connectCalls, 1);
              expect(h.tunnel.lastConnectConfig, isNot(contains(ip)));
            }
          },
        );
      });

      test('a direct route that stalls on real data is left on, and the CDN '
          'comes first next time', () async {
        final LastCdnDial dials = await noDialsYet();
        final harness = _harness(
          tunnelCarries: (_, {bool slow = false}) async => true,
          tunnelMovesData: (_) async => false,
          tunnelMovesBulkData: (_) async => false,
          extra: <Override>[lastCdnDialProvider.overrideWithValue(dials)],
        );
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpXraySelection(harness);
        harness.repository.requestXrayClientResult = twoRoutes();

        await notifier.connect(_deviceId);
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(
          harness.container.read(devicesControllerProvider).tunnelEstablished,
          isTrue,
        );
        expect(harness.xrayTunnel.connectCalls, 1);
        await notifier.disconnect(_deviceId);
        await notifier.connect(_deviceId);
        expect(harness.xrayTunnel.connectCalls, 2);
        expect(
          harness.xrayTunnel.lastConnectConfig,
          contains('cdn.example.test'),
        );
      });

      test('a tunnel that answers too slowly is not Protected', () async {
        // Raw TCP+TLS to a throttled address: each small request took 5-7 s
        // and nothing larger got through, while the screen said Protected.
        int probes = 0;
        final harness = _harness(
          tunnelCarries: (_, {bool slow = false}) async {
            if ((++probes).isOdd) {
              return true;
            }
            await Future<void>.delayed(const Duration(seconds: 5));
            return true;
          },
        );
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await saved(harness);

        await notifier.connect(_deviceId);

        expect(
          harness.container.read(devicesControllerProvider).tunnelEstablished,
          isFalse,
        );
      });

      test('a CDN connection tells the address scan what to test', () async {
        // Learned only when that screen was opened while connected, a
        // connect-then-disconnect left it asking to connect once.
        final harness = _harness();
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await saved(harness);

        await notifier.connect(_deviceId);
        await Future<void>.delayed(Duration.zero);

        expect(
          harness.container
              .read(advancedSettingsControllerProvider)
              .cleanIpHost,
          _xrayClientResult().serverAddress,
        );
      });

      test('the same credential again is not tried twice', () async {
        final harness = _harness(
          tunnelCarries: (_, {bool slow = false}) async => false,
        );
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await saved(harness);

        await notifier.connect(_deviceId);

        expect(harness.xrayTunnel.connectCalls, 1);
        expect(
          harness.container.read(devicesControllerProvider).tunnelEstablished,
          isFalse,
        );
      });
    });

    test('once the server answers again, a saved-credential connection is replaced', () async {
      // A tunnel raised with the phone offline did not recover when the
      // network came back (measured on a phone); one raised online did. So
      // the moment the server can be reached, the saved-credential connection
      // is swapped for one the server has just issued.
      bool carries = true;
      final harness = _harness(
        tunnelCarries: (_, {bool slow = false}) async {
          final bool now = carries;
          carries = true;
          return now;
        },
      );
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await setUpXraySelection(harness);
      // Saved by an earlier run whose tunnel ended without Disconnect -- a
      // drop, a reboot. Disconnect revokes, and so forgets it too.
      await harness.container
          .read(xrayCredentialStoreProvider)
          .write(
            serverCode: 'ams-2',
            profileCode: 'vless-xhttp-tls',
            credential: _xrayClientResult(),
          );
      harness.repository.requestXrayClientResult = _xrayClientResult();
      harness.repository.requestXrayClientError =
          const NebulaConnectivityException('connection refused');
      await notifier.connect(_deviceId);
      expect(
        harness.container.read(devicesControllerProvider).fromSavedCredential,
        isTrue,
      );
      final int callsBefore = harness.repository.requestXrayClientCalls;

      harness.repository.requestXrayClientError = null;
      carries = false;
      await notifier.refreshAfterOffline(_deviceId);

      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(harness.repository.requestXrayClientCalls, callsBefore + 1);
      expect(state.tunnelEstablished, isTrue);
      expect(state.fromSavedCredential, isFalse);
    });

    test('one that works is kept, and with the kill switch on a silent one '
        'too', () async {
      for (final bool works in <bool>[true, false]) {
        bool carries = true;
        final harness = _harness(
          tunnelCarries: (_, {bool slow = false}) async => carries,
        );
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpXraySelection(harness);
        await harness.container
            .read(xrayCredentialStoreProvider)
            .write(
              serverCode: 'ams-2',
              profileCode: 'vless-xhttp-tls',
              credential: _xrayClientResult(),
            );
        harness.repository.requestXrayClientError =
            const NebulaConnectivityException('connection refused');
        await notifier.connect(_deviceId);
        harness.repository.requestXrayClientError = null;
        if (!works) {
          carries = false;
          await _killSwitchOnAComputer(harness.container);
        }
        await notifier.refreshAfterOffline(_deviceId);

        expect(harness.xrayTunnel.connectCalls, 1);
        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.tunnelEstablished, isTrue);
        expect(state.fromSavedCredential, !works);
      }
    });

    test('a connection the server issued is left alone', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await setUpXraySelection(harness);
      harness.repository.requestXrayClientResult = _xrayClientResult();
      await notifier.connect(_deviceId);
      final int callsBefore = harness.repository.requestXrayClientCalls;

      await notifier.refreshAfterOffline(_deviceId);

      expect(harness.repository.requestXrayClientCalls, callsBefore);
      expect(
        harness.container.read(devicesControllerProvider).tunnelEstablished,
        isTrue,
      );
    });

    test(
      'Disconnect keeps the credential, so an offline connect can use it',
      () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpXraySelection(harness);
        harness.repository.requestXrayClientResult = _xrayClientResult();
        await notifier.connect(_deviceId);
        await notifier.disconnect(_deviceId);

        harness.repository.requestXrayClientError =
            const NebulaConnectivityException('connection refused');
        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.tunnelEstablished, isTrue);
        expect(state.fromSavedCredential, isTrue);
      },
    );

    test(
      'with nothing saved, an unreachable server is still a failed connect',
      () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpXraySelection(harness);
        harness.repository.requestXrayClientError =
            const NebulaConnectivityException('connection refused');

        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.tunnelEstablished, isFalse);
        expect(state.fromSavedCredential, isFalse);
        expect(state.actionErrorMessage, isNotNull);
      },
    );

    test('the notification is titled with the server people chose', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await setUpXraySelection(harness);
      harness.repository.requestXrayClientResult = _xrayClientResult();

      await notifier.connect(_deviceId);

      expect(harness.xrayTunnel.lastSessionName, 'Amsterdam 2');
      expect(harness.xrayTunnel.lastNotificationShowsSpeed, isTrue);
      expect(harness.xrayTunnel.lastDisconnectLabel, 'Disconnect');
    });

    test('turning the speed off reaches the notification', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      await harness.protection.write(
        ProtectionPreferences.defaults.copyWith(notificationSpeed: false),
      );
      final DevicesController notifier = await setUpXraySelection(harness);
      harness.repository.requestXrayClientResult = _xrayClientResult();

      await notifier.connect(_deviceId);

      expect(harness.xrayTunnel.lastNotificationShowsSpeed, isFalse);
    });

    test('requests an Xray client and brings up the tunnel', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await setUpXraySelection(harness);
      harness.repository.requestXrayClientResult = _xrayClientResult();

      await notifier.connect(_deviceId);

      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(harness.repository.requestXrayClientCalls, 1);
      expect(harness.repository.lastXrayRequestedServerCode, 'ams-2');
      expect(
        harness.repository.lastXrayRequestedProfileCode,
        'vless-xhttp-tls',
      );
      expect(state.isConnected, isTrue);
      expect(state.connectedServerCode, 'ams-2');
      expect(state.activeProtocolCode, 'vless');
      expect(state.activeProfileCode, 'vless-xhttp-tls');
      expect(state.tunnelEstablished, isTrue);
      expect(harness.xrayTunnel.requestPermissionCalls, 1);
      expect(harness.xrayTunnel.connectCalls, 1);
      expect(
        harness.xrayTunnel.lastConnectConfig,
        contains('ams-1.example.test'),
      );
      expect(harness.xrayTunnel.lastConnectConfig, contains('xhttp'));
      // The WireGuard path must not have been touched.
      expect(harness.tunnel.connectCalls, 0);
    });

    // Xray's tunnel is up once the engine starts, server or no server. With
    // saved credentials for a server that was gone, Windows said Protected
    // for a minute and a half while every lookup failed.
    test('takes an Xray tunnel down again when nothing gets through', () async {
      int probes = 0;
      final harness = _harness(
        tunnelCarries: (_, {bool slow = false}) async {
          probes++;
          return false;
        },
      );
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await setUpXraySelection(harness);
      harness.repository.requestXrayClientResult = _xrayClientResult();

      await notifier.connect(_deviceId);

      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      // Three tries, two requests at a time.
      expect(probes, 6);
      expect(harness.xrayTunnel.connectCalls, 1);
      expect(harness.xrayTunnel.disconnectCalls, greaterThanOrEqualTo(1));
      expect(state.tunnelEstablished, isFalse);
      expect(state.isConnected, isFalse);
      expect(
        state.actionErrorMessage,
        harness.container.read(appTextProvider).errorTunnelNoTraffic,
      );
    });

    // In offline mode nothing else notices that the device itself is not
    // online, and "this network may be blocking the protocol" sends the
    // person to try other protocols that cannot help.
    test('says offline, not blocked, when the device is not online', () async {
      final harness = _harness(
        tunnelCarries: (_, {bool slow = false}) async => false,
        online: () async => false,
      );
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await setUpXraySelection(harness);
      harness.repository.requestXrayClientResult = _xrayClientResult();

      await notifier.connect(_deviceId);

      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(state.tunnelEstablished, isFalse);
      expect(
        state.actionErrorMessage,
        harness.container.read(appTextProvider).errorOffline,
      );
    });

    test('off screen, a failed connect is not called offline', () async {
      // Android may hold back a backgrounded app's own requests; an online
      // phone was told it was offline.
      final harness = _harness(
        tunnelCarries: (_, {bool slow = false}) async => false,
        online: () async => false,
        trafficMeaningful: false,
      );
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await setUpXraySelection(harness);
      harness.repository.requestXrayClientResult = _xrayClientResult();

      await notifier.connect(_deviceId);

      expect(
        harness.container.read(devicesControllerProvider).actionErrorMessage,
        harness.container.read(appTextProvider).errorTunnelNoTraffic,
      );
    });

    // Online, the step to the server that failed says more than "may be
    // blocking it": the name, the connection or the certificate.
    for (final (ServerReach, String Function(AppText)) c
        in <(ServerReach, String Function(AppText))>[
          (ServerReach.nameNotFound, (AppText t) => t.errorServerNameNotFound),
          (ServerReach.unreachable, (AppText t) => t.errorServerUnreachable),
          (
            ServerReach.certificateRejected,
            (AppText t) => t.errorServerCertificate,
          ),
          (ServerReach.reachable, (AppText t) => t.errorTunnelNoTraffic),
        ]) {
      test('says why nothing got through: ${c.$1.name}', () async {
        final harness = _harness(
          tunnelCarries: (_, {bool slow = false}) async => false,
          reach: (XrayClientResult _) async => c.$1,
        );
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpXraySelection(harness);
        harness.repository.requestXrayClientResult = _xrayClientResult();

        await notifier.connect(_deviceId);

        expect(
          harness.container.read(devicesControllerProvider).actionErrorMessage,
          c.$2(harness.container.read(appTextProvider)),
        );
      });
    }

    group('Automatic', () {
      Future<DevicesController> setUpAutomatic(
        ({
          ProviderContainer container,
          FakeServerRepository repository,
          InMemoryWireGuardKeyStore keyStore,
          FakeTunnelController tunnel,
          FakeXrayTunnelController xrayTunnel,
          InMemorySelectionStore selections,
          InMemorySplitTunnelStore splitTunnel,
          InMemoryProtectionStore protection,
          InMemoryAdvancedSettingsStore advanced,
        })
        harness,
      ) async {
        harness.repository.servers = <AvailableServer>[_manyXrayServer];
        harness.repository.requestXrayClientResult = _xrayClientResult();
        await harness.container.read(devicesControllerProvider.notifier).load();
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        notifier.selectServer('ams-5');
        return notifier;
      }

      test('is what choosing a server selects', () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        await setUpAutomatic(harness);

        expect(
          harness.container.read(devicesControllerProvider).selectedProfileCode,
          automaticProfileCode,
        );
      });

      // The direct profiles pass a quick check but a browser's traffic over
      // them is cut on Iranian home lines; Automatic leaves them out.
      test('skips the direct, hand-picked-only profiles', () async {
        final harness = _harness(
          tunnelCarries: (_, {bool slow = false}) async => true,
        );
        addTearDown(harness.container.dispose);
        harness.repository.servers = <AvailableServer>[
          AvailableServer(
            code: 'ams-5',
            displayName: 'Amsterdam 5',
            publicHost: 'ams-5.example.test',
            profiles: <AvailableProfile>[
              for (final (String code, String protocol) in <(String, String)>[
                ('shadowsocks-2022', 'shadowsocks'),
                ('vless-enc', 'vless'),
                ('vmess-raw', 'vmess'),
                ('vless-xhttp-tls', 'vless'),
              ])
                AvailableProfile(
                  code: code,
                  displayName: code,
                  protocolId: 'protocol-$protocol',
                  protocolCode: protocol,
                  adBlock: false,
                ),
            ],
          ),
        ];
        harness.repository.requestXrayClientResult = _xrayClientResult();
        await harness.container.read(devicesControllerProvider.notifier).load();
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        notifier.selectServer('ams-5');

        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(harness.xrayTunnel.connectCalls, 1);
        expect(state.activeProfileCode, 'vless-xhttp-tls');
      });

      // A server inside Iran: data moves on every protocol but YouTube never
      // does. Automatic connected none and said the network blocked them.
      test(
        'settles on a protocol that moves data when YouTube never answers',
        () async {
          final harness = _harness(
            tunnelCarries: (_, {bool slow = false}) async => true,
            tunnelMovesData: (_) async => false,
            tunnelMovesBulkData: (_) async => true,
          );
          addTearDown(harness.container.dispose);
          final DevicesController notifier = await setUpAutomatic(harness);

          await notifier.connect(_deviceId);

          final DevicesState state = harness.container.read(
            devicesControllerProvider,
          );
          expect(state.tunnelEstablished, isTrue);
          expect(state.actionErrorMessage, isNull);
          expect(state.selectedProfileCode, automaticProfileCode);
          expect(state.sitesMissing, isTrue);
          await notifier.disconnect(_deviceId);
          expect(
            harness.container.read(devicesControllerProvider).sitesMissing,
            isFalse,
          );
        },
      );

      test('still says none worked when no protocol moves data', () async {
        final harness = _harness(
          tunnelCarries: (_, {bool slow = false}) async => true,
          tunnelMovesData: (_) async => false,
        );
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpAutomatic(harness);

        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.tunnelEstablished, isFalse);
        expect(state.actionErrorMessage, isNotNull);
      });

      // One protocol carrying nothing is no reason to give up: blocked on
      // this network, the next one may not be.
      test('moves to the next protocol when one carries nothing', () async {
        int probes = 0;
        // Three tries per protocol, two requests each: the first fails all.
        final harness = _harness(
          tunnelCarries: (_, {bool slow = false}) async => ++probes > 6,
        );
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpAutomatic(harness);

        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(harness.xrayTunnel.connectCalls, 2);
        expect(state.tunnelEstablished, isTrue);
        expect(state.activeProfileCode, 'vless-b-tls');
        expect(state.actionErrorMessage, isNull);
        // Still Automatic: the next connect chooses again.
        expect(state.selectedProfileCode, automaticProfileCode);
      });

      // A fresh install has no history and nothing measured: Automatic tests
      // first, so it connects the quickest protocol, not the first listed.
      test(
        'on a fresh install connects the protocol the test found quickest',
        () async {
          final harness = _harness(
            tunnelCarries: (_, {bool slow = false}) async => true,
          );
          addTearDown(harness.container.dispose);
          final DevicesController notifier = await setUpAutomatic(harness);
          const List<String> codes = <String>[
            'vless-a-tls',
            'vless-b-tls',
            'vless-c-tls',
            'vless-d-tls',
            'vless-e-tls',
          ];
          harness.repository.requestXrayClientResultFor = (String profile) =>
              XrayClientResult(
                clientId: 'client-$profile',
                uuid: 'a1b2c3d4-0000-0000-0000-000000000000',
                serverAddress: '198.51.100.${codes.indexOf(profile) + 1}',
                port: 443,
                sni: 'ams-5.example.test',
                transport: 'tcp',
                transportSecurity: 'tls',
                adBlock: false,
              );
          harness.xrayTunnel.delayFor = (String config) =>
              config.contains('198.51.100.3') ? 40 : 300;
          // The test before a connect takes round trips only: a download per
          // protocol on every connect used up the account's data allowance.
          int downloads = 0;
          harness.xrayTunnel.downloadFor = (String _) {
            downloads++;
            return 12.5;
          };

          await notifier.connect(_deviceId);
          expect(downloads, 0);

          final DevicesState state = harness.container.read(
            devicesControllerProvider,
          );
          expect(state.tunnelEstablished, isTrue);
          expect(state.activeProfileCode, 'vless-c-tls');
        },
      );

      test('tries an inbound once, not again as its ad-block twin', () async {
        // Four tries: with twins counted apart, two went to one stalled
        // inbound and the one that worked was never reached.
        // The protocol being connected, read from the state: the test
        // before a first connect asks for every credential first, so the
        // last one asked for is no longer the one in use.
        late final ({
          ProviderContainer container,
          FakeServerRepository repository,
          InMemoryWireGuardKeyStore keyStore,
          FakeTunnelController tunnel,
          FakeXrayTunnelController xrayTunnel,
          InMemorySelectionStore selections,
          InMemorySplitTunnelStore splitTunnel,
          InMemoryProtectionStore protection,
          InMemoryAdvancedSettingsStore advanced,
        })
        harness;
        harness = _harness(
          tunnelCarries: (_, {bool slow = false}) async =>
              harness.container
                  .read(devicesControllerProvider)
                  .activeProfileCode ==
              'vless-tcp-tls',
        );
        addTearDown(harness.container.dispose);
        harness.repository.servers = <AvailableServer>[
          AvailableServer(
            code: 'ams-5',
            displayName: 'Amsterdam 5',
            publicHost: 'ams-5.example.test',
            profiles: <AvailableProfile>[
              for (final String code in <String>[
                'vless-xhttp-tls',
                'vless-xhttp-tls-adblock',
                'vless-grpc-tls',
                'vless-grpc-tls-adblock',
                'vless-ws-tls',
                'vless-ws-tls-adblock',
                'vless-tcp-tls',
              ])
                AvailableProfile(
                  code: code,
                  displayName: code,
                  protocolId: 'protocol-vless',
                  protocolCode: 'vless',
                  adBlock: code.endsWith('-adblock'),
                ),
            ],
          ),
        ];
        harness.repository.requestXrayClientResult = _xrayClientResult();

        await harness.container.read(devicesControllerProvider.notifier).load();
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        notifier.selectServer('ams-5');

        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.tunnelEstablished, isTrue);
        expect(state.activeProfileCode, 'vless-tcp-tls');
      });

      test('passes over a protocol that just failed here', () async {
        // Its record says it failed minutes ago; trying it first again would
        // spend twenty seconds on what this network is blocking right now.
        final harness = _harness(
          tunnelCarries: (_, {bool slow = false}) async => true,
        );
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpAutomatic(harness);
        await harness.container
            .read(protocolHistoryStoreProvider)
            .record('ams-5', 'vless-a-tls', ProtocolOutcome.failure);

        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(harness.xrayTunnel.connectCalls, 1);
        expect(state.activeProfileCode, 'vless-b-tls');
      });

      test('records what each protocol did', () async {
        int probes = 0;
        final harness = _harness(
          tunnelCarries: (_, {bool slow = false}) async => ++probes > 6,
        );
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpAutomatic(harness);

        await notifier.connect(_deviceId);

        final Map<String, ProtocolHistory> history = harness.container
            .read(protocolHistoryStoreProvider)
            .forServer('ams-5');
        expect(history['vless-a-tls']?.failures, 1);
        expect(history['vless-b-tls']?.successes, 1);
      });

      test('tries every protocol once, and says which', () async {
        final harness = _harness(
          tunnelCarries: (_, {bool slow = false}) async => false,
        );
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpAutomatic(harness);

        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        // Its ad-block twins are the same inbounds, and get no try.
        final AppText text = harness.container.read(appTextProvider);
        final List<String> names = <String>[
          for (final AvailableProfile p in _manyXrayServer.profiles)
            if (!p.manualOnly && !p.code.endsWith('-adblock')) p.displayName,
        ];
        expect(names.length, greaterThan(4));
        expect(harness.xrayTunnel.connectCalls, names.length);
        expect(state.tunnelEstablished, isFalse);
        expect(state.actionErrorMessage, text.errorNoProtocolWorked);
        for (final String name in names.take(6)) {
          expect(state.automaticReport, contains(name));
        }
        expect(state.automaticReport, isNot(contains('Not tried')));
      });

      test('out of time, it names what it did not reach', () async {
        final harness = _harness(
          tunnelCarries: (_, {bool slow = false}) async => false,
          automaticBudget: Duration.zero,
        );
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpAutomatic(harness);

        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(harness.xrayTunnel.connectCalls, 1);
        expect(state.automaticReport, contains('Not tried'));
      });

      test('stops at once when the device is not online', () async {
        final harness = _harness(
          tunnelCarries: (_, {bool slow = false}) async => false,
          online: () async => false,
        );
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpAutomatic(harness);

        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(harness.xrayTunnel.connectCalls, 1);
        expect(
          state.actionErrorMessage,
          harness.container.read(appTextProvider).errorOffline,
        );
      });

      // No other protocol changes an allowance that is used up.
      test('stops at once when the allowance is used up', () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpAutomatic(harness);
        harness.repository.requestXrayClientError = const NebulaApiException(
          statusCode: 402,
          detail: 'quota',
        );

        await notifier.connect(_deviceId);

        // One for the test before a first connect, which stops at the
        // refusal, and one for the connect: not one for every protocol.
        expect(harness.repository.requestXrayClientCalls, 2);
        expect(
          harness.container.read(devicesControllerProvider).actionErrorMessage,
          harness.container.read(appTextProvider).errorQuotaExhausted,
        );
      });
      // The person said no; asking again for the next protocol, then blaming
      // the network, was what a first install showed.
      test('stops at once when VPN permission is refused', () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpAutomatic(harness);
        harness.xrayTunnel.permissionGranted = false;

        await notifier.connect(_deviceId);

        expect(harness.xrayTunnel.requestPermissionCalls, 1);
        expect(
          harness.container.read(devicesControllerProvider).actionErrorMessage,
          harness.container.read(appTextProvider).vpnPermissionNotGranted,
        );
      });
    });

    test('a link connects with no server at all', () async {
      final harness = _harness(
        freeMode: true,
        servers: LocalServerRepository(
          store: InMemoryFreeLinkStore(<String>[
            'vless://0f1e2d3c-4b5a-4978-8a6b-5c4d3e2f1a0b@188.114.97.6:443'
                '?security=tls&type=ws&sni=relay.example.workers.dev#Relay',
          ]),
        ),
      );
      addTearDown(harness.container.dispose);
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      await notifier.load();
      final AvailableServer relay = harness.container
          .read(devicesControllerProvider)
          .servers
          .single;
      // Chosen without being asked: there is nothing to weigh it against.
      expect(
        harness.container.read(devicesControllerProvider).selectedServerCode,
        relay.code,
      );

      await notifier.connect(freeDeviceId);

      DevicesState state = harness.container.read(devicesControllerProvider);
      expect(state.tunnelEstablished, isTrue);
      expect(state.actionErrorMessage, isNull);
      expect(state.xrayClient!.sni, 'relay.example.workers.dev');
      expect(harness.xrayTunnel.connectCalls, 1);
      // The server this build may also know of was never asked for anything.
      expect(harness.repository.requestXrayClientCalls, 0);

      await notifier.disconnect(freeDeviceId);

      state = harness.container.read(devicesControllerProvider);
      expect(state.tunnelEstablished, isFalse);
      expect(state.isConnected, isFalse);
      expect(state.actionErrorMessage, isNull);
    });

    // A throttled address answers the first request and stalls the rest.
    test('one answer then silence is no tunnel', () async {
      int probes = 0;
      final harness = _harness(
        tunnelCarries: (_, {bool slow = false}) async => ++probes == 1,
      );
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await setUpXraySelection(harness);
      harness.repository.requestXrayClientResult = _xrayClientResult();

      await notifier.connect(_deviceId);

      expect(probes, 2);
      expect(
        harness.container.read(devicesControllerProvider).tunnelEstablished,
        isFalse,
      );
    });

    test('a tunnel that carries nothing is asked for again over the next '
        'route', () async {
      int moves = 0;
      late final FakeServerRepository repository;
      late final FakeXrayTunnelController xray;
      final harness = _harness(
        // The first tunnel carries nothing; the one the third route hands
        // out does. The second hands out the first one again.
        tunnelCarries: (_, {bool slow = false}) async =>
            xray.lastConnectConfig!.contains('cdn.example.test'),
        moveRoute: () {
          if (++moves == 2) {
            repository.requestXrayClientResult = _xrayClientResult(
              address: 'cdn.example.test',
            );
          }
          return moves <= 2;
        },
      );
      repository = harness.repository;
      xray = harness.xrayTunnel;
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await setUpXraySelection(harness);
      harness.repository.requestXrayClientResult = _xrayClientResult();

      await notifier.connect(_deviceId);

      expect(moves, 2);
      // Not a third time: the same credential would carry nothing again.
      expect(harness.xrayTunnel.connectCalls, 2);
      expect(
        harness.container.read(devicesControllerProvider).tunnelEstablished,
        isTrue,
      );
    });

    test('a DNS tunnel that carries nothing is not asked for again over '
        'the next route', () async {
      // Every route hands out the same DNS tunnel: moving only repeated a
      // long try, and the connect sat at Connecting for ten minutes.
      int moves = 0;
      final harness = _harness(
        tunnelCarries: (_, {bool slow = false}) async => false,
        moveRoute: () {
          moves++;
          return true;
        },
        extra: await _dnsTunnelOverrides(),
      );
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await _selectDnsTunnel(harness);

      await notifier.connect(_deviceId);

      expect(moves, 0);
      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(state.tunnelEstablished, isFalse);
      expect(state.isSubmitting, isFalse);
    });

    test('keeps an Xray tunnel whose second try gets through', () async {
      int probes = 0;
      final harness = _harness(
        tunnelCarries: (_, {bool slow = false}) async => ++probes >= 2,
      );
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await setUpXraySelection(harness);
      harness.repository.requestXrayClientResult = _xrayClientResult();

      await notifier.connect(_deviceId);

      // Two at a time: the first pair fails, the second pair answers.
      expect(probes, 4);
      expect(
        harness.container.read(devicesControllerProvider).tunnelEstablished,
        isTrue,
      );
    });

    test('routes a non-vless, non-wireguard protocol (Hysteria2) through the Xray path too', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[_hysteriaOnlyServer];
      await harness.container.read(devicesControllerProvider.notifier).load();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      notifier.selectServer('ams-3');
      notifier.selectProfile('hysteria2');
      harness.repository.requestXrayClientResult = _hysteriaClientResult();

      await notifier.connect(_deviceId);

      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(harness.repository.requestXrayClientCalls, 1);
      expect(harness.repository.lastXrayRequestedProfileCode, 'hysteria2');
      expect(state.activeProtocolCode, 'hysteria2');
      expect(state.activeProfileCode, 'hysteria2');
      expect(state.tunnelEstablished, isTrue);
      expect(harness.tunnel.connectCalls, 0);
    });

    test(
      'records the client but not a tunnel when VPN permission is denied',
      () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpXraySelection(harness);
        harness.repository.requestXrayClientResult = _xrayClientResult();
        harness.xrayTunnel.permissionGranted = false;

        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.isConnected, isTrue);
        expect(state.tunnelEstablished, isFalse);
        expect(state.actionErrorMessage, 'VPN permission was not granted.');
        expect(harness.xrayTunnel.connectCalls, 0);
      },
    );

    test('records the client but not a tunnel when the platform tunnel fails to start', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await setUpXraySelection(harness);
      harness.repository.requestXrayClientResult = _xrayClientResult();
      harness.xrayTunnel.connectError = StateError('v2ray start failed');

      await notifier.connect(_deviceId);

      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(state.isConnected, isTrue);
      expect(state.tunnelEstablished, isFalse);
      expect(state.actionErrorMessage, isNotNull);
    });

    test(
      'a failed request surfaces an error and leaves the client unset',
      () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        final DevicesController notifier = await setUpXraySelection(harness);
        harness.repository.requestXrayClientError = const NebulaApiException(
          statusCode: 409,
          detail: 'Device already has an Xray client',
        );

        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.isConnected, isFalse);
        expect(state.actionErrorMessage, 'Device already has an Xray client');
      },
    );
  });

  group('DevicesController.disconnect', () {
    test(
      'tears the tunnel down and keeps the peer for the next connect',
      () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
        await harness.container.read(devicesControllerProvider.notifier).load();
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        notifier.selectServer('ams-1');
        notifier.selectProfile('wg-default');
        harness.repository.requestPeerResult = _peerResult();
        await notifier.connect(_deviceId);

        await notifier.disconnect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.isConnected, isFalse);
        expect(state.tunnelEstablished, isFalse);
        expect(harness.repository.revokePeerCalls, 0);
        expect(harness.tunnel.disconnectCalls, 1);
        expect(harness.xrayTunnel.disconnectCalls, 0);

        // The next connect starts from the saved peer, without asking.
        await notifier.connect(_deviceId);
        expect(
          harness.container.read(devicesControllerProvider).isConnected,
          isTrue,
        );
        expect(harness.repository.requestPeerCalls, 1);
      },
    );

    test(
      'a saved peer that does not answer is asked for again, once',
      () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
        await harness.container.read(devicesControllerProvider.notifier).load();
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        notifier.selectServer('ams-1');
        notifier.selectProfile('wg-default');
        harness.repository.requestPeerResult = _peerResult();
        await notifier.connect(_deviceId);
        await notifier.disconnect(_deviceId);

        harness.tunnel.handshake = false;
        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.isConnected, isFalse);
        expect(state.actionErrorMessage, contains('blocking'));
        // Saved, then fresh, then given up: the fresh one is undone.
        expect(harness.repository.requestPeerCalls, 2);
        expect(harness.repository.revokePeerCalls, 1);

        // And neither is started from next time.
        harness.tunnel.handshake = true;
        await notifier.connect(_deviceId);
        expect(harness.repository.requestPeerCalls, 3);
      },
    );

    test(
      'skips tearing down the tunnel if none was ever established',
      () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
        await harness.container.read(devicesControllerProvider.notifier).load();
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        notifier.selectServer('ams-1');
        notifier.selectProfile('wg-default');
        harness.repository.requestPeerResult = _peerResult();
        harness.tunnel.permissionGranted = false;
        await notifier.connect(_deviceId);

        await notifier.disconnect(_deviceId);

        expect(harness.tunnel.disconnectCalls, 0);
        expect(harness.repository.revokePeerCalls, 0);
      },
    );

    test('does nothing when there is no connected server', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );

      await notifier.disconnect(_deviceId);
      expect(harness.repository.revokePeerCalls, 0);
    });

    test('a connect uses the list of local sites and has it updated', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[_xrayOnlyServer];
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      await notifier.load();
      notifier.selectServer('ams-2');
      notifier.selectProfile('vless-xhttp-tls');
      harness.repository.requestXrayClientResult = _xrayClientResult();
      await notifier.connect(_deviceId);

      final _LocalSites sites =
          harness.container.read(localSitesProvider.notifier) as _LocalSites;
      expect((sites.used, sites.asked), (1, 1));
    });

    test('tears down the Xray tunnel and keeps the credential', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[_xrayOnlyServer];
      await harness.container.read(devicesControllerProvider.notifier).load();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      notifier.selectServer('ams-2');
      notifier.selectProfile('vless-xhttp-tls');
      harness.repository.requestXrayClientResult = _xrayClientResult();
      await notifier.connect(_deviceId);

      await notifier.disconnect(_deviceId);

      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(state.isConnected, isFalse);
      expect(state.tunnelEstablished, isFalse);
      expect(harness.repository.revokeXrayClientCalls, 0);
      expect(harness.xrayTunnel.disconnectCalls, 1);
      expect(harness.tunnel.disconnectCalls, 0);
      expect(harness.repository.revokePeerCalls, 0);
    });
  });
}

/// Remembering the last choice across launches.
///
/// A remembered choice is a hint, not an instruction: what an account can
/// reach changes between launches, and restoring something withdrawn would
/// fail at connect time with nothing on screen explaining why.
void _selectionMemoryTests() {
  test('the last choice is put back on the next launch', () async {
    final InMemorySelectionStore remembered = InMemorySelectionStore();
    final first = _harness(selections: remembered);
    addTearDown(first.container.dispose);
    first.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
    final DevicesController opening = first.container.read(
      devicesControllerProvider.notifier,
    );
    await opening.load();
    opening.selectServer('ams-1');
    opening.selectProfile('wg-default');

    // A second launch, sharing only what was written to storage.
    final second = _harness(selections: remembered);
    addTearDown(second.container.dispose);
    second.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
    await second.container.read(devicesControllerProvider.notifier).load();

    final DevicesState state = second.container.read(devicesControllerProvider);
    expect(state.selectedServerCode, 'ams-1');
    expect(state.selectedProfileCode, 'wg-default');
  });

  test(
    'a link chosen before links were grouped is found in its group',
    () async {
      // Free mode used to list a server per link, so the saved server is a
      // link's own code. After the update the link is a choice in a group;
      // nobody should have to pick it again.
      final InMemorySelectionStore remembered = InMemorySelectionStore()
        ..writeServerCode('free-0000abcd')
        ..writeProfileCode('vless-ws-tls');
      final harness = _harness(selections: remembered);
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[
        const AvailableServer(
          code: 'free-sub-12345678',
          displayName: 'relay.example.org',
          publicHost: '',
          profiles: <AvailableProfile>[
            AvailableProfile(
              code: 'free-0000abcd',
              displayName: 'WS-CF-auto',
              protocolId: 'free-0000abcd',
              protocolCode: 'vless',
              adBlock: false,
            ),
          ],
        ),
      ];

      await harness.container.read(devicesControllerProvider.notifier).load();

      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(state.selectedServerCode, 'free-sub-12345678');
      expect(state.selectedProfileCode, 'free-0000abcd');
      expect(state.profileLabel('free-0000abcd'), 'WS-CF-auto');
    },
  );

  test('a link chosen in a subscription under its old code is found', () async {
    // 0.1.24 named a subscription's group after its host; the code now comes
    // from its address. The link chosen in it leads back to the group.
    final InMemorySelectionStore remembered = InMemorySelectionStore()
      ..writeServerCode('free-sub-0ld0c0de')
      ..writeProfileCode('free-0000abcd');
    final harness = _harness(selections: remembered);
    addTearDown(harness.container.dispose);
    harness.repository.servers = <AvailableServer>[
      const AvailableServer(
        code: 'free-sub-12345678',
        displayName: 'WhiteDNS',
        publicHost: '',
        profiles: <AvailableProfile>[
          AvailableProfile(
            code: 'free-0000abcd',
            displayName: 'US552',
            protocolId: 'free-0000abcd',
            protocolCode: 'vless',
            adBlock: false,
          ),
        ],
      ),
    ];

    await harness.container.read(devicesControllerProvider.notifier).load();

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(state.selectedServerCode, 'free-sub-12345678');
    expect(state.selectedProfileCode, 'free-0000abcd');
  });

  test('a server the account can no longer reach is not restored', () async {
    final InMemorySelectionStore remembered = InMemorySelectionStore()
      ..writeServerCode('ams-9')
      ..writeProfileCode('wg-default');
    final harness = _harness(selections: remembered);
    addTearDown(harness.container.dispose);
    harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];

    await harness.container.read(devicesControllerProvider.notifier).load();

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    // Not the withdrawn one; the one server left is chosen instead, so the
    // person is not asked to pick between one option.
    expect(state.selectedServerCode, 'ams-1');
    expect(state.selectedProfileCode, automaticProfileCode);
  });

  test(
    'a profile the server no longer offers leaves the server chosen',
    () async {
      // Half a remembered choice is still worth restoring: the server is still
      // reachable, and only the protocol has to be picked again.
      final InMemorySelectionStore remembered = InMemorySelectionStore()
        ..writeServerCode('ams-1')
        ..writeProfileCode('vless-retired-tls');
      final harness = _harness(selections: remembered);
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];

      await harness.container.read(devicesControllerProvider.notifier).load();

      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(state.selectedServerCode, 'ams-1');
      expect(state.selectedProfileCode, automaticProfileCode);
    },
  );

  test(
    'changing server forgets the profile that belonged to the old one',
    () async {
      final InMemorySelectionStore remembered = InMemorySelectionStore();
      final harness = _harness(selections: remembered);
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[
        _wireGuardOnlyServer,
        _xrayOnlyServer,
      ];
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      await notifier.load();

      notifier.selectServer('ams-1');
      notifier.selectProfile('wg-default');
      notifier.selectServer('ams-2');

      expect(remembered.readServerCode(), 'ams-2');
      expect(remembered.readProfileCode(), automaticProfileCode);
    },
  );

  test(
    'a choice made this run is not overwritten by the remembered one',
    () async {
      final InMemorySelectionStore remembered = InMemorySelectionStore()
        ..writeServerCode('ams-2');
      final harness = _harness(selections: remembered);
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[
        _wireGuardOnlyServer,
        _xrayOnlyServer,
      ];
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );

      notifier.selectServer('ams-1');
      await notifier.load();

      expect(
        harness.container.read(devicesControllerProvider).selectedServerCode,
        'ams-1',
      );
    },
  );

  group('DevicesController.connect (split tunnelling)', () {
    test('the chosen apps reach the WireGuard tunnel', () async {
      // The whole feature is only real at this boundary. A selection the
      // picker stores but never hands to the backend leaves somebody
      // believing an app is outside the tunnel while its traffic is not.
      final harness = _harness();
      addTearDown(harness.container.dispose);
      await harness.splitTunnel.writeExcludedPackages(<String>{
        'com.bank.app',
        'com.maps.app',
      });
      harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
      await harness.container.read(devicesControllerProvider.notifier).load();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      notifier.selectServer('ams-1');
      notifier.selectProfile('wg-default');
      harness.repository.requestPeerResult = _peerResult();

      await notifier.connect(_deviceId);

      expect(harness.tunnel.lastExcludedPackages, <String>[
        'com.bank.app',
        'com.maps.app',
      ]);
    });

    test('the chosen apps reach the Xray tunnel', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      await harness.splitTunnel.writeExcludedPackages(<String>{'com.bank.app'});
      harness.repository.servers = <AvailableServer>[_xrayOnlyServer];
      await harness.container.read(devicesControllerProvider.notifier).load();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      notifier.selectServer('ams-2');
      notifier.selectProfile('vless-xhttp-tls');
      harness.repository.requestXrayClientResult = _xrayClientResult();

      await notifier.connect(_deviceId);

      expect(harness.xrayTunnel.lastExcludedPackages, <String>['com.bank.app']);
    });

    test('with the kill switch on, a change that needs a reconnect waits for '
        'the person', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[_xrayOnlyServer];
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      await notifier.load();
      notifier.selectServer('ams-2');
      notifier.selectProfile('vless-xhttp-tls');
      harness.repository.requestXrayClientResult = _xrayClientResult();
      await notifier.connect(_deviceId);
      await _killSwitchOnAComputer(harness.container);
      DevicesState state() => harness.container.read(devicesControllerProvider);
      // Itself such a change: the running connection has no block yet.
      expect(state().settingsWait, isTrue);
      // A new session, also where the engine takes new rules as it runs: that
      // left the kill switch on with nothing blocked.
      harness.xrayTunnel.swaps = true;
      await notifier.reconnectForSettings();
      harness.xrayTunnel.swaps = false;
      expect(state().settingsWait, isFalse);
      expect(harness.xrayTunnel.connectCalls, 2);

      await harness.container
          .read(advancedSettingsControllerProvider.notifier)
          .setRoutingMode(RoutingMode.sanctionedOnly);
      for (int i = 0; i < 40 && !state().settingsWait; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(state().settingsWait, isTrue);
      expect(state().tunnelEstablished, isTrue);
      expect(harness.xrayTunnel.connectCalls, 2);

      await notifier.reconnectForSettings();
      expect(harness.xrayTunnel.connectCalls, 3);
      expect(harness.xrayTunnel.lastConnectConfig, contains('openai.com'));
      expect(state().settingsWait, isFalse);
      expect(state().tunnelEstablished, isTrue);
    });

    test('a routing change while connected reconnects to apply it', () async {
      // Changing "sanctioned services only" used to wait for the next
      // connection, which looked like the switch doing nothing.
      final harness = _harness();
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[_xrayOnlyServer];
      await harness.container.read(devicesControllerProvider.notifier).load();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      notifier.selectServer('ams-2');
      notifier.selectProfile('vless-xhttp-tls');
      harness.repository.requestXrayClientResult = _xrayClientResult();
      await notifier.connect(_deviceId);
      final AdvancedSettingsController settings = harness.container.read(
        advancedSettingsControllerProvider.notifier,
      );

      // Not routing: the running connection is left alone.
      await settings.setMuxEnabled(enabled: true);
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(harness.xrayTunnel.connectCalls, 1);

      await settings.setRoutingMode(RoutingMode.sanctionedOnly);
      for (int i = 0; i < 40 && harness.xrayTunnel.connectCalls < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }

      expect(harness.xrayTunnel.connectCalls, 2);
      expect(harness.xrayTunnel.lastConnectConfig, contains('openai.com'));
      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(state.isConnected, isTrue);
      expect(state.sanctionsOnly, isTrue);
    });

    test('a rule is applied without ending the connection where the engine '
        'can be swapped, and with a new one where it cannot', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      harness.xrayTunnel.swaps = true;
      harness.repository.servers = <AvailableServer>[_xrayOnlyServer];
      await harness.container.read(devicesControllerProvider.notifier).load();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      notifier.selectServer('ams-2');
      notifier.selectProfile('vless-xhttp-tls');
      harness.repository.requestXrayClientResult = _xrayClientResult();
      await notifier.connect(_deviceId);
      final AdvancedSettingsController settings = harness.container.read(
        advancedSettingsControllerProvider.notifier,
      );

      await settings.setRoutingMode(RoutingMode.sanctionedOnly);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(harness.xrayTunnel.swapCalls, 1);
      expect(harness.xrayTunnel.disconnectCalls, 0);
      expect(harness.xrayTunnel.connectCalls, 1);
      expect(harness.xrayTunnel.lastConnectConfig, contains('openai.com'));
      expect(
        harness.container.read(devicesControllerProvider).sanctionsOnly,
        isTrue,
      );

      // It dials another address: a new connection, never a swap.
      await settings.setPreferIpv6(enabled: true);
      for (int i = 0; i < 40 && harness.xrayTunnel.connectCalls < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(harness.xrayTunnel.swapCalls, 1);
      expect(harness.xrayTunnel.connectCalls, 2);
    });

    test('five rules in a row do not restart the VPN five times', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[_xrayOnlyServer];
      await harness.container.read(devicesControllerProvider.notifier).load();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      notifier.selectServer('ams-2');
      notifier.selectProfile('vless-xhttp-tls');
      harness.repository.requestXrayClientResult = _xrayClientResult();
      await notifier.connect(_deviceId);
      final AdvancedSettingsController settings = harness.container.read(
        advancedSettingsControllerProvider.notifier,
      );

      for (int i = 1; i <= 5; i++) {
        await settings.addBypassDomain(
          'site$i.example',
          action: RuleAction.block,
        );
      }
      await Future<void>.delayed(const Duration(seconds: 4));

      // The one under way at the first change, and one for all the others.
      expect(harness.xrayTunnel.connectCalls, lessThanOrEqualTo(3));
      expect(harness.xrayTunnel.lastConnectConfig, contains('site5.example'));
      expect(
        harness.container.read(devicesControllerProvider).isConnected,
        isTrue,
      );
    });

    test(
      '"Allow local network" while connected reconnects to apply it',
      () async {
        // It lives with the protection settings, which nothing listened to:
        // switched while connected, it did nothing until the next connect.
        final harness = _harness();
        addTearDown(harness.container.dispose);
        harness.repository.servers = <AvailableServer>[_xrayOnlyServer];
        await harness.container.read(devicesControllerProvider.notifier).load();
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        notifier.selectServer('ams-2');
        notifier.selectProfile('vless-xhttp-tls');
        harness.repository.requestXrayClientResult = _xrayClientResult();
        await notifier.connect(_deviceId);

        await harness.container
            .read(protectionControllerProvider.notifier)
            .setBypassLocalNetwork(enabled: true);
        for (int i = 0; i < 40 && harness.xrayTunnel.connectCalls < 2; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }

        expect(harness.xrayTunnel.connectCalls, 2);
        expect(harness.xrayTunnel.lastRoutes, isNot(contains('0.0.0.0/0')));
        expect(
          harness.container.read(devicesControllerProvider).isConnected,
          isTrue,
        );
      },
    );

    test('picking another protocol while connected disconnects and waits '
        'for Connect', () async {
      // A pick used to reconnect at once; the person now picks, goes back
      // to the Connect page and taps Connect.
      final harness = _harness();
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[_manyXrayServer];
      await harness.container.read(devicesControllerProvider.notifier).load();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      notifier.choose('ams-5', 'vless-a-tls');
      harness.repository.requestXrayClientResult = _xrayClientResult();
      await notifier.connect(_deviceId);
      expect(harness.xrayTunnel.connectCalls, 1);

      // The same choice again changes nothing.
      notifier.choose('ams-5', 'vless-a-tls');
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(
        harness.container.read(devicesControllerProvider).isConnected,
        isTrue,
      );

      notifier.choose('ams-5', 'vless-c-tls');
      for (int i = 0; i < 40; i++) {
        if (!harness.container.read(devicesControllerProvider).isConnected) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));

      DevicesState state = harness.container.read(devicesControllerProvider);
      expect(state.isConnected, isFalse);
      expect(state.isSubmitting, isFalse);
      expect(harness.xrayTunnel.connectCalls, 1);
      expect(state.selectedProfileCode, 'vless-c-tls');

      await notifier.connect(_deviceId);
      state = harness.container.read(devicesControllerProvider);
      expect(state.isConnected, isTrue);
      expect(state.activeProfileCode, 'vless-c-tls');
    });

    test(
      'picking another protocol while connecting stops the connect',
      () async {
        // The connect under way went on with the old protocol, and
        // "Protected" came up over the one just moved away from.
        final harness = _harness();
        addTearDown(harness.container.dispose);
        harness.repository.servers = <AvailableServer>[_manyXrayServer];
        await harness.container.read(devicesControllerProvider.notifier).load();
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        notifier.choose('ams-5', 'vless-a-tls');
        harness.repository.requestXrayClientResult = _xrayClientResult();
        final Completer<void> answer = Completer<void>();
        harness.repository.requestXrayClientGate = answer;

        final Future<void> connecting = notifier.connect(_deviceId);
        for (
          int i = 0;
          i < 40 && harness.repository.requestXrayClientCalls < 1;
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(
          harness.container.read(devicesControllerProvider).isSubmitting,
          isTrue,
        );

        notifier.choose('ams-5', 'vless-c-tls');
        expect(
          harness.container.read(devicesControllerProvider).isSubmitting,
          isFalse,
        );
        answer.complete();
        await connecting;
        await Future<void>.delayed(const Duration(milliseconds: 500));

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.isConnected, isFalse);
        expect(state.tunnelEstablished, isFalse);
        expect(harness.xrayTunnel.connectCalls, 0);
        expect(state.selectedProfileCode, 'vless-c-tls');
      },
    );

    test('picking a protocol while disconnected does not connect', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[_manyXrayServer];
      await harness.container.read(devicesControllerProvider.notifier).load();
      harness.container
          .read(devicesControllerProvider.notifier)
          .choose('ams-5', 'vless-b-tls');
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(harness.xrayTunnel.connectCalls, 0);
      expect(
        harness.container.read(devicesControllerProvider).selectedProfileCode,
        'vless-b-tls',
      );
    });

    test('records whether the connection goes through WARP', () async {
      // The Connect screen's "through WARP": from the config the tunnel
      // was built with, and nothing at all with the setting off.
      for (final bool on in <bool>[true, false]) {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        harness.repository.servers = <AvailableServer>[_xrayOnlyServer];
        await harness.container
            .read(advancedSettingsControllerProvider.notifier)
            .setWarp(WarpSettings(throughWarp: on));
        await harness.container.read(devicesControllerProvider.notifier).load();
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        notifier.selectServer('ams-2');
        notifier.selectProfile('vless-xhttp-tls');
        harness.repository.requestXrayClientResult = _xrayClientResult();
        await notifier.connect(_deviceId);

        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.isConnected, isTrue, reason: 'on: $on');
        expect(state.throughWarp, on ? isTrue : isNull, reason: 'on: $on');
      }
    });

    test('nothing excluded hands the backend an empty list', () async {
      // Not null and not a placeholder: the default has to mean "everything
      // goes through the tunnel", which is what an empty list says.
      final harness = _harness();
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
      await harness.container.read(devicesControllerProvider.notifier).load();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      notifier.selectServer('ams-1');
      notifier.selectProfile('wg-default');
      harness.repository.requestPeerResult = _peerResult();

      await notifier.connect(_deviceId);

      expect(harness.tunnel.lastExcludedPackages, isEmpty);
    });
  });

  group('DevicesController.connect (local network)', () {
    test('the default claims everything', () async {
      // Off by default. The private ranges are almost always a machine in the
      // same room, but "almost always" is not the default to pick for
      // somebody whose threat model is their network operator.
      final harness = _harness();
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[_xrayOnlyServer];
      await harness.container.read(devicesControllerProvider.notifier).load();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      notifier.selectServer('ams-2');
      notifier.selectProfile('vless-xhttp-tls');
      harness.repository.requestXrayClientResult = _xrayClientResult();

      await notifier.connect(_deviceId);

      expect(harness.xrayTunnel.lastRoutes, <String>['0.0.0.0/0', '::/0']);
    });

    test(
      'turning it on stops the Xray tunnel claiming the private ranges',
      () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        await harness.protection.write(
          ProtectionPreferences.defaults.copyWith(bypassLocalNetwork: true),
        );
        harness.repository.servers = <AvailableServer>[_xrayOnlyServer];
        await harness.container.read(devicesControllerProvider.notifier).load();
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        notifier.selectServer('ams-2');
        notifier.selectProfile('vless-xhttp-tls');
        harness.repository.requestXrayClientResult = _xrayClientResult();

        await notifier.connect(_deviceId);

        final List<String> routes = harness.xrayTunnel.lastRoutes!;
        expect(routes, isNot(contains('0.0.0.0/0')));
        expect(routes, isNot(contains('192.168.0.0/16')));
        // Still claimed, so IPv6 cannot leak around the tunnel.
        expect(routes, contains('::/0'));
        // And the public internet is still taken.
        expect(routes, contains('8.0.0.0/7'));
      },
    );

    test('turning it on narrows the WireGuard AllowedIPs', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      await harness.protection.write(
        ProtectionPreferences.defaults.copyWith(bypassLocalNetwork: true),
      );
      harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
      await harness.container.read(devicesControllerProvider.notifier).load();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      notifier.selectServer('ams-1');
      notifier.selectProfile('wg-default');
      harness.repository.requestPeerResult = _peerResult();

      await notifier.connect(_deviceId);

      final String config = harness.tunnel.lastConnectConfig!;
      expect(config, isNot(contains('AllowedIPs = 0.0.0.0/0')));
      // Starts at 1.0.0.0/8 because 0.0.0.0/8 is excluded too.
      expect(config, contains('AllowedIPs = 1.0.0.0/8,'));
      expect(config, contains('8.0.0.0/7'));
      expect(config, isNot(contains('192.168.0.0/16')));
      // The server also asked for ::/0, and that entry is passed through
      // untouched -- narrowing is an IPv4 operation here.
      expect(config, contains('::/0'));
    });

    test(
      'the kill switch setting reaches the tunnel, off by default',
      () async {
        final harness = _harness();
        addTearDown(harness.container.dispose);
        harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
        await harness.container.read(devicesControllerProvider.notifier).load();
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        notifier.selectServer('ams-1');
        notifier.selectProfile('wg-default');
        harness.repository.requestPeerResult = _peerResult();

        await notifier.connect(_deviceId);
        expect(harness.tunnel.lastKillSwitch, isFalse);
        await notifier.disconnect(_deviceId);

        await harness.container
            .read(protectionControllerProvider.notifier)
            .setBlockWhenVpnDrops(enabled: true);
        await notifier.connect(_deviceId);
        expect(harness.tunnel.lastKillSwitch, isTrue);
      },
    );
  });
}

/// "Connect on launch": the switch was saved and shown for a long time
/// before anything read it.
void _connectOnLaunchTests() {
  /// A server and profile chosen on an earlier run.
  InMemorySelectionStore rememberedWireGuard() => InMemorySelectionStore()
    ..writeServerCode('ams-1')
    ..writeProfileCode('wg-default');

  /// The server list arriving on launch, before anything else happens.
  Future<DevicesController> loaded(
    ProviderContainer container,
    FakeServerRepository repository,
  ) async {
    repository.servers = <AvailableServer>[_wireGuardOnlyServer];
    repository.requestPeerResult = _peerResult();
    final DevicesController notifier = container.read(
      devicesControllerProvider.notifier,
    );
    await notifier.load();
    return notifier;
  }

  test('connects to the last used server', () async {
    final harness = _harness(selections: rememberedWireGuard());
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await loaded(
      harness.container,
      harness.repository,
    );

    await notifier.connectOnLaunchIfWanted(_deviceId);

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(state.tunnelEstablished, isTrue);
    expect(state.connectedServerCode, 'ams-1');
    expect(harness.tunnel.connectCalls, 1);
  });

  test('a protocol that failed last time is not tried again unasked', () async {
    // A dead server held every launch at Connecting for over a minute.
    final harness = _harness(selections: rememberedWireGuard());
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await loaded(
      harness.container,
      harness.repository,
    );
    await harness.container
        .read(protocolHistoryStoreProvider)
        .record('ams-1', 'wg-default', ProtocolOutcome.failure);

    await notifier.connectOnLaunchIfWanted(_deviceId);

    expect(harness.tunnel.connectCalls, 0);
  });

  test('a relay chosen for the person is not connected to unasked', () async {
    // Entering the free mode picks the first relay so the screen does not
    // say "Choose"; that is not somebody choosing to connect.
    final harness = _harness(
      freeMode: true,
      servers: LocalServerRepository(
        store: InMemoryFreeLinkStore(<String>[
          'vless://0f1e2d3c-4b5a-4978-8a6b-5c4d3e2f1a0b@188.114.97.6:443'
              '?security=tls&type=ws&sni=relay.example.workers.dev#Relay',
        ]),
      ),
    );
    addTearDown(harness.container.dispose);
    final DevicesController notifier = harness.container.read(
      devicesControllerProvider.notifier,
    );
    await notifier.load();

    await notifier.connectOnLaunchIfWanted(freeDeviceId);

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(state.selectedServerCode, isNotNull);
    expect(state.tunnelEstablished, isFalse);
    expect(harness.xrayTunnel.connectCalls, 0);
  });

  test('does nothing when the setting is off', () async {
    final harness = _harness(selections: rememberedWireGuard());
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await loaded(
      harness.container,
      harness.repository,
    );
    // Through the controller, as the Settings switch does.
    await harness.container
        .read(protectionControllerProvider.notifier)
        .setConnectOnLaunch(enabled: false);

    await notifier.connectOnLaunchIfWanted(_deviceId);

    expect(harness.repository.requestPeerCalls, 0);
    expect(harness.tunnel.connectCalls, 0);
  });

  test('a first launch connects to nothing nobody chose', () async {
    final harness = _harness();
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await loaded(
      harness.container,
      harness.repository,
    );

    await notifier.connectOnLaunchIfWanted(_deviceId);

    expect(harness.repository.requestPeerCalls, 0);
    expect(harness.tunnel.connectCalls, 0);
  });

  test('leaves a VPN that is already up alone', () async {
    // The tunnel can outlive the app. Connecting again would tear down a
    // working connection just because the app was opened.
    final harness = _harness(selections: rememberedWireGuard());
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await loaded(
      harness.container,
      harness.repository,
    );
    harness.tunnel.vpnOwner = VpnOwner.own;

    await notifier.connectOnLaunchIfWanted(_deviceId);

    expect(harness.repository.requestPeerCalls, 0);
    expect(harness.tunnel.connectCalls, 0);
  });

  test('never raises the consent dialog on its own', () async {
    // Setting up another VPN app takes consent away from this one. Asking
    // again the moment the app opens would be a system dialog out of nowhere.
    final harness = _harness(selections: rememberedWireGuard());
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await loaded(
      harness.container,
      harness.repository,
    );
    harness.tunnel.permissionHeld = false;

    await notifier.connectOnLaunchIfWanted(_deviceId);

    expect(harness.tunnel.requestPermissionCalls, 0);
    expect(harness.repository.requestPeerCalls, 0);
  });

  test('does nothing when the server list did not load', () async {
    final harness = _harness(selections: rememberedWireGuard());
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await loaded(
      harness.container,
      harness.repository,
    );
    harness.repository.listError = const NebulaApiException(
      statusCode: 503,
      detail: 'Service unavailable',
    );
    await notifier.load();

    await notifier.connectOnLaunchIfWanted(_deviceId);

    expect(harness.tunnel.connectCalls, 0);
  });

  test('does nothing without a device', () async {
    final harness = _harness(selections: rememberedWireGuard());
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await loaded(
      harness.container,
      harness.repository,
    );

    await notifier.connectOnLaunchIfWanted(null);

    expect(harness.repository.requestPeerCalls, 0);
  });

  test('happens once, not every time the screen comes back', () async {
    // Disconnecting and then returning to the tab is not a launch. Connecting
    // again would undo what somebody just did.
    final harness = _harness(selections: rememberedWireGuard());
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await loaded(
      harness.container,
      harness.repository,
    );
    await notifier.connectOnLaunchIfWanted(_deviceId);
    await notifier.disconnect(_deviceId);

    await notifier.load();
    await notifier.connectOnLaunchIfWanted(_deviceId);

    expect(harness.tunnel.connectCalls, 1);
    expect(
      harness.container.read(devicesControllerProvider).tunnelEstablished,
      isFalse,
    );
  });
}

/// "Protected" is only ever shown over a tunnel Android actually lists.
///
/// Reopening the app while a tunnel was still up and pressing Connect used
/// to leave the screen saying Protected, with no VPN at all.
void _tunnelHonestyTests() {
  const Duration interval = Duration(milliseconds: 5);

  Future<DevicesController> connectedWireGuard(
    ProviderContainer container,
    FakeServerRepository repository,
  ) async {
    repository.servers = <AvailableServer>[_wireGuardOnlyServer];
    repository.requestPeerResult = _peerResult();
    final DevicesController notifier = container.read(
      devicesControllerProvider.notifier,
    );
    await notifier.load();
    notifier.selectServer('ams-1');
    notifier.selectProfile('wg-default');
    await notifier.connect(_deviceId);
    return notifier;
  }

  Future<DevicesController> xraySelected(
    ProviderContainer container,
    FakeServerRepository repository,
  ) async {
    repository.servers = <AvailableServer>[_xrayOnlyServer];
    repository.requestXrayClientResult = _xrayClientResult();
    final DevicesController notifier = container.read(
      devicesControllerProvider.notifier,
    );
    await notifier.load();
    notifier.selectServer('ams-2');
    notifier.selectProfile('vless-xhttp-tls');
    return notifier;
  }

  test('a tunnel that goes away takes Protected with it', () async {
    final harness = _harness(watchInterval: interval);
    addTearDown(harness.container.dispose);
    await connectedWireGuard(harness.container, harness.repository);
    expect(
      harness.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );

    // Torn down underneath the app, as the plugin's late shutdown did.
    harness.tunnel.vpnOwner = VpnOwner.none;
    await _untilOff(harness.container, interval);

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(state.tunnelEstablished, isFalse);
    expect(state.tunnelEstablishedAt, isNull);
    // Over, not failing: shown as Off, the peer kept for the next connect.
    expect(state.isConnected, isFalse);
    expect(harness.repository.revokePeerCalls, 0);
  });

  test('on a computer, an adapter that reads down while its engine runs stays '
      'Protected', () async {
    // After sleep the adapter read down for a moment while Hysteria2 ran
    // on: the screen said Off over a working VPN it no longer knew of.
    final harness = _harness(watchInterval: interval);
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await xraySelected(
      harness.container,
      harness.repository,
    );
    harness.tunnel.vpnOwner = VpnOwner.own;
    await notifier.connect(_deviceId);
    final int stops = harness.xrayTunnel.disconnectCalls;
    harness.xrayTunnel.engineAlive = true;

    harness.tunnel.vpnOwner = VpnOwner.none;
    await Future<void>.delayed(interval * 10);

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(state.tunnelEstablished, isTrue);
    expect(harness.xrayTunnel.disconnectCalls, stops);
  }, skip: Platform.isAndroid);

  test(
    "on a computer, a tunnel gone for good is Off with nothing of it left up",
    () async {
      final harness = _harness(watchInterval: interval);
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await xraySelected(
        harness.container,
        harness.repository,
      );
      harness.tunnel.vpnOwner = VpnOwner.own;
      await notifier.connect(_deviceId);
      final int stops = harness.xrayTunnel.disconnectCalls;

      // The engine unknown (a tunnel adopted from an earlier run): the
      // adapter's reading stands.
      harness.tunnel.vpnOwner = VpnOwner.none;
      await _untilOff(harness.container, interval);

      expect(
        harness.container.read(devicesControllerProvider).tunnelEstablished,
        isFalse,
      );
      expect(harness.xrayTunnel.disconnectCalls, greaterThan(stops));
    },
    skip: Platform.isAndroid,
  );

  test("another VPN app taking over turns Nebula off completely", () async {
    final harness = _harness(watchInterval: interval);
    addTearDown(harness.container.dispose);
    await connectedWireGuard(harness.container, harness.repository);

    // v2rayNG connecting: Android revokes this tunnel and the VPN that is up
    // is now another app's.
    harness.tunnel.vpnOwner = VpnOwner.other;
    await _untilOff(harness.container, interval);

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(state.isConnected, isFalse);
    expect(state.tunnelEstablished, isFalse);
    expect(harness.repository.revokePeerCalls, 0);
    // Nothing of this app's is left to stop: Android already stopped it.
    expect(harness.tunnel.disconnectCalls, 0);
  });

  test('offline, it is still Off', () async {
    final harness = _harness(watchInterval: interval);
    addTearDown(harness.container.dispose);
    await connectedWireGuard(harness.container, harness.repository);
    harness.repository.revokePeerError = const NebulaConnectivityException(
      'offline',
    );

    harness.tunnel.vpnOwner = VpnOwner.other;
    await _untilOff(harness.container, interval);

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(state.isConnected, isFalse);
    expect(state.actionErrorMessage, isNull);
  });

  test('a tunnel that stays up stays Protected', () async {
    final harness = _harness(watchInterval: interval);
    addTearDown(harness.container.dispose);
    await connectedWireGuard(harness.container, harness.repository);

    await Future<void>.delayed(interval * 10);

    expect(harness.tunnel.activeVpnCalls, greaterThan(1));
    expect(
      harness.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );
  });

  test('a platform that cannot tell is never called disconnected', () async {
    final harness = _harness(watchInterval: interval);
    addTearDown(harness.container.dispose);
    await connectedWireGuard(harness.container, harness.repository);
    harness.tunnel.vpnOwner = null;

    await Future<void>.delayed(interval * 10);

    expect(
      harness.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );
  });

  test('a WireGuard server that stopped answering is said, not turned off, and '
      'clears once it answers', () async {
    // The interface is still up -- Android still reports this app's VPN --
    // but no handshake has succeeded for ten minutes: the server is gone and
    // every packet with it. This used to read Protected indefinitely.
    final harness = _harness(watchInterval: interval);
    addTearDown(harness.container.dispose);
    await connectedWireGuard(harness.container, harness.repository);
    harness.tunnel.latestHandshakeAt = DateTime.now().subtract(
      const Duration(minutes: 10),
    );

    await _untilStall(harness.container, interval, TunnelStall.silent);
    await Future<void>.delayed(interval * 10);
    expect(
      harness.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );
    expect(harness.tunnel.connectCalls, 1);
    expect(harness.repository.revokePeerCalls, 0);

    harness.tunnel.latestHandshakeAt = DateTime.now();
    await _untilStall(harness.container, interval, null);
  });

  test('a recent handshake stays Protected', () async {
    final harness = _harness(watchInterval: interval);
    addTearDown(harness.container.dispose);
    await connectedWireGuard(harness.container, harness.repository);
    harness.tunnel.latestHandshakeAt = DateTime.now().subtract(
      const Duration(seconds: 90),
    );

    await Future<void>.delayed(interval * 10);

    expect(
      harness.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );
    expect(harness.tunnel.connectCalls, 1);
  });

  test('an engine being started again keeps the connection', () async {
    final harness = _harness(watchInterval: interval);
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await xraySelected(
      harness.container,
      harness.repository,
    );
    harness.xrayTunnel.sharedVpn = harness.tunnel;
    await notifier.connect(_deviceId);
    harness.xrayTunnel
      ..engineAlive = false
      ..restarting = true;
    harness.tunnel.vpnOwner = VpnOwner.none;

    await Future<void>.delayed(interval * 10);
    DevicesState state() => harness.container.read(devicesControllerProvider);
    expect(state().tunnelEstablished, isTrue);
    expect(state().stall, TunnelStall.recovering);

    // The helper gave up.
    harness.xrayTunnel.restarting = false;
    await _untilOff(harness.container, interval);
    expect(state().tunnelEstablished, isFalse);
    expect(
      state().actionErrorMessage,
      harness.container.read(appTextProvider).errorTunnelStopped,
    );
    expect(harness.xrayTunnel.connectCalls, 1);
  });

  test('an engine that died and stays down is turned off', () async {
    // xray.exe or hysteria.exe exiting leaves the adapter registered; the
    // interface check alone kept showing Protected over it.
    final harness = _harness(watchInterval: interval);
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await xraySelected(
      harness.container,
      harness.repository,
    );
    harness.xrayTunnel.sharedVpn = harness.tunnel;
    await notifier.connect(_deviceId);
    harness.xrayTunnel.engineAlive = false;
    harness.xrayTunnel.engineAliveAfterConnect = true;

    await _untilOff(harness.container, interval);

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(harness.xrayTunnel.connectCalls, 1);
    expect(state.tunnelEstablished, isFalse);
    expect(
      state.actionErrorMessage,
      harness.container.read(appTextProvider).errorTunnelStopped,
    );
  });

  group('the kill switch, after the tunnel ended by itself', () {
    /// Connected over Xray, then the engine dies with its block in place.
    Future<({_Harness harness, DevicesController notifier})> dropped({
      bool interfaceGone = false,
    }) async {
      final harness = _harness(watchInterval: interval);
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await xraySelected(
        harness.container,
        harness.repository,
      );
      harness.xrayTunnel.sharedVpn = harness.tunnel;
      await notifier.connect(_deviceId);
      harness.xrayTunnel
        ..blocking = true
        ..engineAlive = false
        ..disconnectCalls = 0;
      harness.tunnel.disconnectCalls = 0;
      if (interfaceGone) {
        harness.tunnel.vpnOwner = VpnOwner.none;
      }
      await Future<void>.delayed(interval * 40);
      return (harness: harness, notifier: notifier);
    }

    for (final bool interfaceGone in <bool>[false, true]) {
      test('keeps blocking and says so (interface '
          '${interfaceGone ? 'gone' : 'still up'})', () async {
        final (:harness, notifier: _) = await dropped(
          interfaceGone: interfaceGone,
        );
        final DevicesState state = harness.container.read(
          devicesControllerProvider,
        );
        expect(state.tunnelEstablished, isFalse);
        expect(state.internetBlocked, isTrue);
        expect(harness.xrayTunnel.blocking, isTrue);
        expect(harness.xrayTunnel.disconnectCalls, 0);
        expect(
          state.actionErrorMessage,
          harness.container.read(appTextProvider).errorTunnelStopped,
        );
      });
    }

    test('unblocks when asked', () async {
      final (:harness, :notifier) = await dropped();
      await notifier.unblockInternet();
      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(harness.xrayTunnel.blocking, isFalse);
      expect(state.internetBlocked, isFalse);
      expect(state.actionErrorMessage, isNull);
    });

    test('connects again from behind the block', () async {
      final (:harness, :notifier) = await dropped();
      final KillSwitchBlock block = harness.container.read(
        killSwitchBlockProvider,
      );
      harness.xrayTunnel.block = block;
      bool? blockedAtConnect;
      harness.xrayTunnel.onConnect = () => blockedAtConnect = block.standing;
      await notifier.connect(_deviceId);
      expect(blockedAtConnect, isTrue);
      expect(block.standing, isFalse);
      final DevicesState state = harness.container.read(
        devicesControllerProvider,
      );
      expect(state.internetBlocked, isFalse);
      expect(state.tunnelEstablished, isTrue);
    });

    test('signing out lifts it: signing in needs the network', () async {
      final (:harness, :notifier) = await dropped();
      await notifier.endAfterSessionLost();
      expect(harness.xrayTunnel.blocking, isFalse);
      expect(
        harness.container.read(devicesControllerProvider).internetBlocked,
        isFalse,
      );
    });
  });

  group('the kill switch between two connections, on a computer', () {
    bool carries = true;

    /// Connected with the kill switch on, sessions handing their block over.
    Future<
      ({
        _Harness harness,
        DevicesController notifier,
        KillSwitchBlock block,
        DevicesState Function() state,
      })
    >
    connected() async {
      carries = true;
      final harness = _harness(
        tunnelCarries: (LocalProxy? _, {bool slow = false}) async => carries,
      );
      addTearDown(harness.container.dispose);
      await _killSwitchOnAComputer(harness.container);
      final KillSwitchBlock block = harness.container.read(
        killSwitchBlockProvider,
      );
      harness.xrayTunnel.block = block;
      harness.repository
        ..servers = <AvailableServer>[_manyXrayServer]
        ..requestXrayClientResult = _xrayClientResult();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      await notifier.load();
      notifier.selectServer('ams-5');
      notifier.selectProfile('vless-a-tls');
      await notifier.connect(_deviceId);
      DevicesState state() => harness.container.read(devicesControllerProvider);
      expect(state().tunnelEstablished, isTrue);
      expect(harness.xrayTunnel.blocking, isTrue);
      return (harness: harness, notifier: notifier, block: block, state: state);
    }

    test('Reconnect: the block stands until the next has its own', () async {
      final (:harness, :notifier, :block, :state) = await connected();
      final List<bool> standing = <bool>[];
      harness.xrayTunnel.onConnect = () => standing.add(block.standing);
      await notifier.reconnectForSettings();
      expect(standing, <bool>[true]);
      expect(state().tunnelEstablished, isTrue);
      expect(harness.xrayTunnel.blocking, isTrue);
      expect(harness.xrayTunnel.heldEnded, 1);
      expect(block.standing, isFalse);
      expect(block.keep, isFalse);
    });

    test('after a crash the app opens Blocked, and can lift it', () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      await _killSwitchOnAComputer(harness.container);
      final KillSwitchBlock block = harness.container.read(
        killSwitchBlockProvider,
      );
      harness.xrayTunnel
        ..block = block
        ..blocking = true;
      block.keep = true;
      await harness.xrayTunnel.disconnect(); // held, as main.dart finds it
      block.keep = false;
      expect(block.standing, isTrue);
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      DevicesState state() => harness.container.read(devicesControllerProvider);
      expect(state().internetBlocked, isTrue);
      await notifier.load();
      expect(state().internetBlocked, isTrue);
      await notifier.unblockInternet();
      expect(state().internetBlocked, isFalse);
      expect(block.standing, isFalse);
    });

    test('a connect that fails leaves it, and says Blocked', () async {
      final (:harness, :notifier, :block, :state) = await connected();
      harness.xrayTunnel
        ..connectError = StateError('Linux could not')
        ..onConnect = () => unawaited(block.allow(<String>['192.0.2.1']));
      await notifier.reconnectForSettings();
      // The server it was let out to is closed again.
      expect(harness.xrayTunnel.allowed, isEmpty);
      expect(state().tunnelEstablished, isFalse);
      expect(state().internetBlocked, isTrue);
      expect(state().actionErrorMessage, 'Linux could not');
      expect(block.standing, isTrue);
      await notifier.unblockInternet();
      expect(state().internetBlocked, isFalse);
      expect(block.standing, isFalse);
    });

    test('so does one whose tunnel carries nothing', () async {
      final (:harness, :notifier, :block, :state) = await connected();
      carries = false;
      await notifier.reconnectForSettings();
      expect(state().tunnelEstablished, isFalse);
      expect(state().internetBlocked, isTrue);
      expect(block.standing, isTrue);
      expect(harness.xrayTunnel.connectCalls, greaterThan(1));
      // Nothing could be asked, so nothing is held against the protocol.
      expect(
        harness.container
            .read(protocolHistoryStoreProvider)
            .forServer('ams-5')
            .values
            .where((ProtocolHistory h) => h.failures > 0),
        isEmpty,
      );
    });

    test('and one cancelled', () async {
      final (:harness, :notifier, :block, :state) = await connected();
      harness.xrayTunnel.onConnect = notifier.cancelConnect;
      await notifier.reconnectForSettings();
      expect(state().tunnelEstablished, isFalse);
      expect(state().internetBlocked, isTrue);
      expect(state().isSubmitting, isFalse);
      expect(block.standing, isTrue);
    });

    test('another choice is asked for through the old connection', () async {
      final (:harness, :notifier, :block, :state) = await connected();
      final String other = state().selectedServer!.profiles
          .firstWhere(
            (AvailableProfile p) =>
                p.code != state().activeProfileCode &&
                p.protocolCode != 'wireguard',
          )
          .code;
      final int asked = harness.repository.requestXrayClientCalls;
      notifier.choose(state().selectedServerCode!, other);
      for (int i = 0; i < 40 && !state().internetBlocked; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(state().internetBlocked, isTrue);
      expect(harness.repository.requestXrayClientCalls, asked + 1);
      bool? standing;
      harness.xrayTunnel.onConnect = () => standing = block.standing;
      await notifier.connect(_deviceId);
      expect(standing, isTrue);
      expect(state().activeProfileCode, other);
      expect(state().tunnelEstablished, isTrue);
      expect(block.standing, isFalse);
    });

    test('what needs the network first stays blocked and says why', () async {
      final (:harness, :notifier, :block, :state) = await connected();
      harness.xrayTunnel.connectError = StateError('Linux could not');
      await notifier.reconnectForSettings();
      harness.xrayTunnel.connectError = null;
      final int asked = harness.repository.requestXrayClientCalls;
      final int connects = harness.xrayTunnel.connectCalls;
      notifier.selectProfile(
        state().selectedServer!.profiles
            .firstWhere(
              (AvailableProfile p) =>
                  p.code != state().selectedProfileCode &&
                  p.protocolCode != 'wireguard',
            )
            .code,
      );
      await notifier.connect(_deviceId);
      expect(harness.repository.requestXrayClientCalls, asked);
      expect(harness.xrayTunnel.connectCalls, connects);
      expect(state().internetBlocked, isTrue);
      expect(block.standing, isTrue);
      expect(
        state().actionErrorMessage,
        harness.container.read(appTextProvider).errorBlockedNeedsNetwork,
      );
    });

    test('Disconnect lifts it', () async {
      final (:harness, :notifier, :block, :state) = await connected();
      await notifier.disconnect(_deviceId);
      expect(harness.xrayTunnel.blocking, isFalse);
      expect(block.standing, isFalse);
      expect(state().internetBlocked, isFalse);
    });
  });

  test('an engine this platform cannot see is never called dead', () async {
    final harness = _harness(watchInterval: interval);
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await xraySelected(
      harness.container,
      harness.repository,
    );
    await notifier.connect(_deviceId);
    harness.tunnel.vpnOwner = VpnOwner.own;
    harness.xrayTunnel.engineAlive = null;

    await Future<void>.delayed(interval * 10);

    expect(harness.xrayTunnel.connectCalls, 1);
    expect(
      harness.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );
  });

  test('an Xray tunnel that stops carrying traffic stays on, says so, and '
      'clears once it answers', () async {
    // The engine runs on when its server is blocked partway through a
    // session, and the process check sees nothing wrong. Turned off, every
    // app would go out without the VPN, unasked.
    bool carries = true;
    final harness = _harness(
      watchInterval: interval,
      trafficInterval: interval,
      trafficRecheck: interval,
      tunnelCarries: (_, {bool slow = false}) async => carries,
    );
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await xraySelected(
      harness.container,
      harness.repository,
    );
    harness.xrayTunnel.sharedVpn = harness.tunnel;
    await notifier.connect(_deviceId);
    carries = false;

    await _untilStall(harness.container, interval, TunnelStall.silent);
    // Many times the window, and it still reads the same.
    await Future<void>.delayed(const Duration(milliseconds: 400));
    DevicesState state = harness.container.read(devicesControllerProvider);
    expect(state.tunnelEstablished, isTrue);
    expect(state.stall, TunnelStall.silent);
    expect(state.actionErrorMessage, isNull);

    carries = true;
    await _untilStall(harness.container, interval, null);
    state = harness.container.read(devicesControllerProvider);
    expect(state.tunnelEstablished, isTrue);
    // Never reconnected on the person's behalf.
    expect(harness.xrayTunnel.connectCalls, 1);
    expect(harness.repository.revokePeerCalls, 0);
  });

  test('an engine that dies while silent still ends the tunnel', () async {
    bool carries = true;
    final harness = _harness(
      watchInterval: interval,
      trafficInterval: interval,
      trafficRecheck: interval,
      tunnelCarries: (_, {bool slow = false}) async => carries,
    );
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await xraySelected(
      harness.container,
      harness.repository,
    );
    harness.xrayTunnel.sharedVpn = harness.tunnel;
    await notifier.connect(_deviceId);
    carries = false;
    await _untilStall(harness.container, interval, TunnelStall.silent);

    harness.xrayTunnel.engineAlive = false;
    await _untilOff(harness.container, interval);
    expect(
      harness.container.read(devicesControllerProvider).actionErrorMessage,
      harness.container.read(appTextProvider).errorTunnelStopped,
    );
  });

  test(
    'a tunnel that stalls soon after connecting is caught in seconds',
    () async {
      // The once-a-minute watch is an hour here: only the quick rechecks can
      // find it.
      bool carries = true;
      final harness = _harness(
        watchInterval: interval,
        trafficInterval: const Duration(hours: 1),
        trafficRecheck: interval,
        tunnelCarries: (_, {bool slow = false}) async => carries,
      );
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await xraySelected(
        harness.container,
        harness.repository,
      );
      harness.xrayTunnel.sharedVpn = harness.tunnel;
      await notifier.connect(_deviceId);
      carries = false;

      await _untilStall(harness.container, interval, TunnelStall.silent);
      expect(harness.xrayTunnel.connectCalls, 1);
    },
  );

  group('a DNS tunnel that stops answering', () {
    Future<({_Harness harness, List<bool> slowLookups})> connected({
      required bool Function() carries,
      required bool Function() clientListens,
    }) async {
      final List<bool> slowLookups = <bool>[];
      final harness = _harness(
        watchInterval: interval,
        trafficInterval: interval,
        trafficRecheck: interval,
        portProbe: (_) async => clientListens(),
        tunnelCarries: (_, {bool slow = false}) async => carries(),
        tunnelResolves: (_, _, {bool slow = false}) async {
          slowLookups.add(slow);
          return true;
        },
        extra: await _dnsTunnelOverrides(),
      );
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await _selectDnsTunnel(harness);
      harness.xrayTunnel.sharedVpn = harness.tunnel;
      await notifier.connect(_deviceId);
      return (harness: harness, slowLookups: slowLookups);
    }

    // Many times the window that ends any other tunnel (40 ms here).
    const Duration longSilence = Duration(milliseconds: 400);

    test('stays on, says so, and clears once it answers', () async {
      bool carries = true;
      final tunnel = await connected(
        carries: () => carries,
        clientListens: () => true,
      );
      DevicesState now() =>
          tunnel.harness.container.read(devicesControllerProvider);
      await Future<void>.delayed(interval * 10);
      expect(tunnel.slowLookups, isNotEmpty);
      expect(tunnel.slowLookups, everyElement(isTrue));

      carries = false;
      await Future<void>.delayed(longSilence);
      expect(now().tunnelEstablished, isTrue);
      expect(now().stall, TunnelStall.dnsTunnelSilent);

      carries = true;
      await Future<void>.delayed(interval * 20);
      expect(now().stall, isNull);
    });

    test('is turned off when its client is gone', () async {
      bool alive = true;
      final tunnel = await connected(
        carries: () => alive,
        clientListens: () => alive,
      );
      alive = false;

      await _untilOff(tunnel.harness.container, interval);
      expect(
        tunnel.harness.container
            .read(devicesControllerProvider)
            .tunnelEstablished,
        isFalse,
      );
    });
  });

  test('one miss before leaving the app and one on return is no minute '
      'without an answer', () async {
    // It ended a working tunnel the moment the app was opened again.
    int asked = 0;
    final List<void Function()> onResume = <void Function()>[];
    const Duration window = Duration(milliseconds: 100);
    final harness = _harness(
      trafficInterval: const Duration(hours: 1),
      deadWindow: window,
      onResume: onResume,
      tunnelResolves: (_, _, {bool slow = false}) async => asked++ == 0,
      extra: <Override>[readingGapProvider.overrideWithValue(window)],
    );
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await xraySelected(
      harness.container,
      harness.repository,
    );
    harness.xrayTunnel.sharedVpn = harness.tunnel;
    await notifier.connect(_deviceId);
    asked = 1;

    onResume.single();
    await Future<void>.delayed(window * 3);
    onResume.single();
    await Future<void>.delayed(window ~/ 2);

    expect(asked, 3, reason: 'both readings went unanswered');
    expect(
      harness.container.read(devicesControllerProvider).stall,
      isNot(TunnelStall.silent),
    );
  });

  test('a route that answers but is slow stays connected', () async {
    // Slow is not dead: the watch asks for
    // an answer, not for speed, which only the connect checks.
    bool moves = true;
    final harness = _harness(
      watchInterval: interval,
      trafficInterval: interval,
      trafficRecheck: interval,
      tunnelCarries: (_, {bool slow = false}) async => true,
      tunnelMovesData: (_) async => moves,
    );
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await xraySelected(
      harness.container,
      harness.repository,
    );
    harness.xrayTunnel.sharedVpn = harness.tunnel;
    await notifier.connect(_deviceId);
    moves = false;

    await Future<void>.delayed(const Duration(milliseconds: 200));
    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(state.tunnelEstablished, isTrue);
    expect(state.stall, isNull);
  });

  test(
    'a tunnel that stops answering reads Reconnecting, then recovers',
    () async {
      bool carries = true;
      final harness = _harness(
        watchInterval: interval,
        trafficInterval: interval,
        trafficRecheck: interval,
        deadWindow: const Duration(hours: 1),
        tunnelCarries: (_, {bool slow = false}) async => carries,
      );
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await xraySelected(
        harness.container,
        harness.repository,
      );
      harness.xrayTunnel.sharedVpn = harness.tunnel;
      await notifier.connect(_deviceId);
      carries = false;

      await Future<void>.delayed(interval * 10);
      DevicesState state = harness.container.read(devicesControllerProvider);
      expect(state.tunnelEstablished, isTrue);
      expect(state.stall, TunnelStall.recovering);

      carries = true;
      await Future<void>.delayed(interval * 10);
      state = harness.container.read(devicesControllerProvider);
      expect(state.tunnelEstablished, isTrue);
      expect(state.stall, isNull);
      expect(harness.xrayTunnel.connectCalls, 1);
    },
  );

  test('a stall ends with its tunnel, not on the next one', () async {
    bool carries = true;
    final harness = _harness(
      watchInterval: interval,
      trafficInterval: interval,
      trafficRecheck: interval,
      deadWindow: const Duration(hours: 1),
      tunnelCarries: (_, {bool slow = false}) async => carries,
    );
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await xraySelected(
      harness.container,
      harness.repository,
    );
    harness.xrayTunnel.sharedVpn = harness.tunnel;
    await notifier.connect(_deviceId);
    carries = false;
    await Future<void>.delayed(interval * 10);
    expect(
      harness.container.read(devicesControllerProvider).stall,
      TunnelStall.recovering,
    );

    await notifier.disconnect(_deviceId);
    expect(harness.container.read(devicesControllerProvider).stall, isNull);

    // Connected again, before any check has run on the new tunnel.
    carries = true;
    await notifier.connect(_deviceId);
    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(state.tunnelEstablished, isTrue);
    expect(state.stall, isNull);
  });

  test('with no network at all, a tunnel is not ended', () async {
    // Wi-Fi and mobile data both gone: not the protocol's fault. It waits,
    // and the minute starts again once a network is back.
    bool? network = false;
    bool carries = true;
    final harness = _harness(
      watchInterval: interval,
      trafficInterval: interval,
      trafficRecheck: interval,
      tunnelCarries: (_, {bool slow = false}) async => carries,
      hasNetwork: () async => network,
    );
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await xraySelected(
      harness.container,
      harness.repository,
    );
    harness.xrayTunnel.sharedVpn = harness.tunnel;
    await notifier.connect(_deviceId);
    carries = false;

    // Well past the 40 ms window.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    DevicesState state = harness.container.read(devicesControllerProvider);
    expect(state.tunnelEstablished, isTrue);
    expect(state.stall, TunnelStall.noNetwork);

    network = true;
    await _untilStall(harness.container, interval, TunnelStall.silent);
    state = harness.container.read(devicesControllerProvider);
    expect(state.tunnelEstablished, isTrue);
  });

  test('an Android app off screen does not judge the tunnel', () async {
    bool carries = true;
    final harness = _harness(
      watchInterval: interval,
      trafficInterval: interval,
      trafficMeaningful: false,
      tunnelCarries: (_, {bool slow = false}) async => carries,
    );
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await xraySelected(
      harness.container,
      harness.repository,
    );
    harness.xrayTunnel.sharedVpn = harness.tunnel;
    await notifier.connect(_deviceId);
    carries = false;

    await Future<void>.delayed(interval * 20);

    expect(harness.xrayTunnel.connectCalls, 1);
    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(state.tunnelEstablished, isTrue);
    expect(state.stall, isNull);
  });

  test('opening the app checks the tunnel at once', () async {
    // Off screen nothing is asked, so a tunnel that went silent meanwhile is
    // found, and said, when the app is opened.
    bool carries = true;
    bool inFront = false;
    final List<void Function()> onResume = <void Function()>[];
    final harness = _harness(
      appInFront: () => inFront,
      onResume: onResume,
      trafficRecheck: interval,
      tunnelCarries: (_, {bool slow = false}) async => carries,
    );
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await xraySelected(
      harness.container,
      harness.repository,
    );
    harness.xrayTunnel.sharedVpn = harness.tunnel;
    await notifier.connect(_deviceId);
    carries = false;

    inFront = true;
    for (final void Function() resumed in List<void Function()>.of(onResume)) {
      resumed();
    }
    await _untilStall(harness.container, interval, TunnelStall.silent);
    expect(harness.xrayTunnel.connectCalls, 1);
  });

  test('a tunnel whose DNS stopped answering is said to be silent', () async {
    // Requests through the proxy still answered -- it looks names up
    // itself -- while no app could resolve one.
    bool resolves = true;
    final List<InternetAddress> asked = <InternetAddress>[];
    final harness = _harness(
      watchInterval: interval,
      trafficInterval: interval,
      tunnelResolves: (_, InternetAddress dns, {bool slow = false}) async {
        asked.add(dns);
        return resolves;
      },
    );
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await xraySelected(
      harness.container,
      harness.repository,
    );
    harness.xrayTunnel.sharedVpn = harness.tunnel;
    await notifier.connect(_deviceId);
    resolves = false;

    await _untilStall(harness.container, interval, TunnelStall.silent);

    // The resolver the tunnel gives Android, not one of the check's own.
    expect(asked.first.address, '94.140.14.140');
  });

  test(
    'diagnostics measure through the tunnel where the app is outside it',
    () async {
      // Android keeps this app out of its own Xray VPN: measured from here,
      // the speed, loss and leak tests reported the bare line.
      final harness = _harness();
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await xraySelected(
        harness.container,
        harness.repository,
      );
      expect(notifier.measurementRoute, isNull);

      await notifier.connect(_deviceId);
      expect(notifier.measurementRoute?.proxy.port, 20443);
      expect(notifier.measurementRoute?.resolver?.address, '94.140.14.140');

      await notifier.disconnect(_deviceId);
      expect(notifier.measurementRoute, isNull);
    },
  );

  test('WireGuard carries the app itself, so diagnostics go direct', () async {
    final harness = _harness();
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await connectedWireGuard(
      harness.container,
      harness.repository,
    );
    expect(
      harness.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );
    expect(notifier.measurementRoute, isNull);
  });

  test('a WireGuard tunnel is not asked to carry a request', () async {
    // While it is up, that is: connecting asks once, to tell a handshake
    // from a tunnel that carries something.
    bool connecting = true;
    int probes = 0;
    final harness = _harness(
      watchInterval: interval,
      trafficInterval: interval,
      tunnelCarries: (_, {bool slow = false}) async {
        if (connecting) {
          return true;
        }
        probes++;
        return false;
      },
    );
    addTearDown(harness.container.dispose);
    await connectedWireGuard(harness.container, harness.repository);
    connecting = false;

    await Future<void>.delayed(interval * 20);

    expect(probes, 0);
    expect(
      harness.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );
  });

  test('the watch ends with the connection', () async {
    final harness = _harness(watchInterval: interval);
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await connectedWireGuard(
      harness.container,
      harness.repository,
    );
    await notifier.disconnect(_deviceId);
    final int callsAtDisconnect = harness.tunnel.activeVpnCalls;

    await Future<void>.delayed(interval * 10);

    expect(harness.tunnel.activeVpnCalls, callsAtDisconnect);
  });

  test(
    "this app's tunnel left over from before is stopped before starting",
    () async {
      final harness = _harness();
      addTearDown(harness.container.dispose);
      final DevicesController notifier = await xraySelected(
        harness.container,
        harness.repository,
      );
      // Up, and this app holds consent: it is this app's own tunnel.
      harness.tunnel.vpnOwner = VpnOwner.own;

      await notifier.connect(_deviceId);

      expect(harness.xrayTunnel.disconnectCalls, 1);
      expect(harness.xrayTunnel.connectCalls, 1);
      expect(
        harness.container.read(devicesControllerProvider).tunnelEstablished,
        isTrue,
      );
    },
  );

  test("another app's VPN is left to Android's consent dialog", () async {
    final harness = _harness();
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await xraySelected(
      harness.container,
      harness.repository,
    );
    harness.tunnel.vpnOwner = VpnOwner.other;

    await notifier.connect(_deviceId);

    expect(harness.xrayTunnel.disconnectCalls, 0);
    expect(harness.tunnel.disconnectCalls, 0);
    expect(harness.xrayTunnel.requestPermissionCalls, 1);
  });

  test('nothing is stopped when no VPN is up', () async {
    final harness = _harness();
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await xraySelected(
      harness.container,
      harness.repository,
    );

    await notifier.connect(_deviceId);

    expect(harness.xrayTunnel.disconnectCalls, 0);
    expect(harness.tunnel.disconnectCalls, 0);
  });
}

/// The button used to open the app and do nothing else.
void _notificationDisconnectTests() {
  Future<DevicesController> connected(
    ProviderContainer container,
    FakeServerRepository repository,
  ) async {
    repository.servers = <AvailableServer>[_xrayOnlyServer];
    repository.requestXrayClientResult = _xrayClientResult();
    final DevicesController notifier = container.read(
      devicesControllerProvider.notifier,
    );
    await notifier.load();
    notifier.selectServer('ams-2');
    notifier.selectProfile('vless-xhttp-tls');
    await notifier.connect(_deviceId);
    return notifier;
  }

  test('disconnects the way the screen does', () async {
    final harness = _harness();
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await connected(
      harness.container,
      harness.repository,
    );

    await notifier.disconnectFromNotification(_deviceId);

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(state.isConnected, isFalse);
    expect(state.tunnelEstablished, isFalse);
    expect(harness.xrayTunnel.disconnectCalls, 1);
    expect(harness.repository.revokeXrayClientCalls, 0);
  });

  test('a tunnel left from an earlier run is stopped too', () async {
    // The app was closed with the tunnel up, and the tap is what opened it:
    // nothing in this run knows the connection, but the tunnel is real.
    final harness = _harness();
    addTearDown(harness.container.dispose);
    harness.tunnel.vpnOwner = VpnOwner.own;

    await harness.container
        .read(devicesControllerProvider.notifier)
        .disconnectFromNotification(_deviceId);

    expect(harness.xrayTunnel.disconnectCalls, 1);
    expect(harness.repository.revokeXrayClientCalls, 0);
  });

  test('a session lost before this run knew the tunnel stops it', () async {
    // The password was changed elsewhere while the app was closed: it opens
    // on sign-in, where nothing else could turn the tunnel off.
    final harness = _harness();
    addTearDown(harness.container.dispose);
    harness.tunnel.vpnOwner = VpnOwner.own;

    await harness.container
        .read(devicesControllerProvider.notifier)
        .endAfterSessionLost();

    expect(harness.xrayTunnel.disconnectCalls, 1);
  });

  test('a lost session leaves another app\'s VPN alone', () async {
    final harness = _harness();
    addTearDown(harness.container.dispose);
    harness.tunnel.vpnOwner = VpnOwner.other;

    await harness.container
        .read(devicesControllerProvider.notifier)
        .endAfterSessionLost();

    expect(harness.xrayTunnel.disconnectCalls, 0);
  });

  test('the tile connects, once, whatever the launch setting', () async {
    final InMemorySelectionStore remembered = InMemorySelectionStore()
      ..writeServerCode('ams-1')
      ..writeProfileCode('wg-default');
    final harness = _harness(selections: remembered);
    addTearDown(harness.container.dispose);
    harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
    harness.repository.requestPeerResult = _peerResult();
    // Another VPN is up: launching leaves it alone, a tap on Connect does not.
    harness.tunnel.vpnOwner = VpnOwner.other;
    final DevicesController notifier = harness.container.read(
      devicesControllerProvider.notifier,
    );

    // A cold start: the screen loads and considers connecting meanwhile.
    final Future<void> tapped = notifier.connectFromTile(_deviceId);
    await notifier.load();
    await notifier.connectOnLaunchIfWanted(_deviceId);
    await tapped;
    expect(harness.tunnel.connectCalls, 1);

    // The pull-down showed "off" a moment too long: nothing starts again.
    harness.tunnel.vpnOwner = VpnOwner.own;
    await notifier.connectFromTile(_deviceId);
    expect(harness.tunnel.connectCalls, 1);
  });

  test('the tile connects again over a VPN that just ended', () async {
    final harness = _harness();
    addTearDown(harness.container.dispose);
    harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
    harness.repository.requestPeerResult = _peerResult();
    final DevicesController notifier = harness.container.read(
      devicesControllerProvider.notifier,
    );
    await notifier.load();
    await notifier.connect(_deviceId);
    expect(harness.tunnel.connectCalls, 1);

    // Android has none any more; the app has not noticed yet.
    harness.tunnel.vpnOwner = VpnOwner.none;
    expect(
      harness.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );
    await notifier.connectFromTile(_deviceId);
    expect(harness.tunnel.connectCalls, 2);
    expect(
      harness.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );
  });

  test('the tile with nothing chosen connects to nothing', () async {
    final harness = _harness();
    addTearDown(harness.container.dispose);
    harness.repository.servers = <AvailableServer>[
      _wireGuardOnlyServer,
      _xrayOnlyServer,
    ];
    await harness.container
        .read(devicesControllerProvider.notifier)
        .connectFromTile(_deviceId);
    expect(harness.tunnel.connectCalls, 0);
    expect(harness.xrayTunnel.connectCalls, 0);
  });

  test('opening the app to disconnect does not connect it', () async {
    final InMemorySelectionStore remembered = InMemorySelectionStore()
      ..writeServerCode('ams-1')
      ..writeProfileCode('wg-default');
    final harness = _harness(selections: remembered);
    addTearDown(harness.container.dispose);
    harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
    harness.repository.requestPeerResult = _peerResult();
    final DevicesController notifier = harness.container.read(
      devicesControllerProvider.notifier,
    );

    await notifier.disconnectFromNotification(_deviceId);
    await notifier.load();
    await notifier.connectOnLaunchIfWanted(_deviceId);

    expect(harness.tunnel.connectCalls, 0);
  });
}

/// Reopening the app while connected used to show "Off" over a working VPN.
void _adoptionTests() {
  Future<InMemoryConnectionRecordStore> recordedXray() async {
    final InMemoryConnectionRecordStore records =
        InMemoryConnectionRecordStore();
    await records.write(
      ConnectionRecord(
        serverCode: 'ams-2',
        profileCode: 'vless-xhttp-tls',
        protocolCode: 'vless',
        sanctionsOnly: false,
        xrayClient: _xrayClientResult(),
      ),
    );
    return records;
  }

  test('reopening while connected shows the connection that is up', () async {
    final harness = _harness(records: await recordedXray());
    addTearDown(harness.container.dispose);
    harness.tunnel.vpnOwner = VpnOwner.own;
    harness.repository.servers = <AvailableServer>[
      _wireGuardOnlyServer,
      _xrayOnlyServer,
    ];

    await harness.container.read(devicesControllerProvider.notifier).load();

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(state.isConnected, isTrue);
    expect(state.tunnelEstablished, isTrue);
    expect(state.connectedServerCode, 'ams-2');
    expect(state.xrayClient?.uuid, _xrayClientResult().uuid);
    // Named on screen from the selection, so the selection follows the tunnel.
    expect(state.selectedServerCode, 'ams-2');
    // Nothing in this run saw it come up, so there is no clock to show.
    expect(state.tunnelEstablishedAt, isNull);
    // Listened to, not restarted.
    expect(harness.xrayTunnel.attachCalls, 1);
    expect(harness.xrayTunnel.connectCalls, 0);
    expect(harness.repository.requestXrayClientCalls, 0);
  });

  test('a reopened app checks the tunnel through its own proxy', () async {
    // This app is outside its own VPN: asked without the proxy, a request
    // proves only that the phone is online.
    const LocalProxy proxy = LocalProxy(
      port: 31337,
      username: 'nfeedfacecafebeef',
      password: 'ffeeddccbbaa99887766554433221100',
    );
    final InMemoryConnectionRecordStore records =
        InMemoryConnectionRecordStore();
    await records.write(
      ConnectionRecord(
        serverCode: 'ams-2',
        profileCode: 'vless-xhttp-tls',
        protocolCode: 'vless',
        sanctionsOnly: false,
        xrayClient: _xrayClientResult(),
        tunnelProxy: proxy,
      ),
    );
    final List<LocalProxy?> askedThrough = <LocalProxy?>[];
    final harness = _harness(
      records: records,
      trafficInterval: const Duration(milliseconds: 20),
      tunnelCarries: (LocalProxy? through, {bool slow = false}) async {
        askedThrough.add(through);
        return true;
      },
    );
    addTearDown(harness.container.dispose);
    harness.tunnel.vpnOwner = VpnOwner.own;
    harness.repository.servers = <AvailableServer>[_xrayOnlyServer];

    await harness.container.read(devicesControllerProvider.notifier).load();
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(askedThrough, isNotEmpty);
    expect(
      askedThrough.every((LocalProxy? p) => p?.port == proxy.port),
      isTrue,
    );
    expect(askedThrough.first?.password, proxy.password);
  });

  test("another app's VPN is never adopted or asked about", () async {
    // Asking whether this app held consent used to be VpnService.prepare(),
    // which for an app approved before makes it the active VPN app -- and
    // tears down whatever VPN is running. Opening this app while v2rayNG was
    // connected could disconnect v2rayNG.
    final harness = _harness(records: await recordedXray());
    addTearDown(harness.container.dispose);
    harness.tunnel.vpnOwner = VpnOwner.other;
    harness.repository.servers = <AvailableServer>[_xrayOnlyServer];

    await harness.container.read(devicesControllerProvider.notifier).load();

    expect(
      harness.container.read(devicesControllerProvider).isConnected,
      isFalse,
    );
    expect(harness.xrayTunnel.disconnectCalls, 0);
  });

  test(
    'a VPN of its own with no record is stopped, not left under Off',
    () async {
      // Closed in the middle of a connect: Android brings the tunnel up after
      // the app is gone, before anything records what it runs on. Reopened,
      // the app showed Off over a tunnel that carried everything.
      final harness = _harness();
      addTearDown(harness.container.dispose);
      harness.tunnel.vpnOwner = VpnOwner.own;
      harness.repository.servers = <AvailableServer>[_xrayOnlyServer];

      await harness.container.read(devicesControllerProvider.notifier).load();

      expect(
        harness.container.read(devicesControllerProvider).isConnected,
        isFalse,
      );
      expect(harness.xrayTunnel.disconnectCalls, 1);
      expect(harness.tunnel.disconnectCalls, 1);
    },
  );

  test('a record without a VPN up is not a connection', () async {
    final harness = _harness(records: await recordedXray());
    addTearDown(harness.container.dispose);
    harness.tunnel.vpnOwner = VpnOwner.none;
    harness.repository.servers = <AvailableServer>[_xrayOnlyServer];

    await harness.container.read(devicesControllerProvider.notifier).load();

    expect(
      harness.container.read(devicesControllerProvider).isConnected,
      isFalse,
    );
  });

  test("another app's VPN is not taken for this one", () async {
    final harness = _harness(records: await recordedXray());
    addTearDown(harness.container.dispose);
    harness.tunnel.vpnOwner = VpnOwner.other;
    harness.repository.servers = <AvailableServer>[_xrayOnlyServer];

    await harness.container.read(devicesControllerProvider.notifier).load();

    expect(
      harness.container.read(devicesControllerProvider).isConnected,
      isFalse,
    );
  });

  test(
    'a tunnel is recorded when it comes up and forgotten when it goes',
    () async {
      final InMemoryConnectionRecordStore records =
          InMemoryConnectionRecordStore();
      final harness = _harness(records: records);
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[_xrayOnlyServer];
      harness.repository.requestXrayClientResult = _xrayClientResult();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      await notifier.load();
      notifier.selectServer('ams-2');
      notifier.selectProfile('vless-xhttp-tls');

      await notifier.connect(_deviceId);
      final ConnectionRecord? recorded = await records.read();
      expect(recorded?.serverCode, 'ams-2');
      expect(recorded?.profileCode, 'vless-xhttp-tls');
      expect(recorded?.xrayClient?.transport, 'xhttp');

      await notifier.disconnect(_deviceId);
      expect(await records.read(), isNull);
    },
  );

  test('reopening keeps the session clock and figures of the tunnel', () async {
    // Reported from the phone: with the tunnel up all along, a reopened app
    // showed no session time and counters from zero.
    final DateTime started = DateTime.now().subtract(const Duration(hours: 2));
    final InMemoryConnectionRecordStore records =
        InMemoryConnectionRecordStore();
    await records.write(
      ConnectionRecord(
        serverCode: 'ams-2',
        profileCode: 'vless-xhttp-tls',
        protocolCode: 'vless',
        sanctionsOnly: false,
        xrayClient: _xrayClientResult(),
        establishedAt: started,
        trafficBaseline: const TunnelTraffic(rxBytes: 400, txBytes: 30),
      ),
    );
    final harness = _harness(records: records);
    addTearDown(harness.container.dispose);
    harness.tunnel.vpnOwner = VpnOwner.own;
    harness.repository.servers = <AvailableServer>[_xrayOnlyServer];

    await harness.container.read(devicesControllerProvider.notifier).load();

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(state.tunnelEstablished, isTrue);
    expect(
      state.tunnelEstablishedAt?.millisecondsSinceEpoch,
      started.millisecondsSinceEpoch,
    );
    expect(
      state.trafficBaseline,
      const TunnelTraffic(rxBytes: 400, txBytes: 30),
    );
  });

  test('a tunnel Android restored since the record is a new session', () async {
    final InMemoryConnectionRecordStore records =
        InMemoryConnectionRecordStore();
    await records.write(
      ConnectionRecord(
        serverCode: 'ams-2',
        profileCode: 'vless-xhttp-tls',
        protocolCode: 'vless',
        sanctionsOnly: false,
        xrayClient: _xrayClientResult(),
        establishedAt: DateTime.now().subtract(const Duration(days: 1)),
        trafficBaseline: const TunnelTraffic(rxBytes: 400, txBytes: 30),
      ),
    );
    final DateTime restored = DateTime.now().subtract(
      const Duration(minutes: 3),
    );
    final harness = _harness(
      records: records,
      restores: InMemoryTunnelRestoreStore()..restoredAt = restored,
    );
    addTearDown(harness.container.dispose);
    harness.tunnel.vpnOwner = VpnOwner.own;
    harness.repository.servers = <AvailableServer>[_xrayOnlyServer];

    await harness.container.read(devicesControllerProvider.notifier).load();

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(state.tunnelEstablishedAt, restored);
    expect(state.trafficBaseline, const TunnelTraffic(rxBytes: 0, txBytes: 0));
  });

  test(
    'connecting records when, and the first reading as the baseline',
    () async {
      final InMemoryConnectionRecordStore records =
          InMemoryConnectionRecordStore();
      final harness = _harness(records: records);
      addTearDown(harness.container.dispose);
      harness.repository.servers = <AvailableServer>[_xrayOnlyServer];
      harness.repository.requestXrayClientResult = _xrayClientResult();
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      await notifier.load();
      notifier.selectServer('ams-2');
      notifier.selectProfile('vless-xhttp-tls');
      await notifier.connect(_deviceId);

      final DateTime? started = harness.container
          .read(devicesControllerProvider)
          .tunnelEstablishedAt;
      expect(started, isNotNull);
      expect(
        (await records.read())?.establishedAt?.millisecondsSinceEpoch,
        started!.millisecondsSinceEpoch,
      );

      await notifier.rememberTrafficBaseline(
        const TunnelTraffic(rxBytes: 12, txBytes: 3),
      );
      // A later reading does not move the start.
      await notifier.rememberTrafficBaseline(
        const TunnelTraffic(rxBytes: 900, txBytes: 80),
      );

      expect(
        (await records.read())?.trafficBaseline,
        const TunnelTraffic(rxBytes: 12, txBytes: 3),
      );
    },
  );

  test('no baseline is kept for a session whose start was not seen', () async {
    final harness = _harness(records: await recordedXray());
    addTearDown(harness.container.dispose);
    harness.tunnel.vpnOwner = VpnOwner.own;
    harness.repository.servers = <AvailableServer>[_xrayOnlyServer];
    final DevicesController notifier = harness.container.read(
      devicesControllerProvider.notifier,
    );
    await notifier.load();

    await notifier.rememberTrafficBaseline(
      const TunnelTraffic(rxBytes: 900, txBytes: 80),
    );

    expect(
      (await harness.container.read(connectionRecordStoreProvider).read())
          ?.trafficBaseline,
      isNull,
    );
  });

  test('Disconnect in the notification stops an adopted tunnel', () async {
    final harness = _harness(records: await recordedXray());
    addTearDown(harness.container.dispose);
    harness.tunnel.vpnOwner = VpnOwner.own;

    await harness.container
        .read(devicesControllerProvider.notifier)
        .disconnectFromNotification(_deviceId);

    expect(harness.xrayTunnel.disconnectCalls, 1);
    expect(harness.repository.revokeXrayClientCalls, 0);
  });

  group('the record itself', () {
    test('a WireGuard connection survives the round trip', () async {
      final InMemoryConnectionRecordStore records =
          InMemoryConnectionRecordStore();
      await records.write(
        ConnectionRecord(
          serverCode: 'ams-1',
          profileCode: 'wg-default',
          protocolCode: 'wireguard',
          sanctionsOnly: false,
          peer: _peerResult(),
        ),
      );

      final ConnectionRecord? read = await records.read();
      expect(read?.peer?.publicEndpoint, _peerResult().publicEndpoint);
      expect(read?.peer?.persistentKeepaliveSeconds, 25);
      expect(read?.xrayClient, isNull);
    });

    test('anything incomplete reads as no record', () {
      expect(ConnectionRecord.fromJson(null), isNull);
      expect(ConnectionRecord.fromJson('nonsense'), isNull);
      expect(
        ConnectionRecord.fromJson(<String, Object?>{'serverCode': 'ams-1'}),
        isNull,
      );
      // Neither engine, or both, cannot describe one running tunnel.
      final Map<String, Object?> both = ConnectionRecord(
        serverCode: 'ams-1',
        profileCode: 'wg-default',
        protocolCode: 'wireguard',
        sanctionsOnly: false,
        peer: _peerResult(),
      ).toJson()..['xrayClient'] = <String, Object?>{'uuid': 'x'};
      expect(ConnectionRecord.fromJson(both), isNull);
    });
  });
}

/// A SOCKS5 proxy for the apps pointed at it, instead of a VPN.
void _localProxyModeTests() {
  const int port = 20820;

  Future<void> proxyMode(InMemoryAdvancedSettingsStore store) {
    return store.write(
      AdvancedSettings.defaults.copyWith(
        connectionMode: ConnectionMode.localProxy,
        localProxyPort: port,
      ),
    );
  }

  Future<DevicesController> xraySelected(
    ProviderContainer container,
    FakeServerRepository repository,
  ) async {
    repository.servers = <AvailableServer>[_xrayOnlyServer];
    repository.requestXrayClientResult = _xrayClientResult();
    final DevicesController notifier = container.read(
      devicesControllerProvider.notifier,
    );
    await notifier.load();
    notifier.selectServer('ams-2');
    notifier.selectProfile('vless-xhttp-tls');
    return notifier;
  }

  test('runs as a proxy on the chosen port, with no VPN consent', () async {
    final harness = _harness();
    addTearDown(harness.container.dispose);
    await proxyMode(harness.advanced);
    final DevicesController notifier = await xraySelected(
      harness.container,
      harness.repository,
    );

    await notifier.connect(_deviceId);

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(harness.xrayTunnel.lastProxyOnly, isTrue);
    // Not a VPN, so nothing to consent to.
    expect(harness.xrayTunnel.requestPermissionCalls, 0);
    expect(state.tunnelEstablished, isTrue);
    expect(state.localProxy?.port, port);
    // The kept account, because apps are set up with it by hand.
    expect(
      state.localProxy?.username,
      InMemoryLocalProxyAccountStore().username,
    );
    expect(harness.xrayTunnel.lastConnectConfig, contains('"port":$port'));
  });

  test("a VPN connection has no proxy to show", () async {
    final harness = _harness();
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await xraySelected(
      harness.container,
      harness.repository,
    );

    await notifier.connect(_deviceId);

    expect(harness.xrayTunnel.lastProxyOnly, isFalse);
    expect(
      harness.container.read(devicesControllerProvider).localProxy,
      isNull,
    );
  });

  test('a port another app holds is refused, not failed on', () async {
    // v2rayNG listening there is the obvious case: the engine could not bind
    // it, and the failure would read as nothing more than "could not connect".
    final harness = _harness(portProbe: (int probed) async => probed == port);
    addTearDown(harness.container.dispose);
    await proxyMode(harness.advanced);
    final DevicesController notifier = await xraySelected(
      harness.container,
      harness.repository,
    );

    await notifier.connect(_deviceId);

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(harness.xrayTunnel.connectCalls, 0);
    expect(state.tunnelEstablished, isFalse);
    expect(state.actionErrorMessage, contains('$port'));
  });

  test('WireGuard is refused rather than run as a VPN anyway', () async {
    final harness = _harness();
    addTearDown(harness.container.dispose);
    await proxyMode(harness.advanced);
    harness.repository.servers = <AvailableServer>[_wireGuardOnlyServer];
    final DevicesController notifier = harness.container.read(
      devicesControllerProvider.notifier,
    );
    await notifier.load();
    notifier.selectServer('ams-1');
    notifier.selectProfile('wg-default');

    await notifier.connect(_deviceId);

    expect(harness.tunnel.connectCalls, 0);
    expect(harness.repository.requestPeerCalls, 0);
    expect(
      harness.container.read(devicesControllerProvider).actionErrorMessage,
      isNotNull,
    );
  });

  test('a proxy that stops listening takes "Proxy on" away', () async {
    bool listening = false;
    final harness = _harness(
      watchInterval: const Duration(milliseconds: 5),
      portProbe: (int probed) async => listening,
    );
    addTearDown(harness.container.dispose);
    await proxyMode(harness.advanced);
    final DevicesController notifier = await xraySelected(
      harness.container,
      harness.repository,
    );
    await notifier.connect(_deviceId);
    listening = true;

    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(
      harness.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );

    listening = false;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(
      harness.container.read(devicesControllerProvider).tunnelEstablished,
      isFalse,
    );
  });

  test('reopening finds a proxy still running and shows it', () async {
    final InMemoryConnectionRecordStore records =
        InMemoryConnectionRecordStore();
    await records.write(
      ConnectionRecord(
        serverCode: 'ams-2',
        profileCode: 'vless-xhttp-tls',
        protocolCode: 'vless',
        sanctionsOnly: false,
        xrayClient: _xrayClientResult(),
        localProxyPort: port,
      ),
    );
    final harness = _harness(
      records: records,
      portProbe: (int probed) async => probed == port,
    );
    addTearDown(harness.container.dispose);
    await proxyMode(harness.advanced);
    harness.repository.servers = <AvailableServer>[_xrayOnlyServer];

    await harness.container.read(devicesControllerProvider.notifier).load();

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(state.tunnelEstablished, isTrue);
    expect(state.localProxy?.port, port);
    expect(harness.xrayTunnel.connectCalls, 0);
  });
}

AccountSummary _account({
  int? quotaBytes,
  int? remainingBytes,
  DateTime? expiresAt,
}) {
  return AccountSummary(
    email: 'owner@example.org',
    state: 'active',
    deviceLimit: 3,
    devicesInUse: 1,
    usedBytes: 0,
    quotaBytes: quotaBytes,
    remainingBytes: remainingBytes,
    expiresAt: expiresAt,
  );
}

AccountDevice _thisDevice({
  List<String> serverCodes = const <String>['ams-2'],
}) {
  return AccountDevice(
    id: _deviceId,
    name: 'Phone',
    platform: 'android',
    state: 'active',
    clientVersion: '0.1.7',
    registeredAt: DateTime(2026, 9),
    isCurrent: true,
    serverCodes: serverCodes,
  );
}

FakeAccountRepository _accounts({
  AccountSummary? account,
  List<AccountDevice>? devices,
}) {
  return FakeAccountRepository()
    ..account = account ?? _account()
    ..devices = devices ?? <AccountDevice>[_thisDevice()];
}

void _accessTests() {
  const Duration interval = Duration(milliseconds: 5);

  Future<void> connectXray(
    ProviderContainer container,
    FakeServerRepository repository,
  ) async {
    repository.servers = <AvailableServer>[_xrayOnlyServer];
    repository.requestXrayClientResult = _xrayClientResult();
    final DevicesController notifier = container.read(
      devicesControllerProvider.notifier,
    );
    await notifier.load();
    notifier.selectServer('ams-2');
    notifier.selectProfile('vless-xhttp-tls');
    await notifier.connect(_deviceId);
  }

  // Ending waits out Android's network switch (600 ms) before it revokes, so
  // poll for the end rather than guessing a delay.
  Future<DevicesState> ended(ProviderContainer container) async {
    for (int waited = 0; waited < 150; waited++) {
      final DevicesState now = container.read(devicesControllerProvider);
      if (!now.isConnected && !now.tunnelEstablished && !now.isSubmitting) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return container.read(devicesControllerProvider);
  }

  Future<void> expectEnded(
    FakeAccountRepository accounts,
    String message,
  ) async {
    final harness = _harness(accessInterval: interval, accounts: accounts);
    addTearDown(harness.container.dispose);
    await connectXray(harness.container, harness.repository);
    expect(
      harness.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );

    final DevicesState state = await ended(harness.container);

    expect(state.tunnelEstablished, isFalse);
    expect(state.isConnected, isFalse);
    expect(harness.xrayTunnel.disconnectCalls, greaterThan(0));
    expect(state.actionErrorMessage, contains(message));
  }

  Future<bool> keptAfterSeveralChecks(FakeAccountRepository accounts) async {
    final harness = _harness(accessInterval: interval, accounts: accounts);
    addTearDown(harness.container.dispose);
    await connectXray(harness.container, harness.repository);
    await Future<void>.delayed(interval * 20);
    return harness.container.read(devicesControllerProvider).tunnelEstablished;
  }

  test('a link of your own is not stopped by the account', () async {
    // Signed in, a link added on this device is listed beside the server's;
    // the account's allowance and devices have nothing to do with it.
    final FakeAccountRepository accounts = _accounts(
      account: _account(quotaBytes: 30 * 1024 * 1024, remainingBytes: 0),
    );
    final harness = _harness(accessInterval: interval, accounts: accounts);
    addTearDown(harness.container.dispose);
    harness.repository.servers = <AvailableServer>[
      AvailableServer(
        code: 'free-0000abcd',
        displayName: 'Mine',
        publicHost: 'mine.example.test',
        profiles: _xrayOnlyServer.profiles,
      ),
    ];
    harness.repository.requestXrayClientResult = _xrayClientResult();
    final DevicesController notifier = harness.container.read(
      devicesControllerProvider.notifier,
    );
    await notifier.load();
    notifier.selectServer('free-0000abcd');
    notifier.selectProfile('vless-xhttp-tls');
    await notifier.connect(_deviceId);

    await Future<void>.delayed(interval * 20);

    expect(
      harness.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );
    expect(accounts.fetchAccountCalls, 0);
  });

  test('a link of your own connects as it is now, not as saved', () async {
    // A corrected link to the same server has the same code, and connected
    // with the deleted one's settings.
    final harness = _harness();
    addTearDown(harness.container.dispose);
    harness.repository.servers = <AvailableServer>[
      AvailableServer(
        code: 'free-imported',
        displayName: 'Mine',
        publicHost: '',
        profiles: _xrayOnlyServer.profiles,
      ),
    ];
    harness.repository.requestXrayClientResult = _xrayClientResult();
    await harness.container
        .read(xrayCredentialStoreProvider)
        .write(
          serverCode: 'free-imported',
          profileCode: 'vless-xhttp-tls',
          credential: _xrayClientResult(),
        );
    int askedBeforeStart = 0;
    harness.xrayTunnel.onConnect = () =>
        askedBeforeStart = harness.repository.requestXrayClientCalls;
    final DevicesController notifier = harness.container.read(
      devicesControllerProvider.notifier,
    );
    await notifier.load();
    notifier.selectServer('free-imported');
    notifier.selectProfile('vless-xhttp-tls');
    await notifier.connect(_deviceId);

    expect(askedBeforeStart, 1);
  });

  test('in the background nobody is asked; coming back asks once', () async {
    // Two API requests every 30 seconds kept the phone's radio awake all
    // night (35 minutes of it in 2.5 hours, measured).
    final FakeAccountRepository accounts = _accounts(account: _account());
    bool inFront = false;
    final List<void Function()> resumed = <void Function()>[];
    final harness = _harness(
      accessInterval: interval,
      accounts: accounts,
      appInFront: () => inFront,
      onResume: resumed,
    );
    addTearDown(harness.container.dispose);
    await connectXray(harness.container, harness.repository);

    await Future<void>.delayed(interval * 20);
    expect(accounts.fetchAccountCalls, 0);

    inFront = true;
    for (final void Function() callback in List.of(resumed)) {
      callback();
    }
    await Future<void>.delayed(interval * 4);
    expect(accounts.fetchAccountCalls, greaterThan(0));
  });

  test('a spent allowance stops the tunnel and says why', () async {
    // What the server does to a spent account leaves the tunnel carrying
    // nothing and the screen saying Protected, for as long as it lasts.
    await expectEnded(
      _accounts(
        account: _account(quotaBytes: 30 * 1024 * 1024, remainingBytes: 0),
      ),
      'Data limit reached',
    );
  });

  test('turning off a silent tunnel says when the account is why', () async {
    // The server stops answering a spent account, and on a computer the
    // app's question went into the same silence: asked once it is off.
    final FakeAccountRepository accounts = _accounts();
    bool carries = true;
    final harness = _harness(
      accounts: accounts,
      trafficInterval: interval,
      trafficRecheck: interval,
      tunnelCarries: (_, {bool slow = false}) async => carries,
    );
    addTearDown(harness.container.dispose);
    await connectXray(harness.container, harness.repository);
    carries = false;
    await _untilStall(harness.container, interval, TunnelStall.silent);
    accounts.account = _account(
      quotaBytes: 30 * 1024 * 1024,
      remainingBytes: 0,
    );

    await harness.container
        .read(devicesControllerProvider.notifier)
        .disconnect(_deviceId);
    await Future<void>.delayed(interval * 4);

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(state.tunnelEstablished, isFalse);
    expect(state.actionErrorMessage, contains('Data limit reached'));
  });

  test('an expired account stops the tunnel and says so', () async {
    await expectEnded(
      _accounts(
        account: _account(
          expiresAt: DateTime.now().subtract(const Duration(minutes: 1)),
        ),
      ),
      'Access has expired',
    );
  });

  test('a device that lost its access to the server stops', () async {
    // An expired server grant, an admin, or the server removing it: the
    // device is still on the account and no longer holds this server.
    await expectEnded(
      _accounts(devices: <AccountDevice>[_thisDevice(serverCodes: <String>[])]),
      'Your access to this server has ended',
    );
  });

  test('with the kill switch on, ended access is said and nothing is taken '
      'down', () async {
    final FakeAccountRepository accounts = _accounts(
      devices: <AccountDevice>[_thisDevice(serverCodes: <String>[])],
    );
    final harness = _harness(accessInterval: interval, accounts: accounts);
    addTearDown(harness.container.dispose);
    await _killSwitchOnAComputer(harness.container);
    await connectXray(harness.container, harness.repository);
    harness.tunnel.vpnOwner = VpnOwner.own;
    DevicesState state() => harness.container.read(devicesControllerProvider);
    for (int i = 0; i < 200 && state().actionErrorMessage == null; i++) {
      await Future<void>.delayed(interval);
    }

    // First as a revoked credential, which is not replaced either.
    expect(
      state().actionErrorMessage,
      contains('Your access to this server has ended'),
    );
    expect(state().tunnelEstablished, isTrue);
    expect(harness.xrayTunnel.connectCalls, 1);
    // Nor is its engine started again, should it die.
    expect(harness.xrayTunnel.forbidRestartCalls, greaterThan(0));
  });

  test('a revoked credential on a server still offered is replaced', () async {
    // A saved copy of a credential the server had revoked raised a working
    // tunnel, and "access ended" followed: the account
    // still had the server. Asked afresh, the server lists it again.
    final FakeAccountRepository accounts = _accounts(
      devices: <AccountDevice>[_thisDevice(serverCodes: <String>[])],
    );
    final harness = _harness(accessInterval: interval, accounts: accounts);
    addTearDown(harness.container.dispose);
    await connectXray(harness.container, harness.repository);
    harness.tunnel.vpnOwner = VpnOwner.own;
    final int asked = harness.repository.requestXrayClientCalls;

    for (int waited = 0; waited < 200; waited++) {
      if (harness.xrayTunnel.connectCalls >= 2) {
        break;
      }
      await Future<void>.delayed(interval);
    }
    accounts.devices = <AccountDevice>[_thisDevice()];
    await Future<void>.delayed(interval * 20);

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(harness.xrayTunnel.connectCalls, greaterThanOrEqualTo(2));
    expect(harness.repository.requestXrayClientCalls, greaterThan(asked));
    expect(state.tunnelEstablished, isTrue);
    expect(state.actionErrorMessage, isNull);
  });

  test(
    'a revoked credential takes the other saved ones of its server',
    () async {
      final FakeAccountRepository accounts = _accounts(
        devices: <AccountDevice>[_thisDevice(serverCodes: <String>[])],
      );
      final harness = _harness(accessInterval: interval, accounts: accounts);
      addTearDown(harness.container.dispose);
      AvailableProfile profile(String code) => AvailableProfile(
        code: code,
        displayName: code,
        protocolId: 'protocol-vless',
        protocolCode: 'vless',
        adBlock: false,
      );
      harness.repository.servers = <AvailableServer>[
        AvailableServer(
          code: 'ams-2',
          displayName: 'Amsterdam 2',
          publicHost: 'ams-2.example.test',
          profiles: <AvailableProfile>[
            profile('vless-xhttp-tls'),
            profile('vless-ws-tls'),
          ],
        ),
      ];
      harness.repository.requestXrayClientResult = _xrayClientResult();
      final XrayCredentialStore store = harness.container.read(
        xrayCredentialStoreProvider,
      );
      // A stale one for the protocol not in use, as from an earlier install.
      await store.write(
        serverCode: 'ams-2',
        profileCode: 'vless-ws-tls',
        credential: _xrayClientResult(),
      );
      final DevicesController notifier = harness.container.read(
        devicesControllerProvider.notifier,
      );
      await notifier.load();
      notifier.selectServer('ams-2');
      notifier.selectProfile('vless-xhttp-tls');
      await notifier.connect(_deviceId);
      harness.tunnel.vpnOwner = VpnOwner.own;

      for (int waited = 0; waited < 200; waited++) {
        if (harness.xrayTunnel.connectCalls >= 2) {
          break;
        }
        await Future<void>.delayed(interval);
      }
      accounts.devices = <AccountDevice>[_thisDevice()];

      expect(harness.xrayTunnel.connectCalls, greaterThanOrEqualTo(2));
      expect(
        await store.read(serverCode: 'ams-2', profileCode: 'vless-ws-tls'),
        isNull,
      );
    },
  );

  test('a device no longer on the account stops', () async {
    await expectEnded(
      _accounts(devices: <AccountDevice>[]),
      'Your access to this server has ended',
    );
  });

  test('a 401 while still signed in leaves the tunnel up', () async {
    // A refresh refused with a 429 or 503 once surfaced as this 401; the
    // session was fine, and the tunnel must stay.
    final FakeAccountRepository accounts = _accounts()
      ..accountError = const NebulaApiException(
        statusCode: 401,
        detail: 'Authentication required',
      );
    final harness = _harness(
      accessInterval: interval,
      accounts: accounts,
      stillSignedIn: true,
    );
    addTearDown(harness.container.dispose);
    await connectXray(harness.container, harness.repository);
    harness.tunnel.vpnOwner = VpnOwner.own;

    await Future<void>.delayed(interval * 20);

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(state.tunnelEstablished, isTrue);
    expect(harness.xrayTunnel.disconnectCalls, 0);
  });

  test(
    'a rejected session stops the tunnel without asking the server',
    () async {
      // Revoked or disabled: there is no session left to revoke anything with.
      final FakeAccountRepository accounts = _accounts()
        ..accountError = const NebulaApiException(
          statusCode: 401,
          detail: 'Authentication required',
        );
      final harness = _harness(accessInterval: interval, accounts: accounts);
      addTearDown(harness.container.dispose);
      await connectXray(harness.container, harness.repository);
      // What Android reports while this app's tunnel is up.
      harness.tunnel.vpnOwner = VpnOwner.own;

      final DevicesState state = await ended(harness.container);

      expect(state.tunnelEstablished, isFalse);
      expect(state.isConnected, isFalse);
      expect(harness.xrayTunnel.disconnectCalls, greaterThan(0));
      expect(harness.repository.revokeXrayClientCalls, 0);
      expect(state.actionErrorMessage, isNull);
    },
  );

  test('with no server, nobody is asked whether access has ended', () async {
    // A build that also carries a server's address would be told "not signed
    // in", and used to take the tunnel down for it.
    final FakeAccountRepository accounts = _accounts()
      ..accountError = const NebulaApiException(
        statusCode: 401,
        detail: 'Authentication required',
      );
    final harness = _harness(
      accessInterval: interval,
      accounts: accounts,
      freeMode: true,
    );
    addTearDown(harness.container.dispose);
    await connectXray(harness.container, harness.repository);
    harness.tunnel.vpnOwner = VpnOwner.own;

    await Future<void>.delayed(interval * 20);

    expect(
      harness.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );
    expect(harness.xrayTunnel.disconnectCalls, 0);
  });

  test('access with room left keeps the tunnel', () async {
    expect(
      await keptAfterSeveralChecks(
        _accounts(
          account: _account(quotaBytes: 30 * 1024 * 1024, remainingBytes: 1),
        ),
      ),
      isTrue,
    );
  });

  test('an unmetered, unexpired account keeps the tunnel', () async {
    expect(await keptAfterSeveralChecks(_accounts()), isTrue);
  });

  test('an answer that does not arrive keeps the tunnel', () async {
    // Offline, or the API busy. A tunnel is not stopped on an answer nobody
    // gave.
    final FakeAccountRepository accounts = _accounts()
      ..accountError = const NebulaConnectivityException('offline');
    expect(await keptAfterSeveralChecks(accounts), isTrue);
  });

  test('signing out disconnects first', () async {
    final harness = _harness(accounts: _accounts());
    addTearDown(harness.container.dispose);
    await connectXray(harness.container, harness.repository);

    await harness.container
        .read(devicesControllerProvider.notifier)
        .disconnectBeforeSignOut();

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(state.isConnected, isFalse);
    expect(harness.xrayTunnel.disconnectCalls, 1);
    // The server revokes every credential of the device on sign-out itself.
    expect(harness.repository.revokeXrayClientCalls, 0);
  });

  test('a session lost elsewhere only stops the tunnel', () async {
    final harness = _harness(accounts: _accounts());
    addTearDown(harness.container.dispose);
    await connectXray(harness.container, harness.repository);
    harness.tunnel.vpnOwner = VpnOwner.own;

    await harness.container
        .read(devicesControllerProvider.notifier)
        .endAfterSessionLost();

    final DevicesState state = harness.container.read(
      devicesControllerProvider,
    );
    expect(state.isConnected, isFalse);
    expect(state.tunnelEstablished, isFalse);
    expect(harness.xrayTunnel.disconnectCalls, greaterThan(0));
    expect(harness.repository.revokeXrayClientCalls, 0);
  });

  test('signing out while not connected does nothing', () async {
    final harness = _harness(accounts: _accounts());
    addTearDown(harness.container.dispose);

    await harness.container
        .read(devicesControllerProvider.notifier)
        .disconnectBeforeSignOut();
    await harness.container
        .read(devicesControllerProvider.notifier)
        .endAfterSessionLost();

    expect(harness.repository.revokeXrayClientCalls, 0);
    expect(harness.xrayTunnel.disconnectCalls, 0);
  });
}

void _cancelTests() {
  Future<void> until(bool Function() condition) async {
    for (int waited = 0; waited < 500 && !condition(); waited++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(condition(), isTrue, reason: 'never happened');
  }

  Future<DevicesController> ready(
    ProviderContainer container,
    FakeServerRepository repository, {
    required AvailableServer server,
    required String profile,
  }) async {
    repository.servers = <AvailableServer>[server];
    final DevicesController notifier = container.read(
      devicesControllerProvider.notifier,
    );
    await notifier.load();
    notifier.selectServer(server.code);
    notifier.selectProfile(profile);
    return notifier;
  }

  test('cancelling while the server is answering goes Off at once, and '
      'revokes what the server then issues', () async {
    final harness = _harness();
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await ready(
      harness.container,
      harness.repository,
      server: _xrayOnlyServer,
      profile: 'vless-xhttp-tls',
    );
    harness.repository.requestXrayClientResult = _xrayClientResult();
    final Completer<void> answer = Completer<void>();
    harness.repository.requestXrayClientGate = answer;

    final Future<void> connecting = notifier.connect(_deviceId);
    await until(() => harness.repository.requestXrayClientCalls == 1);
    expect(
      harness.container.read(devicesControllerProvider).isSubmitting,
      isTrue,
    );
    expect(notifier.canCancelConnect, isTrue);

    notifier.cancelConnect();
    // A tunnel start under way is told, not left to finish behind the screen.
    expect(harness.xrayTunnel.abandonCalls, 1);

    // Off straight away, not when the slow answer arrives.
    final DevicesState cancelled = harness.container.read(
      devicesControllerProvider,
    );
    expect(cancelled.isSubmitting, isFalse);
    expect(cancelled.isConnected, isFalse);
    expect(notifier.canCancelConnect, isFalse);

    answer.complete();
    await connecting;

    final DevicesState after = harness.container.read(
      devicesControllerProvider,
    );
    expect(after.isConnected, isFalse);
    expect(after.tunnelEstablished, isFalse);
    expect(after.actionErrorMessage, isNull);
    expect(harness.xrayTunnel.connectCalls, 0);
    // The client the server issued after all is not left live.
    expect(harness.repository.revokeXrayClientCalls, 1);
  });

  test('cancelling while waiting for the WireGuard handshake takes the tunnel '
      'down and revokes the peer, without the no-handshake message', () async {
    final harness = _harness();
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await ready(
      harness.container,
      harness.repository,
      server: _wireGuardOnlyServer,
      profile: 'wg-default',
    );
    harness.repository.requestPeerResult = _peerResult();
    harness.tunnel.handshake = false;
    final Completer<void> slowServer = Completer<void>();
    harness.tunnel.handshakeGate = slowServer;

    final Future<void> connecting = notifier.connect(_deviceId);
    await until(() => harness.tunnel.hasHandshakeCalls > 0);

    notifier.cancelConnect();
    expect(
      harness.container.read(devicesControllerProvider).isConnected,
      isFalse,
    );
    slowServer.complete();
    await connecting;

    final DevicesState after = harness.container.read(
      devicesControllerProvider,
    );
    expect(after.isConnected, isFalse);
    expect(after.actionErrorMessage, isNull);
    expect(harness.tunnel.connectCalls, 1);
    expect(harness.tunnel.disconnectCalls, greaterThan(0));
    expect(harness.repository.revokePeerCalls, 1);
    // Stood down at once rather than asking again for the whole wait.
    expect(harness.tunnel.hasHandshakeCalls, 1);
  });

  test('a request that fails after Cancel says nothing', () async {
    // The screen already says Off; an error about a connection nobody is
    // waiting for would read as a new problem.
    final harness = _harness();
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await ready(
      harness.container,
      harness.repository,
      server: _xrayOnlyServer,
      profile: 'vless-xhttp-tls',
    );
    harness.repository.requestXrayClientError =
        const NebulaConnectivityException('offline');
    final Completer<void> answer = Completer<void>();
    harness.repository.requestXrayClientGate = answer;

    final Future<void> connecting = notifier.connect(_deviceId);
    await until(() => harness.repository.requestXrayClientCalls == 1);
    notifier.cancelConnect();
    answer.complete();
    await connecting;

    final DevicesState after = harness.container.read(
      devicesControllerProvider,
    );
    expect(after.actionErrorMessage, isNull);
    expect(after.isSubmitting, isFalse);
    expect(harness.repository.revokeXrayClientCalls, 0);
  });

  test('connecting again straight after Cancel waits for the undo, and '
      'keeps the new connection', () async {
    final harness = _harness();
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await ready(
      harness.container,
      harness.repository,
      server: _xrayOnlyServer,
      profile: 'vless-xhttp-tls',
    );
    harness.repository.requestXrayClientResult = _xrayClientResult();
    final Completer<void> answer = Completer<void>();
    harness.repository.requestXrayClientGate = answer;

    final Future<void> first = notifier.connect(_deviceId);
    await until(() => harness.repository.requestXrayClientCalls == 1);
    notifier.cancelConnect();

    final Future<void> second = notifier.connect(_deviceId);
    expect(
      harness.container.read(devicesControllerProvider).isSubmitting,
      isTrue,
    );
    // Still waiting on the first attempt: nothing new was requested.
    expect(harness.repository.requestXrayClientCalls, 1);

    answer.complete();
    await first;
    await second;

    final DevicesState after = harness.container.read(
      devicesControllerProvider,
    );
    expect(harness.repository.revokeXrayClientCalls, 1);
    expect(harness.repository.requestXrayClientCalls, 2);
    expect(harness.xrayTunnel.connectCalls, 1);
    expect(after.isSubmitting, isFalse);
    expect(after.tunnelEstablished, isTrue);
  });

  test('cancelling while a failed try is taken down stays Off', () async {
    final harness = _harness(
      tunnelCarries: (_, {bool slow = false}) async => false,
    );
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await ready(
      harness.container,
      harness.repository,
      server: _xrayOnlyServer,
      profile: 'vless-xhttp-tls',
    );
    harness.repository.requestXrayClientResult = _xrayClientResult();
    final Completer<void> stopping = Completer<void>();
    harness.xrayTunnel.disconnectGate = stopping;

    final Future<void> connecting = notifier.connect(_deviceId);
    await until(() => harness.xrayTunnel.disconnectCalls == 1);
    notifier.cancelConnect();
    final List<DevicesState> shown = <DevicesState>[];
    harness.container.listen(
      devicesControllerProvider,
      (_, DevicesState now) => shown.add(now),
    );
    stopping.complete();
    await connecting;

    expect(shown.where((DevicesState s) => s.isSubmitting), isEmpty);
    final DevicesState after = harness.container.read(
      devicesControllerProvider,
    );
    expect(after.isConnected, isFalse);
    expect(after.actionErrorMessage, isNull);
  });

  test('cancelling keeps the credential the device already held', () async {
    Completer<bool>? answer;
    final harness = _harness(
      tunnelCarries: (_, {bool slow = false}) async =>
          await answer?.future ?? true,
    );
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await ready(
      harness.container,
      harness.repository,
      server: _xrayOnlyServer,
      profile: 'vless-xhttp-tls',
    );
    harness.repository.requestXrayClientResult = _xrayClientResult();
    await notifier.connect(_deviceId);
    await notifier.disconnect(_deviceId);

    answer = Completer<bool>();
    final Future<void> connecting = notifier.connect(_deviceId);
    await until(() => harness.xrayTunnel.connectCalls == 2);
    notifier.cancelConnect();
    answer.complete(true);
    await connecting;

    // The next connect may have no API to ask for another.
    expect(harness.repository.revokeXrayClientCalls, 0);
    expect(
      await harness.container
          .read(xrayCredentialStoreProvider)
          .read(serverCode: 'ams-2', profileCode: 'vless-xhttp-tls'),
      isNotNull,
    );
  });

  test('Disconnect in the notification ends a connect under way', () async {
    // Automatic: the first protocol carries nothing, and the second one,
    // tried after the tap, would have put the connection back.
    final Completer<void> tapped = Completer<void>();
    late final FakeXrayTunnelController xray;
    final harness = _harness(
      tunnelCarries: (_, {bool slow = false}) async {
        if (xray.connectCalls == 1) {
          await tapped.future;
          return false;
        }
        return true;
      },
    );
    xray = harness.xrayTunnel;
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await ready(
      harness.container,
      harness.repository,
      server: _manyXrayServer,
      profile: automaticProfileCode,
    );
    harness.repository.requestXrayClientResult = _xrayClientResult();

    final Future<void> connecting = notifier.connect(_deviceId);
    await until(() => harness.xrayTunnel.connectCalls == 1);
    final Future<void> disconnecting = notifier.disconnectFromNotification(
      _deviceId,
    );
    tapped.complete();
    await disconnecting;
    await connecting;

    expect(harness.xrayTunnel.connectCalls, 1);
    final DevicesState after = harness.container.read(
      devicesControllerProvider,
    );
    expect(after.isConnected, isFalse);
    expect(after.isSubmitting, isFalse);
  });

  test('a tunnel that could not be stopped is not shown as Off', () async {
    final harness = _harness();
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await ready(
      harness.container,
      harness.repository,
      server: _wireGuardOnlyServer,
      profile: 'wg-default',
    );
    harness.repository.requestPeerResult = _peerResult();
    await notifier.connect(_deviceId);
    const String refused = 'Windows VPN permission was not granted.';
    harness.tunnel.disconnectError = StateError(refused);

    await notifier.disconnect(_deviceId);

    DevicesState state = harness.container.read(devicesControllerProvider);
    expect(state.tunnelEstablished, isTrue);
    expect(state.isSubmitting, isFalse);
    expect(state.actionErrorMessage, refused);

    harness.tunnel.disconnectError = null;
    await notifier.disconnect(_deviceId);
    state = harness.container.read(devicesControllerProvider);
    expect(state.isConnected, isFalse);
  });

  test('a saved WireGuard peer that does not answer is kept while the server '
      'gives no other', () async {
    final harness = _harness();
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await ready(
      harness.container,
      harness.repository,
      server: _wireGuardOnlyServer,
      profile: 'wg-default',
    );
    harness.repository.requestPeerResult = _peerResult();
    await notifier.connect(_deviceId);
    await notifier.disconnect(_deviceId);

    // A network that blocks WireGuard and the API.
    harness.tunnel.handshake = false;
    harness.repository.requestPeerError = const NebulaConnectivityException(
      'offline',
    );
    await notifier.connect(_deviceId);
    expect(
      harness.container.read(devicesControllerProvider).isConnected,
      isFalse,
    );

    // Another that lets WireGuard through, the API still blocked.
    harness.tunnel.handshake = true;
    await notifier.connect(_deviceId);
    expect(
      harness.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );
  });

  test('a saved credential with a REALITY key the server changed is replaced '
      'in the same connect', () async {
    late final FakeXrayTunnelController xray;
    int stale = 0;
    final harness = _harness(
      tunnelCarries: (_, {bool slow = false}) async =>
          xray.connectCalls != stale,
    );
    xray = harness.xrayTunnel;
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await ready(
      harness.container,
      harness.repository,
      server: _xrayOnlyServer,
      profile: 'vless-xhttp-tls',
    );
    harness.repository.requestXrayClientResult = _xrayClientResult(
      realityKey: 'before',
    );
    await notifier.connect(_deviceId);
    await notifier.disconnect(_deviceId);
    harness.repository.requestXrayClientResult = _xrayClientResult(
      realityKey: 'after',
    );
    stale = 2;

    await notifier.connect(_deviceId);

    expect(harness.xrayTunnel.connectCalls, 3);
    expect(
      harness.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );
  });

  test('there is nothing to cancel when no connect is in flight', () async {
    final harness = _harness();
    addTearDown(harness.container.dispose);
    final DevicesController notifier = await ready(
      harness.container,
      harness.repository,
      server: _xrayOnlyServer,
      profile: 'vless-xhttp-tls',
    );
    harness.repository.requestXrayClientResult = _xrayClientResult();
    expect(notifier.canCancelConnect, isFalse);

    await notifier.connect(_deviceId);
    expect(notifier.canCancelConnect, isFalse);

    notifier.cancelConnect();
    final DevicesState after = harness.container.read(
      devicesControllerProvider,
    );
    expect(after.tunnelEstablished, isTrue);
    expect(harness.repository.revokeXrayClientCalls, 0);
  });
}

/// Tunnel failures, one condition per test, each driving the real
/// connect, fallback and protocol-test logic against [_HostileNetwork].
/// Conditions answered elsewhere: DNS poisoning and transparent DNS
/// interception (the leak test, test/core/diagnostics/leak_test_test.dart),
/// the API's own address blocked (test/core/network/route_fallback_test.dart),
/// a long connection reset mid-session (the traffic watch, "an Xray tunnel
/// that stops carrying traffic is brought back" above), and packet loss as
/// the person measures it (test/core/diagnostics/packet_loss_test.dart).
void _hostileNetworkTests() {
  Future<
    ({
      _HostileNetwork net,
      DevicesController notifier,
      ProviderContainer container,
      FakeServerRepository repository,
      FakeXrayTunnelController xray,
    })
  >
  setUp({
    _HostileNetwork? network,
    Future<bool> Function()? online,
    ServerReachCheck? reach,
    Future<bool> Function(LocalProxy?)? movesData,
    bool bulkMoves = false,
    List<Override> extra = const <Override>[],
  }) async {
    final _HostileNetwork net = network ?? _HostileNetwork();
    late final FakeXrayTunnelController xray;
    final harness = _harness(
      tunnelCarries: (_, {bool slow = false}) async =>
          net.carries(xray.lastConnectConfig),
      online: online,
      reach: reach,
      tunnelMovesData: movesData,
      tunnelMovesBulkData: (_) async => bulkMoves,
      extra: extra,
    );
    addTearDown(harness.container.dispose);
    xray = harness.xrayTunnel;
    xray.delayFor = (String config) => net.carries(config) ? 100 : -1;
    harness.repository.servers = <AvailableServer>[_ir1];
    harness.repository.requestXrayClientResultFor = _ir1Credential;
    harness.repository.requestXrayClientResult = _ir1Credential('');
    await harness.container.read(devicesControllerProvider.notifier).load();
    final DevicesController notifier = harness.container.read(
      devicesControllerProvider.notifier,
    );
    notifier.selectServer('ir-1');
    return (
      net: net,
      notifier: notifier,
      container: harness.container,
      repository: harness.repository,
      xray: xray,
    );
  }

  DevicesState stateOf(ProviderContainer container) =>
      container.read(devicesControllerProvider);

  test(
    'UDP blocked: Hysteria2 tests -1 and Automatic connects over TCP',
    () async {
      final setup = await setUp(network: _HostileNetwork()..udpBlocked = true);

      await setup.notifier.pingProtocols(_deviceId);
      final Map<String, ProtocolDelay> delays = stateOf(setup.container)
          .protocolDelays;
      expect(delays['hysteria2']?.outcome, DelayOutcome.failed);
      expect(delays['vless-tcp-tls']?.outcome, DelayOutcome.measured);
      expect(delays['vless-ws-tls']?.outcome, DelayOutcome.measured);

      await setup.notifier.connect(_deviceId);
      final DevicesState state = stateOf(setup.container);
      expect(state.tunnelEstablished, isTrue);
      expect(state.activeProfileCode, isNot('hysteria2'));
    },
  );

  test(
    'server address blocked: only the CDN route carries, and it is used',
    () async {
      final setup = await setUp(
        network: _HostileNetwork()..blocked.add('direct.example.test'),
        reach: (XrayClientResult c) async =>
            c.serverAddress == 'direct.example.test'
            ? ServerReach.unreachable
            : ServerReach.reachable,
      );

      await setup.notifier.connect(_deviceId);

      final DevicesState state = stateOf(setup.container);
      expect(state.tunnelEstablished, isTrue);
      expect(state.activeProfileCode, 'vless-ws-tls');
      // The server being unreachable is not any one protocol's fault, so
      // none is held back for it the next time.
      final Map<String, ProtocolHistory> history = setup.container
          .read(protocolHistoryStoreProvider)
          .forServer('ir-1');
      expect(history['vless-tcp-tls']?.failures ?? 0, 0);
    },
  );

  test(
    'SNI filtering: the CDN name is dropped and the direct route is used',
    () async {
      final setup = await setUp(
        network: _HostileNetwork()..blocked.add('cdn.example.test'),
      );

      await setup.notifier.connect(_deviceId);

      final DevicesState state = stateOf(setup.container);
      expect(state.tunnelEstablished, isTrue);
      expect(state.activeProfileCode, isNot('vless-ws-tls'));
    },
  );

  test('a blocked protocol is held back on the next connect', () async {
    // Blocked once, it is not the first thing tried again a minute later:
    // that would spend twenty seconds on what this network is blocking.
    final setup = await setUp(network: _HostileNetwork()..udpBlocked = true);

    await setup.notifier.connect(_deviceId);
    await setup.notifier.disconnect(_deviceId);
    final int before = setup.xray.connectCalls;
    await setup.notifier.connect(_deviceId);

    expect(setup.xray.connectCalls - before, 1);
    expect(stateOf(setup.container).activeProfileCode, isNot('hysteria2'));
  });

  test('it reads as connecting while Automatic tests, and can be cancelled '
      'there', () async {
    final setup = await setUp();
    final Completer<void> held = Completer<void>();
    setup.xray.holdFor = (_) => held.future;

    final Future<void> connecting = setup.notifier.connect(_deviceId);
    expect(stateOf(setup.container).isSubmitting, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(setup.xray.connectCalls, 0);
    expect(stateOf(setup.container).isSubmitting, isTrue);
    expect(setup.notifier.canCancelConnect, isTrue);

    setup.notifier.cancelConnect();
    expect(stateOf(setup.container).isSubmitting, isFalse);
    held.complete();
    await connecting;
    expect(setup.xray.connectCalls, 0);
    expect(stateOf(setup.container).isSubmitting, isFalse);
  });

  test('one protocol never answers its test: the connect goes on', () async {
    final setup = await setUp(network: _HostileNetwork()..udpBlocked = true);
    final Completer<void> never = Completer<void>();
    setup.xray.holdFor = (String config) =>
        config.contains('nebulaHysteriaConfig') ? never.future : null;

    final Stopwatch clock = Stopwatch()..start();
    await setup.notifier.connect(_deviceId);
    clock.stop();

    final DevicesState state = stateOf(setup.container);
    expect(state.tunnelEstablished, isTrue);
    expect(state.activeProfileCode, isNot('hysteria2'));
    expect(state.pinging, isFalse);
    expect(clock.elapsed, lessThan(const Duration(seconds: 4)));

    // The answer that comes after the test was ended changes nothing.
    never.complete();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(
      stateOf(setup.container).protocolDelays.containsKey('hysteria2'),
      isFalse,
    );
  });

  test('blocked on one network, tried first again on another', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final SharedPreferences preferences = await SharedPreferences.getInstance();
    final _ScannedDnsPlatform platform = _ScannedDnsPlatform()
      ..network = 'mobile-00101';
    final setup = await setUp(
      extra: <Override>[
        dnsTunnelResolversProvider.overrideWithValue(
          DnsTunnelResolvers(
            preferences,
            platform: platform,
            bundled: () async => '1.0.0.1\n',
            pollEvery: Duration.zero,
          ),
        ),
      ],
    );
    final ProtocolHistoryStore store = setup.container.read(
      protocolHistoryStoreProvider,
    );

    await setup.notifier.connect(_deviceId);
    final String used = stateOf(setup.container).activeProfileCode!;
    await setup.notifier.disconnect(_deviceId);

    expect(store.forServer('mobile-00101|ir-1')[used]?.successes, 1);
    platform.network = 'mobile-00102';
    final int tested = setup.xray.measuredConfigs.length;
    await setup.notifier.connect(_deviceId);
    // Another network: its own test, and its own record.
    expect(setup.xray.measuredConfigs.length, greaterThan(tested));
    expect(store.forServer('mobile-00102|ir-1'), isNotEmpty);
    expect(store.forServer('mobile-00101|ir-1')[used]?.successes, 1);
  });

  for (final bool udpBlocked in <bool>[false, true]) {
    test('direct is throttled, the CDN is fine: it is the CDN that is used '
        '(UDP blocked: $udpBlocked)', () async {
      late final FakeXrayTunnelController xray;
      final setup = await setUp(
        network: _HostileNetwork()..udpBlocked = udpBlocked,
        movesData: (_) async =>
            (xray.lastConnectConfig ?? '').contains('cdn.example.test'),
        bulkMoves: true,
      );
      xray = setup.xray;
      xray.delayFor = (String config) => !setup.net.carries(config)
          ? -1
          : config.contains('"cdn.example.test"')
          ? 400
          : 40;

      for (int i = 0; i < 2; i++) {
        await setup.notifier.connect(_deviceId);
        final DevicesState state = stateOf(setup.container);
        expect(state.tunnelEstablished, isTrue);
        expect(state.activeProfileCode, 'vless-ws-tls');
        await setup.notifier.disconnect(_deviceId);
      }
    });
  }

  test('a restart keeps what the last test on this network found, until the '
      'protocol it put first does not get through', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final SharedPreferences preferences = await SharedPreferences.getInstance();
    Future<
      ({
        _HostileNetwork net,
        DevicesController notifier,
        ProviderContainer container,
        FakeServerRepository repository,
        FakeXrayTunnelController xray,
      })
    >
    launch(ProtocolTest? kept, {String network = 'mobile-00101'}) async {
      final setup = await setUp(
        extra: <Override>[
          dnsTunnelResolversProvider.overrideWithValue(
            DnsTunnelResolvers(
              preferences,
              platform: _ScannedDnsPlatform()..network = network,
              bundled: () async => '1.0.0.1\n',
              pollEvery: Duration.zero,
            ),
          ),
        ],
      );
      await setup.container
          .read(protocolHistoryStoreProvider)
          .saveTest('mobile-00101|ir-1', kept);
      return setup;
    }

    ProtocolTest? keptBy(ProviderContainer container) =>
        container.read(protocolHistoryStoreProvider).test('mobile-00101|ir-1');

    final first = await launch(null);
    await first.notifier.connect(_deviceId);
    expect(first.xray.measuredConfigs, isNotEmpty);
    final ProtocolTest? kept = keptBy(first.container);
    expect(kept, isNotNull);

    final second = await launch(kept);
    await second.notifier.connect(_deviceId);
    expect(stateOf(second.container).tunnelEstablished, isTrue);
    expect(second.xray.measuredConfigs, isEmpty);
    expect(
      stateOf(second.container).activeProfileCode,
      stateOf(first.container).activeProfileCode,
    );

    // Tested through the tunnel that is up, everything answers: not kept.
    final connected = await launch(kept);
    await connected.notifier.connect(_deviceId);
    final int connects = connected.xray.connectCalls;
    await connected.container
        .read(protocolHistoryStoreProvider)
        .saveTest('mobile-00101|ir-1', null);
    await connected.notifier.pingProtocols(_deviceId);
    expect(keptBy(connected.container), isNull);
    expect(connected.xray.connectCalls, connects);

    // No key from the server is no word about the protocol.
    final keyless = await launch(null);
    keyless.repository.requestXrayClientResultFor = (String profile) =>
        profile == 'hysteria2' ? _ir1Credential(profile) : null;
    keyless.repository.requestXrayClientResult = null;
    await keyless.notifier.pingProtocols(_deviceId);
    expect(
      stateOf(keyless.container).protocolDelays.values
          .where((ProtocolDelay d) => d.outcome == DelayOutcome.failed),
      isNotEmpty,
    );
    expect(keptBy(keyless.container)?.results.keys, <String>['hysteria2']);

    // Another network, or too long ago: tested.
    final elsewhere = await launch(kept, network: 'mobile-00102');
    await elsewhere.notifier.connect(_deviceId);
    expect(elsewhere.xray.measuredConfigs, isNotEmpty);
    final later = await launch((
      at: kept!.at.subtract(const Duration(hours: 6)),
      results: kept.results,
    ));
    await later.notifier.connect(_deviceId);
    expect(later.xray.measuredConfigs, isNotEmpty);

    // Wrong about the first one: dropped, and the next connect tests.
    final wrong = await launch(kept);
    // In every config: everything is blocked.
    wrong.net.blocked.add('outbounds');
    await wrong.notifier.connect(_deviceId);
    expect(keptBy(wrong.container), isNull);
  });

  test('a speed measured by hand outlives the test before a connect', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final SharedPreferences preferences = await SharedPreferences.getInstance();
    final _ScannedDnsPlatform platform = _ScannedDnsPlatform()
      ..network = 'mobile-00101';
    final setup = await setUp(
      extra: <Override>[
        dnsTunnelResolversProvider.overrideWithValue(
          DnsTunnelResolvers(
            preferences,
            platform: platform,
            bundled: () async => '1.0.0.1\n',
            pollEvery: Duration.zero,
          ),
        ),
      ],
    );
    setup.xray.downloadFor = (_) => 25;
    await setup.notifier.pingProtocols(_deviceId);
    expect(stateOf(setup.container).protocolDelays['hysteria2']?.megabits, 25);
    // Its time is up, on the same network.
    setup.notifier.ageProtocolTest(const Duration(hours: 2));
    await setup.notifier.connect(_deviceId);
    expect(stateOf(setup.container).protocolDelays['hysteria2']?.megabits, 25);
  });

  // The number of ways to the server decides how many protocols it takes to
  // say it is the server's own line: the CDN is tried before settling.
  for (final (int protocols, int connects) in <(int, int)>[(2, 3), (3, 4)]) {
    test('half the data check fails on all $protocols protocols: it settles, '
        'and at once the next time', () async {
      final setup = await setUp(movesData: (_) async => false, bulkMoves: true);
      setup.repository.servers = <AvailableServer>[
        AvailableServer(
          code: _ir1.code,
          displayName: _ir1.displayName,
          publicHost: _ir1.publicHost,
          profiles: _ir1.profiles.take(protocols).toList(),
        ),
      ];
      await setup.notifier.load();

      await setup.notifier.connect(_deviceId);
      expect(stateOf(setup.container).tunnelEstablished, isTrue);
      // Each tried once, and the first of them brought back.
      expect(setup.xray.connectCalls, connects);
      // One key each, from the test: a protocol that moved data is not a
      // reason to ask the server for its key again. And the check every
      // finished connect makes.
      expect(setup.repository.requestXrayClientCalls, protocols + 1);

      await setup.notifier.disconnect(_deviceId);
      await setup.notifier.connect(_deviceId);
      expect(stateOf(setup.container).tunnelEstablished, isTrue);
      expect(setup.xray.connectCalls, connects + 2);
    });
  }

  test('everything blocked: it stops after four tries and says so', () async {
    final setup = await setUp(
      network: _HostileNetwork()
        ..udpBlocked = true
        ..blocked.addAll(<String>['direct.example.test', 'cdn.example.test']),
    );

    await setup.notifier.connect(_deviceId);

    final DevicesState state = stateOf(setup.container);
    expect(state.tunnelEstablished, isFalse);
    expect(setup.xray.connectCalls, lessThanOrEqualTo(4));
    expect(state.actionErrorMessage, isNotNull);
  });

  test(
    'random loss: a protocol lost on its first try is tested again',
    () async {
      final setup = await setUp(
        network: _HostileNetwork()..firstTryLost = true,
      );

      await setup.notifier.pingProtocols(_deviceId);

      final Map<String, ProtocolDelay> delays = stateOf(setup.container)
          .protocolDelays;
      for (final String code in <String>[
        'hysteria2',
        'vless-tcp-tls',
        'vless-ws-tls',
      ]) {
        expect(delays[code]?.outcome, DelayOutcome.measured, reason: code);
      }
    },
  );

  test(
    'offline: it says offline and counts nothing against any protocol',
    () async {
      final setup = await setUp(
        network: _HostileNetwork()
          ..blocked.addAll(<String>['direct.example.test', 'cdn.example.test']),
        online: () async => false,
      );

      await setup.notifier.connect(_deviceId);

      expect(
        stateOf(setup.container).actionErrorMessage,
        setup.container.read(appTextProvider).errorOffline,
      );
      final Map<String, ProtocolHistory> history = setup.container
          .read(protocolHistoryStoreProvider)
          .forServer('ir-1');
      expect(
        history.values.every((ProtocolHistory h) => h.failures == 0),
        isTrue,
      );
    },
  );

  test(
    'a blockpage or interception: the certificate is named, and counted',
    () async {
      final setup = await setUp(
        network: _HostileNetwork()..blocked.add('cdn.example.test'),
        reach: (XrayClientResult c) async =>
            c.serverAddress == 'cdn.example.test'
            ? ServerReach.certificateRejected
            : ServerReach.reachable,
      );
      setup.notifier.selectProfile('vless-ws-tls');

      await setup.notifier.connect(_deviceId);

      expect(
        stateOf(setup.container).actionErrorMessage,
        setup.container.read(appTextProvider).errorServerCertificate,
      );
      final Map<String, ProtocolHistory> history = setup.container
          .read(protocolHistoryStoreProvider)
          .forServer('ir-1');
      expect(history['vless-ws-tls']?.failures, 1);
    },
  );
}

/// Waits, a bounded while, for the connection to be turned off.
/// Waits for the screen to say [stall]; fails if it never does.
Future<void> _untilStall(
  ProviderContainer container,
  Duration interval,
  TunnelStall? stall,
) async {
  for (int waited = 0; waited < 400; waited++) {
    if (container.read(devicesControllerProvider).stall == stall) {
      return;
    }
    await Future<void>.delayed(interval);
  }
  fail('never read $stall');
}

Future<void> _untilOff(ProviderContainer container, Duration interval) async {
  for (int waited = 0; waited < 400; waited++) {
    if (!container.read(devicesControllerProvider).tunnelEstablished) {
      return;
    }
    await Future<void>.delayed(interval);
  }
}

void _dataCheckTests() {
  test('a page that never comes is not waited for once data moved', () async {
    final Stopwatch clock = Stopwatch()..start();
    final bool moves = await bothMove(
      bulk: Future<bool>.value(true),
      page: Completer<bool>().future,
      grace: const Duration(milliseconds: 50),
    );
    expect(moves, isFalse);
    expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
    expect(
      await bothMove(
        bulk: Future<bool>.delayed(
          const Duration(milliseconds: 100),
          () => true,
        ),
        page: Future<bool>.value(true),
        grace: const Duration(milliseconds: 50),
      ),
      isTrue,
    );
  });
}

void _fastestTests() {
  group('Fastest', () {
    AvailableServer server(String code, String name) => AvailableServer(
      code: code,
      displayName: name,
      publicHost: '$code.example.test',
      profiles: const <AvailableProfile>[
        AvailableProfile(
          code: 'vless-xhttp-tls',
          displayName: 'XHTTP',
          protocolId: 'p-1',
          protocolCode: 'vless',
          adBlock: false,
        ),
      ],
    );

    Future<void> seed(
      ProviderContainer container,
      Map<String, int> milliseconds,
    ) async => container
        .read(serverLatencyProvider.notifier)
        .seed(
          ServerLatencyState(
            results: <String, ServerLatency>{
              for (final MapEntry<String, int> e in milliseconds.entries)
                e.key: ServerLatency.reachable(e.value),
            },
            measuredAt: DateTime.now(),
            network: await networkFingerprint(),
          ),
        );

    test(
      'a server leaving the country beats a nearer one inside Iran',
      () async {
        late ProviderContainer container;
        String? current() =>
            container.read(devicesControllerProvider).selectedServerCode;
        final harness = _harness(
          tunnelCarries: (_, {bool slow = false}) async => true,
          // Inside Iran data moves but YouTube never answers.
          tunnelMovesData: (_) async => current() == 'de-1',
          tunnelMovesBulkData: (_) async => true,
        );
        container = harness.container;
        addTearDown(container.dispose);
        harness.repository.servers = <AvailableServer>[
          server('ir-1', 'Tehran'),
          server('de-1', 'Germany'),
        ];
        harness.repository.requestXrayClientResult = _xrayClientResult();
        final DevicesController notifier = container.read(
          devicesControllerProvider.notifier,
        );
        await notifier.load();
        notifier.chooseFastest();
        await seed(container, <String, int>{'ir-1': 20, 'de-1': 180});

        await notifier.connect(_deviceId);

        final DevicesState state = container.read(devicesControllerProvider);
        expect(state.tunnelEstablished, isTrue);
        expect(state.selectedServerCode, 'de-1');
        expect(state.autoServer, isTrue);
        expect(state.sitesMissing, isFalse);

        // Remembered on this network: the nearer one is not tried first
        // again.
        await notifier.disconnect(_deviceId);
        final int before = harness.xrayTunnel.connectCalls;
        await notifier.connect(_deviceId);
        expect(
          container.read(devicesControllerProvider).selectedServerCode,
          'de-1',
        );
        expect(harness.xrayTunnel.connectCalls - before, 1);
      },
    );

    group('compares by speed', () {
      AvailableServer mixed(String code) => AvailableServer(
        code: code,
        displayName: code,
        publicHost: '$code.example.test',
        profiles: <AvailableProfile>[
          ...server(code, code).profiles,
          const AvailableProfile(
            code: 'hysteria2',
            displayName: 'Hysteria2',
            protocolId: 'p-2',
            protocolCode: 'hysteria2',
            adBlock: false,
          ),
        ],
      );

      Future<
        ({
          DevicesController notifier,
          FakeXrayTunnelController xray,
          ProviderContainer container,
          _ScannedDnsPlatform platform,
        })
      >
      start(
        String network, {
        List<AvailableServer>? servers,
        Future<double?> Function()? inUse,
      }) async {
        SharedPreferences.setMockInitialValues(<String, Object>{});
        final SharedPreferences preferences =
            await SharedPreferences.getInstance();
        final _ScannedDnsPlatform platform = _ScannedDnsPlatform()
          ..network = network;
        final harness = _harness(
          tunnelCarries: (_, {bool slow = false}) async => true,
          extra: <Override>[
            if (inUse != null) ...<Override>[
              tunnelSpeedProvider.overrideWithValue((_) => inUse()),
              speedCheckAfterProvider.overrideWithValue((
                first: const Duration(milliseconds: 20),
                again: const Duration(milliseconds: 20),
              )),
            ],
            dnsTunnelResolversProvider.overrideWithValue(
              DnsTunnelResolvers(
                preferences,
                platform: platform,
                bundled: () async => '1.0.0.1\n',
                pollEvery: Duration.zero,
              ),
            ),
          ],
        );
        addTearDown(harness.container.dispose);
        harness.repository.servers =
            servers ??
            <AvailableServer>[server('near', 'Near'), server('far', 'Far')];
        harness.repository.requestXrayClientResultFor = (String profile) =>
            profile == 'hysteria2'
            ? _hysteriaClientResult()
            : _xrayClientResult(
                address:
                    '${harness.repository.lastXrayRequestedServerCode}.test',
              );
        // The near one answers a ping first and is slowed down.
        harness.xrayTunnel.downloadFor = (String config) =>
            config.contains('far.test') ? 20 : 0.6;
        final DevicesController notifier = harness.container.read(
          devicesControllerProvider.notifier,
        );
        await notifier.load();
        notifier.chooseFastest();
        await seed(harness.container, <String, int>{'near': 10, 'far': 200});
        return (
          notifier: notifier,
          xray: harness.xrayTunnel,
          container: harness.container,
          platform: platform,
        );
      }

      test('on Wi-Fi, once, and remembers it', () async {
        final t = await start('wifi');
        await t.notifier.connect(_deviceId);

        DevicesState state = t.container.read(devicesControllerProvider);
        expect(state.tunnelEstablished, isTrue);
        expect(state.selectedServerCode, 'far');
        expect(t.xray.downloadConfigs, hasLength(2));

        await t.notifier.disconnect(_deviceId);
        await t.notifier.connect(_deviceId);
        state = t.container.read(devicesControllerProvider);
        expect(state.selectedServerCode, 'far');
        expect(t.xray.downloadConfigs, hasLength(2));
      });

      test('the protocol, not only the server', () async {
        final t = await start(
          'wifi',
          servers: <AvailableServer>[mixed('near'), mixed('far')],
        );
        // XHTTP is what this device always used; Hysteria2 is the quick one,
        // and answers last.
        for (int i = 0; i < 30; i++) {
          await t.container
              .read(protocolHistoryStoreProvider)
              .record('far', 'vless-xhttp-tls', ProtocolOutcome.success);
        }
        t.xray.delayFor = (String config) =>
            config.contains('ams-3.example.test') ? 400 : 90;
        t.xray.downloadFor = (String config) =>
            config.contains('ams-3.example.test') ? 40 : 15;
        await t.notifier.connect(_deviceId);

        final DevicesState state = t.container.read(devicesControllerProvider);
        expect(state.tunnelEstablished, isTrue);
        expect(state.activeProfileCode, 'hysteria2');
      });

      test('again, when the quickest one is blocked since', () async {
        final t = await start(
          'wifi',
          servers: <AvailableServer>[mixed('near'), mixed('far')],
        );
        bool hysteria(String config) => config.contains('ams-3.example.test');
        t.xray.downloadFor = (String config) => hysteria(config) ? 40 : 15;
        await t.notifier.connect(_deviceId);
        String? picked() =>
            t.container.read(devicesControllerProvider).activeProfileCode;
        expect(picked(), 'hysteria2');
        await t.notifier.disconnect(_deviceId);

        // Asked, it stays silent: nothing connects through it any more.
        t.xray.holdFor = (String config) =>
            hysteria(config) ? Completer<void>().future : null;
        final int before = t.xray.connectCalls;
        await t.notifier.connect(_deviceId);

        expect(picked(), 'vless-xhttp-tls');
        expect(t.xray.connectCalls, before + 1);
      });

      test('the quickest protocol on every server', () async {
        const List<String> codes = <String>['vless-a', 'vless-b', 'vless-c'];
        final t = await start(
          'wifi',
          servers: <AvailableServer>[
            for (final String s in <String>['near', 'far'])
              AvailableServer(
                code: s,
                displayName: s,
                publicHost: '$s.example.test',
                profiles: <AvailableProfile>[
                  for (final String p in codes)
                    AvailableProfile(
                      code: p,
                      displayName: p,
                      protocolId: p,
                      protocolCode: 'vless',
                      adBlock: false,
                    ),
                ],
              ),
          ],
        );
        // The far one answers last on everything, and is the quick one.
        t.xray.delayFor = (String config) =>
            config.contains('far.test') ? 300 : 40;
        t.xray.downloadFor = (String config) =>
            config.contains('far.test') ? 30 : 9;
        await t.notifier.connect(_deviceId);

        expect(
          t.container.read(devicesControllerProvider).selectedServerCode,
          'far',
        );
      });

      test('one of each protocol before a second kind of one', () async {
        final AvailableServer near = AvailableServer(
          code: 'near',
          displayName: 'Near',
          publicHost: 'near.example.test',
          profiles: <AvailableProfile>[
            for (final String p in _kinds)
              AvailableProfile(
                code: p,
                displayName: p,
                protocolId: p,
                protocolCode: p == 'hysteria2' ? 'hysteria2' : 'vless',
                adBlock: false,
              ),
          ],
        );
        final t = await start('wifi', servers: <AvailableServer>[near]);
        // More kinds of VLESS than are measured, all held and all answering
        // before Hysteria2, the quick one.
        for (final String p in _kinds.where((String p) => p != 'hysteria2')) {
          await t.container
              .read(xrayCredentialStoreProvider)
              .write(
                serverCode: 'near',
                profileCode: p,
                credential: XrayClientResult(
                  clientId: p,
                  uuid: 'a1b2c3d4-0000-0000-0000-000000000000',
                  serverAddress: 'near.test',
                  port: 443,
                  sni: 'near.test',
                  transport: p,
                  transportSecurity: 'tls',
                  adBlock: false,
                  path: '/path',
                ),
              );
        }
        t.xray.delayFor = (String config) =>
            config.contains('ams-3.example.test') ? 900 : 30;
        t.xray.downloadFor = (String config) =>
            config.contains('ams-3.example.test') ? 40 : 15;
        await t.notifier.connect(_deviceId);

        expect(
          t.container.read(devicesControllerProvider).activeProfileCode,
          'hysteria2',
        );
      });

      test('Shadowsocks, where a download through it works', () async {
        final AvailableServer near = AvailableServer(
          code: 'near',
          displayName: 'Near',
          publicHost: 'near.example.test',
          profiles: <AvailableProfile>[
            ...server('near', 'Near').profiles,
            const AvailableProfile(
              code: 'shadowsocks-2022',
              displayName: 'Shadowsocks',
              protocolId: 'p-3',
              protocolCode: 'shadowsocks',
              adBlock: false,
            ),
          ],
        );
        for (final double through in <double>[30, 0]) {
          final t = await start('wifi', servers: <AvailableServer>[near]);
          await t.container
              .read(xrayCredentialStoreProvider)
              .write(
                serverCode: 'near',
                profileCode: 'shadowsocks-2022',
                credential: _xrayClientResult(address: 'ss.test'),
              );
          // Cut after a few KB: it answers and downloads nothing.
          t.xray.downloadFor = (String config) =>
              config.contains('ss.test') ? through : 12;
          await t.notifier.connect(_deviceId);

          final String? picked = t.container
              .read(devicesControllerProvider)
              .activeProfileCode;
          expect(picked == 'shadowsocks-2022', through > 0);
        }
      });

      test('not one that blocked sites do not open through', () async {
        final t = await start('wifi');
        t.xray
          ..downloadFor = ((String config) =>
              config.contains('near.test') ? 30 : 5)
          ..opensSitesFor = (String config) => !config.contains('near.test');
        await t.notifier.connect(_deviceId);

        expect(
          t.container.read(devicesControllerProvider).connectedServerCode,
          'far',
        );
      });

      test('without testing WARP, which Xray cannot dial', () async {
        final t = await start(
          'wifi',
          servers: <AvailableServer>[
            server('near', 'Near'),
            server(kWarpServerCode, 'WARP'),
          ],
        );
        await t.notifier.connect(_deviceId);

        // One key asked for, one answer waited for: the server's.
        expect(t.xray.measuredConfigs, hasLength(1));
      });

      test('without waiting for a download that stalls', () async {
        final t = await start('wifi');
        t.xray.holdDownloadFor = (String config) =>
            config.contains('near.test') ? Completer<void>().future : null;
        final Stopwatch watch = Stopwatch()..start();
        await t.notifier.connect(_deviceId);

        expect(
          t.container.read(devicesControllerProvider).connectedServerCode,
          'far',
        );
        expect(watch.elapsed, lessThan(const Duration(seconds: 7)));
      });

      test('links added by hand as well', () async {
        final t = await start(
          'wifi',
          servers: <AvailableServer>[
            server('near', 'Near'),
            AvailableServer(
              code: 'free-mine',
              displayName: 'Mine',
              publicHost: '',
              profiles: <AvailableProfile>[
                for (int i = 0; i < 60; i++)
                  AvailableProfile(
                    code: 'link-$i',
                    displayName: 'Link $i',
                    protocolId: 'link-$i',
                    protocolCode: 'vless',
                    adBlock: false,
                  ),
              ],
            ),
          ],
        );
        t.xray.downloadFor = (String config) =>
            config.contains('free-mine.test') ? 25 : 5;
        await t.notifier.connect(_deviceId);

        expect(
          t.container.read(devicesControllerProvider).selectedServerCode,
          'free-mine',
        );
        // A long list costs no more than a short one: three of them, on top
        // of the six downloads there are without.
        expect(t.xray.downloadConfigs.length, lessThanOrEqualTo(9));
        expect(
          t.xray.downloadConfigs.where((String c) => c.contains('free-mine')),
          hasLength(greaterThanOrEqualTo(3)),
        );
      });

      AvailableServer mine() => const AvailableServer(
        code: 'free-mine',
        displayName: 'Mine',
        publicHost: '',
        profiles: <AvailableProfile>[
          AvailableProfile(
            code: 'link-0',
            displayName: 'Link',
            protocolId: 'link-0',
            protocolCode: 'vless',
            adBlock: false,
          ),
        ],
      );

      for (final bool hangs in <bool>[false, true]) {
        test('a link blocked sites do not open through goes last '
            '(${hangs ? 'no answer' : 'refused'})', () async {
          final t = await start(
            'wifi',
            servers: <AvailableServer>[server('near', 'Near'), mine()],
          );
          bool own(String config) => config.contains('free-mine.test');
          t.xray.downloadFor = (String config) => own(config) ? 25 : 5;
          t.xray.opensSitesFor = (String config) => !own(config);
          if (hangs) {
            t.xray.holdSiteFor = (String config) =>
                own(config) ? Completer<void>().future : null;
          }
          await t.notifier.connect(_deviceId);

          expect(
            t.container.read(devicesControllerProvider).selectedServerCode,
            'near',
          );
          expect(t.xray.connectCalls, 1);
        });
      }

      test('a near tie goes to the quicker answer, asked first too', () async {
        final t = await start(
          'wifi',
          servers: <AvailableServer>[mixed('near'), mixed('far')],
        );
        bool hysteria(String config) => config.contains('ams-3.example.test');
        bool far(String config) => config.contains('far.test');
        t.xray.delayFor = (String config) => hysteria(config)
            ? 400
            : far(config)
            ? 60
            : 200;
        t.xray.downloadFor = (String config) => hysteria(config)
            ? 10
            : far(config)
            ? 9.3
            : 9.6;
        await t.notifier.connect(_deviceId);
        (String?, String?) picked() {
          final DevicesState s = t.container.read(devicesControllerProvider);
          return (s.selectedServerCode, s.activeProfileCode);
        }

        expect(picked(), ('far', 'vless-xhttp-tls'));
        await t.notifier.disconnect(_deviceId);
        t.xray.measuredConfigs.clear();
        await t.notifier.connect(_deviceId);

        expect(picked(), ('far', 'vless-xhttp-tls'));
        expect(t.xray.measuredConfigs.where(hysteria), isEmpty);
      });

      test('a near tie behind one that opens no blocked sites', () async {
        final t = await start(
          'wifi',
          servers: <AvailableServer>[
            server('shut', 'Shut'),
            server('near', 'Near'),
            server('far', 'Far'),
          ],
        );
        bool on(String config, String s) => config.contains('$s.test');
        t.xray.delayFor = (String config) => on(config, 'far') ? 60 : 200;
        t.xray.downloadFor = (String config) => on(config, 'shut')
            ? 40
            : on(config, 'far')
            ? 9.3
            : 9.6;
        t.xray.opensSitesFor = (String config) => !on(config, 'shut');
        String? picked() =>
            t.container.read(devicesControllerProvider).selectedServerCode;
        await t.notifier.connect(_deviceId);
        expect(picked(), 'far');

        await t.notifier.disconnect(_deviceId);
        t.xray.measuredConfigs.clear();
        await t.notifier.connect(_deviceId);
        expect(picked(), 'far');
        expect(t.xray.measuredConfigs, hasLength(1));
        expect(t.xray.measuredConfigs.single, contains('far.test'));
      });

      group('slow in use', () {
        // Hysteria2 measured 40, the others 15.
        Future<String?> nextPick(
          List<double?> readings, {
          void Function(_ScannedDnsPlatform platform)? meanwhile,
          int received = 0,
        }) async {
          int asked = 0;
          late final ({
            DevicesController notifier,
            FakeXrayTunnelController xray,
            ProviderContainer container,
            _ScannedDnsPlatform platform,
          })
          t;
          t = await start(
            'wifi',
            servers: <AvailableServer>[mixed('near'), server('far', 'Far')],
            inUse: () async {
              final double? reading =
                  readings[asked < readings.length
                      ? asked
                      : readings.length - 1];
              asked++;
              if (received > 0) {
                await Future<void>.delayed(const Duration(milliseconds: 50));
                (t.container.read(
                  tunnelControllerProvider,
                ) as FakeTunnelController).tunTraffic = TunnelTraffic(
                  rxBytes: received * asked,
                  txBytes: 0,
                );
              }
              meanwhile?.call(t.platform);
              return reading;
            },
          );
          t.xray.downloadFor = (String config) =>
              config.contains('ams-3.example.test') ? 40 : 15;
          await t.notifier.connect(_deviceId);
          expect(
            t.container.read(devicesControllerProvider).activeProfileCode,
            'hysteria2',
          );
          await Future<void>.delayed(const Duration(milliseconds: 300));
          expect(asked, greaterThan(0));
          // The one in use is left alone.
          expect(t.xray.connectCalls, 1);
          t.platform.network = 'wifi';
          await t.notifier.disconnect(_deviceId);
          await t.notifier.connect(_deviceId);
          return t.container.read(devicesControllerProvider).activeProfileCode;
        }

        test('twice, the next connect picks another', () async {
          expect(await nextPick(<double?>[1, 2]), 'vless-xhttp-tls');
        });

        test('once, or not told, changes nothing', () async {
          expect(await nextPick(<double?>[1, 38]), 'hysteria2');
          expect(await nextPick(<double?>[null]), 'hysteria2');
          expect(await nextPick(<double?>[25]), 'hysteria2');
        });

        test('while the apps download much, changes nothing', () async {
          expect(await nextPick(<double?>[1], received: 5000000), 'hysteria2');
        });

        test('on another network, changes nothing', () async {
          expect(
            await nextPick(<double?>[
              1,
            ], meanwhile: (p) => p.network = 'mobile-00101'),
            'hysteria2',
          );
        });
      });

      test('never on mobile data', () async {
        final t = await start('mobile-00101');
        await t.notifier.connect(_deviceId);

        expect(t.xray.downloadConfigs, isEmpty);
        expect(
          t.container.read(devicesControllerProvider).selectedServerCode,
          'near',
        );
      });
    });

    test('out of time, it leaves the other servers alone', () async {
      final harness = _harness(
        tunnelCarries: (_, {bool slow = false}) async => false,
        automaticBudget: Duration.zero,
      );
      final ProviderContainer container = harness.container;
      addTearDown(container.dispose);
      harness.repository.servers = <AvailableServer>[
        server('s-1', 'One'),
        server('s-2', 'Two'),
        server('s-3', 'Three'),
      ];
      harness.repository.requestXrayClientResult = _xrayClientResult();
      final DevicesController notifier = container.read(
        devicesControllerProvider.notifier,
      );
      await notifier.load();
      notifier.chooseFastest();
      await seed(container, <String, int>{'s-1': 10, 's-2': 20, 's-3': 30});

      await notifier.connect(_deviceId);

      final DevicesState state = container.read(devicesControllerProvider);
      expect(harness.xrayTunnel.connectCalls, 1);
      expect(state.selectedServerCode, 's-1');
      expect(state.automaticReport, contains('Tried: One: XHTTP.'));
      expect(state.automaticReport, contains('Two: XHTTP · Three: XHTTP'));
    });

    test('reaches every server before a second protocol on any', () async {
      final List<String> order = <String>[];
      late ProviderContainer container;
      final harness = _harness(
        tunnelCarries: (_, {bool slow = false}) async {
          final DevicesState now = container.read(devicesControllerProvider);
          final String at =
              '${now.selectedServerCode}/${now.activeProfileCode}';
          if (!order.contains(at)) {
            order.add(at);
          }
          return false;
        },
      );
      container = harness.container;
      addTearDown(container.dispose);
      harness.repository.servers = <AvailableServer>[
        for (final String code in <String>['s-1', 's-2', 's-3'])
          AvailableServer(
            code: code,
            displayName: code,
            publicHost: '$code.example.test',
            profiles: <AvailableProfile>[
              for (final String profile in <String>['vless-a', 'vless-b'])
                AvailableProfile(
                  code: profile,
                  displayName: profile,
                  protocolId: profile,
                  protocolCode: 'vless',
                  adBlock: false,
                ),
            ],
          ),
      ];
      harness.repository.requestXrayClientResult = _xrayClientResult();
      final DevicesController notifier = container.read(
        devicesControllerProvider.notifier,
      );
      await notifier.load();
      notifier.chooseFastest();
      await seed(container, <String, int>{'s-1': 10, 's-2': 200, 's-3': 400});

      await notifier.connect(_deviceId);

      expect(order, <String>[
        's-1/vless-a',
        's-2/vless-a',
        's-3/vless-a',
        's-1/vless-b',
        's-2/vless-b',
        's-3/vless-b',
      ]);
      expect(
        container.read(devicesControllerProvider).automaticReport,
        isNot(contains('Not tried')),
      );
    });

    test('a reconnect for a changed setting stays on the server in use; '
        'choosing a server by hand ends Fastest', () async {
      final InMemorySelectionStore selections = InMemorySelectionStore();
      final harness = _harness(selections: selections);
      final ProviderContainer container = harness.container;
      addTearDown(container.dispose);
      harness.repository.servers = <AvailableServer>[
        server('ir-1', 'Tehran'),
        server('de-1', 'Germany'),
      ];
      harness.repository.requestXrayClientResult = _xrayClientResult();
      final DevicesController notifier = container.read(
        devicesControllerProvider.notifier,
      );
      await notifier.load();
      notifier.chooseFastest();
      expect(selections.readAutoServer(), isTrue);
      await seed(container, <String, int>{'de-1': 20, 'ir-1': 180});
      await notifier.connect(_deviceId);
      expect(
        container.read(devicesControllerProvider).selectedServerCode,
        'de-1',
      );

      // Now Tehran would rank first; a settings reconnect must not move.
      await seed(container, <String, int>{'ir-1': 5, 'de-1': 400});
      await container
          .read(advancedSettingsControllerProvider.notifier)
          .setBlockAds(enabled: true);
      await pumpEventQueue(times: 50);
      final DevicesState after = container.read(devicesControllerProvider);
      expect(after.selectedServerCode, 'de-1');
      expect(after.tunnelEstablished, isTrue);

      notifier.selectServer('ir-1');
      expect(container.read(devicesControllerProvider).autoServer, isFalse);
      expect(selections.readAutoServer(), isFalse);
    });
  });
}

/// Automatic WARP through the controller: which routes a connect runs, what
/// it remembers, and that a later retry does not run the ladder again.
void _automaticWarpTests() {
  /// A free-mode device on Cloudflare WARP with no keys yet (Aether's two
  /// routes), every server name passing the handshake. [ran] gets each
  /// connect's carrier, read from the Aether arguments in its config.
  Future<
    ({
      ProviderContainer container,
      DevicesController notifier,
      FakeXrayTunnelController xray,
      List<String> ran,
    })
  >
  warp({
    required bool Function(String carrier) carries,
    Map<String, Object> stored = const <String, Object>{},
    bool Function()? moveRoute,
    bool Function(String config)? movesData,
    bool bulkMoves = false,
  }) async {
    SharedPreferences.setMockInitialValues(stored);
    final SharedPreferences preferences = await SharedPreferences.getInstance();
    final List<String> ran = <String>[];
    late final FakeXrayTunnelController xray;
    final harness = _harness(
      freeMode: true,
      servers: LocalServerRepository(
        store: InMemoryFreeLinkStore(<String>[]),
        offersWarp: () => 'Cloudflare WARP',
      ),
      moveRoute: moveRoute,
      tunnelMovesData: movesData == null
          ? null
          : (_) async => movesData(xray.lastConnectConfig ?? ''),
      tunnelMovesBulkData: (_) async => bulkMoves,
      tunnelCarries: (_, {bool slow = false}) async {
        final String config = xray.lastConnectConfig ?? '';
        final String carrier = config.contains('"--h3"')
            ? 'h3'
            : config.contains('"wg"')
            ? 'wg'
            : 'h2';
        if (ran.length < xray.connectCalls) {
          ran.add(carrier);
        }
        return carries(carrier);
      },
      extra: <Override>[
        warpIdentityReaderProvider.overrideWithValue((_) async => null),
        masqueSniKnockProvider.overrideWithValue((_, _, _) async => true),
        lastWarpRouteProvider.overrideWithValue(LastWarpRoute(preferences)),
      ],
    );
    xray = harness.xrayTunnel;
    addTearDown(harness.container.dispose);
    final DevicesController notifier = harness.container.read(
      devicesControllerProvider.notifier,
    );
    await notifier.load();
    notifier.selectServer(kWarpServerCode);
    return (
      container: harness.container,
      notifier: notifier,
      xray: xray,
      ran: ran,
    );
  }

  test('the next route when one carries nothing; the winner is kept', () async {
    final w = await warp(carries: (String carrier) => carrier == 'h2');

    await w.notifier.connect(freeDeviceId);

    expect(w.ran, <String>['h3', 'h2']);
    expect(
      w.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );
    expect(
      w.container.read(lastWarpRouteProvider).read(''),
      WarpRoute.aetherHttp2,
    );
  });

  test('a lost request is not waited out', () async {
    const Duration step = Duration(milliseconds: 20);
    int asked = 0;
    final Completer<bool> lost = Completer<bool>();
    expect(
      await askedAgain(
        () => ++asked == 1 ? lost.future : Future<bool>.value(true),
        step: step,
      ),
      isTrue,
    );
    expect(asked, 2);

    // The first answers: nothing else is asked.
    asked = 0;
    expect(await askedAgain(() async => ++asked == 1, step: step), isTrue);
    await Future<void>.delayed(step * 3);
    expect(asked, 1);

    // Nothing gets through: over when the first is, three requests at most.
    asked = 0;
    expect(
      await askedAgain(() {
        asked++;
        return Future<bool>.delayed(step * 5, () => false);
      }, step: step),
      isFalse,
    );
    expect(asked, 3);
  });

  test('one lost request does not give up a route that works', () async {
    int asked = 0;
    final w = await warp(carries: (_) => ++asked != 2);

    await w.notifier.connect(freeDeviceId);

    expect(w.ran, <String>['h3']);
    expect(w.xray.connectCalls, 1);
    expect(
      w.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );
  });

  test('a route that keeps losing the second request is given up', () async {
    int asked = 0;
    final w = await warp(
      carries: (String carrier) => carrier == 'h2' || (++asked).isOdd,
    );

    await w.notifier.connect(freeDeviceId);

    expect(w.ran, <String>['h3', 'h2']);
    expect(asked, 4);
  });

  test('answered then stalled: the next name on the same carrier', () async {
    // New installs over mobile data: HTTP/3 with www.cloudflare.com answered
    // two small requests and then stalled on data. Before, that moved on to
    // HTTP/2, which that network cuts, and the first connect ended Off.
    final w = await warp(
      carries: (_) => true,
      movesData: (String config) => !config.contains('"www.cloudflare.com"'),
    );

    await w.notifier.connect(freeDeviceId);

    expect(w.ran, <String>['h3', 'h3']);
    expect(
      w.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );
    expect(
      w.container.read(lastWarpRouteProvider).read(''),
      WarpRoute.aetherHttp3,
    );
  });

  test('data that moves but for one site is not a cut name', () async {
    final w = await warp(
      carries: (_) => true,
      movesData: (_) => false,
      bulkMoves: true,
    );

    await w.notifier.connect(freeDeviceId);

    // Neither the next name nor the next route: all of them leave through
    // Cloudflare, and this one carries data.
    expect(w.ran, <String>['h3']);
    expect(w.xray.connectCalls, 1);
    expect(
      w.container.read(devicesControllerProvider).tunnelEstablished,
      isTrue,
    );
  });

  test(
    'a win without Xray keeps what the last connect found of Xray',
    () async {
      // Before: an HTTP/2 win cleared the mark, so every other connect
      // tried Xray first again on a network where it carries nothing.
      final w = await warp(
        carries: (_) => true,
        stored: <String, Object>{
          'nebula.warp_route.': 'aetherHttp2',
          'nebula.warp_route..xray_failed': true,
        },
      );

      await w.notifier.connect(freeDeviceId);

      expect(w.ran, <String>['h2']);
      expect(
        w.container.read(lastWarpRouteProvider).xrayFailedAfter(''),
        isTrue,
      );
    },
  );

  group('testing one route', () {
    Map<String, Object?> saved(SharedPreferences p) => <String, Object?>{
      for (final String key in p.getKeys()) key: p.get(key),
    };

    test('runs only that route, from Manual too, and saves nothing', () async {
      final w = await warp(carries: (String carrier) => carrier == 'wg');
      await w.container
          .read(advancedSettingsControllerProvider.notifier)
          .setWarp(
            WarpSettings.defaults.copyWith(
              auto: false,
              protocol: WarpProtocol.masqueInMasque,
            ),
          );
      final SharedPreferences preferences =
          await SharedPreferences.getInstance();
      final Map<String, Object?> before = saved(preferences);
      final DevicesState was = w.container.read(devicesControllerProvider);
      final WarpSettings warpWas = w.container
          .read(advancedSettingsControllerProvider)
          .warp;

      final up = await w.notifier.tryWarpRoute(
        freeDeviceId,
        WarpRoute.aetherWireguard,
        () async =>
            w.container.read(devicesControllerProvider).tunnelEstablished,
      );
      expect((up?.up, up?.measured), (true, true));
      expect(w.ran, <String>['wg']);

      final failed = await w.notifier.tryWarpRoute(
        freeDeviceId,
        WarpRoute.aetherHttp3,
        () async => true,
      );
      expect((failed?.up, failed?.stalled), (false, false));
      expect(w.ran.toSet(), <String>{'wg', 'h3'});

      final DevicesState now = w.container.read(devicesControllerProvider);
      expect(now.isConnected, isFalse);
      expect(
        (now.selectedServerCode, now.selectedProfileCode, now.autoServer),
        (was.selectedServerCode, was.selectedProfileCode, was.autoServer),
      );
      expect(now.actionErrorMessage, was.actionErrorMessage);
      expect(now.automaticReport ?? '', was.automaticReport ?? '');
      expect(
        w.container.read(advancedSettingsControllerProvider).warp,
        warpWas,
      );
      expect(saved(preferences), before);
      expect(
        w.container
            .read(protocolHistoryStoreProvider)
            .forServer(kWarpServerCode),
        isEmpty,
      );
    });

    test('WireGuard that fails is not answered for by HTTP/2', () async {
      final w = await warp(carries: (String carrier) => carrier == 'h2');

      final tried = await w.notifier.tryWarpRoute(
        freeDeviceId,
        WarpRoute.aetherWireguard,
        () async => true,
      );

      expect(tried?.up, isFalse);
      expect(w.ran, <String>['wg']);
    });

    test('answered and lost the data; the working name is reported', () async {
      final lost = await warp(carries: (_) => true, movesData: (_) => false);
      final tried = await lost.notifier.tryWarpRoute(
        freeDeviceId,
        WarpRoute.aetherHttp3,
        () async => true,
      );
      expect((tried?.up, tried?.stalled), (false, true));

      final w = await warp(
        carries: (_) => true,
        movesData: (String config) => !config.contains('"www.cloudflare.com"'),
      );
      final named = await w.notifier.tryWarpRoute(
        freeDeviceId,
        WarpRoute.aetherHttp3,
        () async => true,
      );
      expect(named?.up, isTrue);
      expect(named?.sni, isNot(anyOf(isNull, 'www.cloudflare.com')));
      expect(
        w.container.read(advancedSettingsControllerProvider).warp.masqueSni,
        WarpSettings.defaults.masqueSni,
      );
    });

    test('stopped while measuring: off at once, and no result', () async {
      final w = await warp(carries: (_) => true);
      final Completer<bool> measuring = Completer<bool>();
      final Completer<void> started = Completer<void>();
      final trying = w.notifier.tryWarpRoute(
        freeDeviceId,
        WarpRoute.aetherHttp2,
        () {
          started.complete();
          return measuring.future;
        },
      );
      await started.future;
      await w.notifier.stopWarpTry(freeDeviceId);
      expect(w.container.read(devicesControllerProvider).isConnected, isFalse);
      measuring.complete(true);
      expect(await trying, isNull);

      // The next connect is an ordinary one again.
      await w.notifier.connect(freeDeviceId);
      expect(w.container.read(lastWarpRouteProvider).read(''), isNotNull);
    });
  });

  test('ends after the last route and name', () async {
    // Nothing carries: the three routes, then the four other names over
    // HTTP/2. No try over the API's next route: WARP does not come from it.
    int moves = 0;
    final w = await warp(carries: (_) => false, moveRoute: () => moves++ == 0);

    await w.notifier.connect(freeDeviceId);

    expect(w.ran, <String>['h3', 'h2', 'wg', 'h2', 'h2', 'h2', 'h2']);
    final DevicesState state = w.container.read(devicesControllerProvider);
    expect(state.tunnelEstablished, isFalse);
    expect(state.automaticReport, 'Tried: HTTP/3, HTTP/2, WireGuard.');
  });
}

/// A resolver test that finds the one bundled resolver working at once.
class _ScannedDnsPlatform implements DnsTunnelPlatform {
  String network = 'wifi';

  @override
  Future<String> networkKey() async => network;

  @override
  Future<List<bool>> inIran(List<String> addresses) async =>
      addresses.map((_) => false).toList();

  @override
  Future<void> startScan(
    String config,
    String resolvers,
    int stopAfter,
  ) async {}

  @override
  Future<DnsTunnelScanProgress> scanProgress() async =>
      const DnsTunnelScanProgress(
        tested: 1,
        total: 1,
        valid: <String>['1.0.0.1'],
        seen: <String>['1.0.0.1'],
        done: true,
      );

  @override
  Future<void> stopScan() async {}
}
