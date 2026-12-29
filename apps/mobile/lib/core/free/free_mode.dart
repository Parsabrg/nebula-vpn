import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../network/dns_tunnel_engine.dart';
import '../servers/dns_tunnel_link.dart';
import '../servers/profile_link.dart';
import '../servers/server_repository.dart';
import '../servers/wireguard_link.dart';
import '../servers/xray_json.dart';
import '../storage/device_id_store.dart';
import '../storage/storage_providers.dart';
import '../xray/xray_config.dart';
import 'subscriptions.dart';

/// Using the app with no Nebula server: connections come from links and
/// subscriptions -- the free_sub subscription every free user starts with,
/// and any the person adds -- and stay on this device. There is no account,
/// and no server is told anything.

/// What the controller is given where a signed-in device has its id. Nothing
/// answers to it.
const String freeDeviceId = 'free';

typedef FreeProfile = ({
  String code,
  String name,
  String link,
  XrayClientResult client,

  /// The subscriptions it came from, by address -- not by name, which the
  /// person can change; empty for one added by hand.
  List<String> sources,
});

/// The links somebody added. Secure storage: each carries the UUID that
/// admits to its relay.
abstract interface class FreeLinkStore {
  Future<List<String>> read();
  Future<void> write(List<String> links);
}

class FlutterSecureFreeLinkStore implements FreeLinkStore {
  FlutterSecureFreeLinkStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  static const String _key = 'nebula.free_links';

  final FlutterSecureStorage _storage;

  /// As in [FlutterSecureSubscriptionStore]: the last read failed, and a
  /// write would lose the links it could not see.
  bool _unread = false;

  @override
  Future<List<String>> read() async {
    final String? stored;
    try {
      stored = await _storage.read(key: _key);
      _unread = false;
    } on Object {
      _unread = true;
      return const <String>[];
    }
    try {
      return stored == null
          ? const <String>[]
          : (jsonDecode(stored) as List<Object?>).whereType<String>().toList();
    } on Object {
      return const <String>[];
    }
  }

  @override
  Future<void> write(List<String> links) async {
    if (_unread) {
      throw StateError('The saved links cannot be read.');
    }
    await _storage.write(key: _key, value: jsonEncode(links));
    linksVersion++;
  }
}

class InMemoryFreeLinkStore implements FreeLinkStore {
  InMemoryFreeLinkStore([List<String> links = const <String>[]])
    : _links = <String>[...links];

  List<String> _links;

  @override
  Future<List<String>> read() async => <String>[..._links];

  @override
  Future<void> write(List<String> links) async {
    linksVersion++;
    _links = <String>[...links];
  }
}

final freeLinkStoreProvider = Provider<FreeLinkStore>(
  (Ref ref) => FlutterSecureFreeLinkStore(),
);

/// Cloudflare WARP, offered on every device: it needs no server of ours.
/// A `free-` code, so a signed-in device sends it here too.
const String kWarpServerCode = 'free-warp';

/// WARP's one choice. Its connection is Aether's; the Xray config dials it.
const XrayClientResult warpClient = XrayClientResult(
  clientId: 'warp',
  uuid: '',
  serverAddress: '127.0.0.1',
  port: 0,
  sni: '',
  transport: kWarpTransport,
  transportSecurity: 'none',
  adBlock: false,
);

/// Whether [serverCode] is one of this device's own links rather than a
/// server's: those have no account behind them to ask about access.
bool isOwnLinkCode(String? serverCode) =>
    serverCode != null && serverCode.startsWith('free-');

/// A code that stays the same for the same link, so the choice made last
/// time and the credential saved for it are found again.
String _codeFor(String link, {String prefix = 'free-'}) {
  int hash = 0x811c9dc5;
  for (final int unit in link.codeUnits) {
    hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
  }
  return '$prefix${hash.toRadixString(16).padLeft(8, '0')}';
}

/// Where a link connects, and as whom: what its code is made from.
String _connectionKey(XrayClientResult c) => <Object?>[
  c.protocol,
  c.uuid,
  c.password,
  c.method,
  c.flow,
  c.transportSecurity,
  c.realityPublicKey,
  c.realityShortId,
  c.serverAddress.toLowerCase(),
  c.port,
  c.sni.toLowerCase(),
  c.transport,
  c.path,
  c.serviceName,
].join('|');

/// How it gets there. Two links to one server that differ here are two
/// connections: one may get through where the other is blocked.
String _mannerKey(XrayClientResult c) => <Object?>[
  c.encryption,
  c.obfsPassword,
  c.obfsType,
  c.obfsPacketSize,
  c.portHop,
  c.echConfigList,
  c.finalMask,
  c.httpDisguise,
  // Only where there is one: every other link keeps the code it had.
  ?c.linkExtras,
  ?c.wireGuard,
  ?c.dnsTunnel,
].join('|');

/// What two links listed as one connection have in common; null for a link
/// this app cannot connect with.
String? _listKey(String link) {
  final XrayClientResult? c = parseLink(link)?.client;
  return c == null ? null : '${_connectionKey(c)}|${_mannerKey(c)}';
}

/// Every usable profile: the person's own, then their subscriptions'. A link
/// that no longer reads is left out rather than offered and failed, and one
/// already listed under another name only adds its subscription to the first
/// one's sources.
List<FreeProfile> freeProfilesFrom({
  required List<String> added,
  List<Subscription> subscribed = const <Subscription>[],
}) {
  final Map<String, int> byKey = <String, int>{};
  final Set<String> coded = <String>{};
  final List<FreeProfile> profiles = <FreeProfile>[];
  void take(String raw, {Subscription? from}) {
    final String link = raw.trim();
    final String? source = from?.url;
    final ImportedProfile? profile = parseLink(link);
    if (profile == null || from?.lists(profile.name) == false) {
      return;
    }
    final String connection = _connectionKey(profile.client);
    final String key = '$connection|${_mannerKey(profile.client)}';
    final int? at = byKey[key];
    if (at != null) {
      final FreeProfile first = profiles[at];
      // One added by hand stays the person's own, listed under Your links,
      // when a subscription has it too.
      if (source != null &&
          first.sources.isNotEmpty &&
          !first.sources.contains(source)) {
        profiles[at] = (
          code: first.code,
          name: first.name,
          link: first.link,
          client: first.client,
          sources: <String>[...first.sources, source],
        );
      }
      return;
    }
    byKey[key] = profiles.length;
    profiles.add((
      // The first to a server keeps the code from before its manner counted,
      // so a choice made in it is found again.
      code: _codeFor(
        coded.add(connection) ? connection : key,
        prefix: profile.client.dnsTunnel == null
            ? 'free-'
            : kOwnDnsTunnelCodePrefix,
      ),
      name: profile.name,
      link: link,
      client: profile.client,
      sources: <String>[?source],
    ));
  }

  for (final String link in added) {
    take(link);
  }
  for (final Subscription subscription in subscribed) {
    if (subscription.off) {
      continue;
    }
    for (final String link in subscription.links) {
      take(link, from: subscription);
    }
  }
  return profiles;
}

/// What was stored when the app started, read in `main()` beside the
/// pairing. Overridden there; nothing stored reads as a server being used.
final storedFreeModeProvider = Provider<bool>((Ref ref) => false);

const String freeModeKey = 'nebula.free_mode';

/// Whether the app is being used without a server.
final freeModeProvider = NotifierProvider<FreeModeNotifier, bool>(
  FreeModeNotifier.new,
);

class FreeModeNotifier extends Notifier<bool> {
  @override
  bool build() => ref.read(storedFreeModeProvider);

  Future<void> enter() async {
    await ref.read(sharedPreferencesProvider).setBool(freeModeKey, true);
    // The screens hand the controller this device's id; with no server there
    // is none, and one left by an earlier sign-in is as good as any.
    final DeviceIdStore deviceId = ref.read(deviceIdStoreProvider);
    if (deviceId.read() == null) {
      await deviceId.write(freeDeviceId);
    }
    state = true;
  }

  /// Back to the door. The caller disconnects first.
  Future<void> leave() async {
    await ref.read(sharedPreferencesProvider).setBool(freeModeKey, false);
    final DeviceIdStore deviceId = ref.read(deviceIdStoreProvider);
    if (deviceId.read() == freeDeviceId) {
      await deviceId.clear();
    }
    state = false;
  }
}

/// The list the free screen shows and edits.
final freeProfilesProvider =
    AsyncNotifierProvider<FreeProfilesNotifier, List<FreeProfile>>(
      FreeProfilesNotifier.new,
    );

class FreeProfilesNotifier extends AsyncNotifier<List<FreeProfile>> {
  @override
  Future<List<FreeProfile>> build() async => freeProfilesFrom(
    added: await ref.watch(freeLinkStoreProvider).read(),
    subscribed: await ref.watch(subscriptionsProvider.future),
  );

  /// Adds what [pasted] holds: one link, or several on their own lines or
  /// separated by spaces, as v2rayNG and others copy them. False when none
  /// is one this app can connect with, so the field can say so; the ones it
  /// cannot read among others are left out. One already listed is left as
  /// it was.
  Future<bool> add(String pasted) async {
    // An Xray JSON config, as v2rayN and v2rayNG export one, is kept as the
    // links its outbounds amount to.
    final List<String> wanted = <String>[
      for (final String part
          in looksLikeWireGuardConfig(pasted)
              ? <String>[?linkFromWireGuardConfig(pasted)]
              : looksLikeXrayJson(pasted)
              ? linksFromXrayJson(pasted)
              : pasted.split(RegExp(r'\s+')))
        if (part.isNotEmpty && parseLink(part) != null) part,
    ];
    if (wanted.isEmpty) {
      return false;
    }
    final FreeLinkStore store = ref.read(freeLinkStoreProvider);
    final List<String> links = await store.read();
    final List<String> added = <String>[
      for (final String link in wanted.toSet())
        if (!links.contains(link)) link,
    ];
    if (added.isNotEmpty) {
      await store.write(<String>[...links, ...added]);
      ref.invalidateSelf();
      await future;
    }
    return true;
  }

  /// Whether a link added by hand, other than [besides], connects to the same
  /// place in the same way: two are listed as one, so the second would seem
  /// not to be saved.
  Future<bool> has(String link, {String? besides}) async {
    final String? wanted = _listKey(link);
    return wanted != (besides == null ? null : _listKey(besides)) &&
        (await ref.read(freeLinkStoreProvider).read()).any(
          (String kept) => _listKey(kept) == wanted,
        );
  }

  /// Puts [link] in the place of [old], or adds it without one. Its new code,
  /// which is made from what it connects to; null when this app cannot
  /// connect with it.
  Future<String?> save(String link, {String? old}) async {
    final String wanted = link.trim();
    final String? key = _listKey(wanted);
    if (key == null) {
      return null;
    }
    final FreeLinkStore store = ref.read(freeLinkStoreProvider);
    final List<String> links = await store.read();
    // Others that are the same connection under another name were never
    // listed; left in place, they would appear once this one changes.
    final String? oldKey = old == null ? null : _listKey(old);
    final int at = oldKey == null
        ? -1
        : links.indexWhere((String kept) => _listKey(kept) == oldKey);
    await store.write(<String>[
      for (final (int i, String kept) in links.indexed)
        if (i == at) wanted else if (at < 0 || _listKey(kept) != oldKey) kept,
      if (at < 0) wanted,
    ]);
    ref.invalidateSelf();
    for (final FreeProfile p in await future) {
      if (_listKey(p.link) == key) {
        return p.code;
      }
    }
    return null;
  }

  /// Removes the links added by hand with these codes (as listed).
  Future<void> removeCodes(Set<String> codes) async {
    final Set<String> links = <String>{
      for (final FreeProfile p in await future)
        if (codes.contains(p.code) && p.sources.isEmpty) p.link,
    };
    final FreeLinkStore store = ref.read(freeLinkStoreProvider);
    await store.write(<String>[
      for (final String kept in await store.read())
        if (!links.contains(kept.trim())) kept,
    ]);
    ref.invalidateSelf();
    await future;
  }

  /// Removes a link added by hand. One from a subscription comes back with
  /// its next refresh; the subscription is what is removed instead.
  Future<void> remove(String link) async {
    final FreeLinkStore store = ref.read(freeLinkStoreProvider);
    await store.write(<String>[
      for (final String kept in await store.read())
        if (kept != link) kept,
    ]);
    ref.invalidateSelf();
    await future;
  }
}

/// The server list and the credentials, from this device instead of a
/// server: each link is a "server" with the one profile it describes.
class LocalServerRepository implements ServerRepository {
  LocalServerRepository({
    required this.store,
    SubscriptionStore? subscriptions,
    this.importedName,
    this.offersWarp,
  }) : subscriptions = subscriptions ?? InMemorySubscriptionStore();

  final FreeLinkStore store;
  final SubscriptionStore subscriptions;

  /// When set, the links are listed as groups -- the links added by hand
  /// (named this), and one per subscription -- each with its links as its
  /// choices, rather than a server per link: a subscription of 122 links
  /// buried everything else. Null only where a test wants a server per link.
  final String Function()? importedName;

  /// Whether Cloudflare WARP is listed, and under what name. Null leaves it
  /// out (tests that list links only).
  final String? Function()? offersWarp;

  List<AvailableServer> _warp() {
    final String? name = offersWarp?.call();
    return name == null
        ? const <AvailableServer>[]
        : <AvailableServer>[
            AvailableServer(
              code: kWarpServerCode,
              displayName: name,
              publicHost: '',
              profiles: const <AvailableProfile>[
                AvailableProfile(
                  code: kWarpTransport,
                  displayName: 'WARP',
                  protocolId: kWarpTransport,
                  protocolCode: kWarpTransport,
                  adBlock: false,
                ),
              ],
            ),
          ];
  }

  /// The code of the group holding the links added by hand.
  static const String importedCode = 'free-imported';

  /// The code of a subscription's group. From its address, so renaming it keeps the choice made in it and the
  /// record of its links.
  static String subscriptionCode(String url) =>
      'free-sub-${_codeFor(url).substring(5)}';

  /// Read once until a link or a subscription is written: testing a group
  /// of a hundred links read secure storage and parsed every list once per
  /// link, and took minutes.
  Future<List<FreeProfile>> _profiles() {
    if (_read == null || _readVersion != linksVersion) {
      _readVersion = linksVersion;
      _read = _load();
    }
    return _read!;
  }

  Future<List<FreeProfile>> _load() async {
    final List<Subscription> subscribed = await subscriptions.read();
    _names = <String, String>{
      for (final Subscription s in subscribed) s.url: s.name,
    };
    return freeProfilesFrom(added: await store.read(), subscribed: subscribed);
  }

  /// Each subscription's name now, by address.
  Map<String, String> _names = const <String, String>{};

  Future<List<FreeProfile>>? _read;
  int? _readVersion;

  static String profileCodeOf(XrayClientResult client) =>
      client.transport == 'hysteria'
      ? 'hysteria2'
      : '${client.protocol}-${client.transport}-${client.transportSecurity}';

  static String displayNameOf(XrayClientResult client) {
    if (client.transport == 'hysteria') {
      return 'Hysteria2';
    }
    final String protocol = switch (client.protocol) {
      'trojan' => 'Trojan',
      'shadowsocks' => 'Shadowsocks',
      'vmess' => 'VMess',
      kOwnWireGuard => 'WireGuard',
      kOwnDnsTunnel => 'DNS tunnel',
      _ => 'VLESS',
    };
    if (client.protocol == 'shadowsocks' || client.ownDial) {
      return protocol;
    }
    final String transport = switch (client.transport) {
      'websocket' => 'WebSocket',
      'grpc' => 'gRPC',
      'xhttp' => 'XHTTP',
      _ => client.transportSecurity == 'reality' ? 'REALITY' : 'TCP',
    };
    return '$protocol $transport';
  }

  @override
  Future<List<AvailableServer>> listAvailableServers() async {
    final List<FreeProfile> profiles = await _profiles();
    if (importedName == null) {
      return <AvailableServer>[..._warp(), ..._onePerLink(profiles)];
    }
    final String imported = importedName!();
    AvailableProfile choice(FreeProfile profile) => AvailableProfile(
      // The link's own code: it is what picks the link out of its group.
      code: profile.code,
      displayName: profile.name,
      protocolId: profile.code,
      protocolCode: profile.client.transport == 'hysteria'
          ? 'hysteria2'
          : profile.client.protocol,
      adBlock: false,
      host: profile.client.serverAddress,
      requiredPort: profile.client.port,
      requiresUdp:
          profile.client.ownDial || profile.client.transport == 'hysteria',
      unencrypted: profile.client.unencrypted,
    );
    final List<FreeProfile> byHand = <FreeProfile>[
      for (final FreeProfile p in profiles)
        if (p.sources.isEmpty) p,
    ];
    final Map<String, List<FreeProfile>> bySubscription =
        <String, List<FreeProfile>>{};
    for (final FreeProfile p in profiles) {
      if (p.sources.isNotEmpty) {
        (bySubscription[p.sources.first] ??= <FreeProfile>[]).add(p);
      }
    }
    return <AvailableServer>[
      ..._warp(),
      if (byHand.isNotEmpty)
        AvailableServer(
          code: importedCode,
          displayName: imported,
          publicHost: '',
          profiles: <AvailableProfile>[
            for (final FreeProfile p in byHand) choice(p),
          ],
        ),
      for (final MapEntry<String, List<FreeProfile>> group
          in bySubscription.entries)
        AvailableServer(
          code: subscriptionCode(group.key),
          displayName:
              _names[group.key] ?? Uri.tryParse(group.key)?.host ?? group.key,
          publicHost: '',
          profiles: <AvailableProfile>[
            for (final FreeProfile p in group.value) choice(p),
          ],
        ),
    ];
  }

  List<AvailableServer> _onePerLink(List<FreeProfile> profiles) =>
      <AvailableServer>[
        for (final FreeProfile profile in profiles)
          AvailableServer(
            code: profile.code,
            displayName: profile.name,
            publicHost: profile.client.serverAddress,
            profiles: <AvailableProfile>[
              AvailableProfile(
                code: profileCodeOf(profile.client),
                displayName: displayNameOf(profile.client),
                protocolId: profile.code,
                protocolCode: profile.client.transport == 'hysteria'
                    ? 'hysteria2'
                    : profile.client.protocol,
                adBlock: false,
                requiredPort: profile.client.port,
                unencrypted: profile.client.unencrypted,
              ),
            ],
          ),
      ];

  @override
  Future<XrayClientResult> requestXrayClient({
    required String deviceId,
    required String serverCode,
    required String protocolProfileCode,
  }) async {
    if (serverCode == kWarpServerCode) {
      return warpClient;
    }
    // Grouped, the choice names the link; one per link, the server does.
    final String wanted = importedName == null
        ? serverCode
        : protocolProfileCode;
    for (final FreeProfile profile in await _profiles()) {
      if (profile.code == wanted) {
        return profile.client;
      }
    }
    throw StateError('This connection is no longer in the list.');
  }

  /// Nothing was issued, so there is nothing to take back.
  @override
  Future<void> revokeXrayClient({
    required String deviceId,
    required String serverCode,
    required String protocolProfileCode,
  }) async {}

  @override
  Future<WireGuardPeerResult> requestPeer({
    required String deviceId,
    required String serverCode,
    required String protocolProfileCode,
    required String publicKey,
  }) => throw UnsupportedError('A link has no WireGuard profile.');

  @override
  Future<void> revokePeer({
    required String deviceId,
    required String serverCode,
  }) async {}
}

/// A server's list with this device's own links after it: someone signed in
/// to a server can keep other links and subscriptions too -- a setup of
/// their own as a backup, say. Each link is handled here, everything
/// else by the server.
class CombinedServerRepository implements ServerRepository {
  CombinedServerRepository({required this.server, required this.own});

  final ServerRepository server;
  final LocalServerRepository own;

  ServerRepository _for(String serverCode) =>
      isOwnLinkCode(serverCode) ? own : server;

  @override
  Future<List<AvailableServer>> listAvailableServers() async =>
      <AvailableServer>[
        ...await server.listAvailableServers(),
        ...await own.listAvailableServers(),
      ];

  @override
  Future<XrayClientResult> requestXrayClient({
    required String deviceId,
    required String serverCode,
    required String protocolProfileCode,
  }) => _for(serverCode).requestXrayClient(
    deviceId: deviceId,
    serverCode: serverCode,
    protocolProfileCode: protocolProfileCode,
  );

  @override
  Future<void> revokeXrayClient({
    required String deviceId,
    required String serverCode,
    required String protocolProfileCode,
  }) => _for(serverCode).revokeXrayClient(
    deviceId: deviceId,
    serverCode: serverCode,
    protocolProfileCode: protocolProfileCode,
  );

  @override
  Future<WireGuardPeerResult> requestPeer({
    required String deviceId,
    required String serverCode,
    required String protocolProfileCode,
    required String publicKey,
  }) => _for(serverCode).requestPeer(
    deviceId: deviceId,
    serverCode: serverCode,
    protocolProfileCode: protocolProfileCode,
    publicKey: publicKey,
  );

  @override
  Future<void> revokePeer({
    required String deviceId,
    required String serverCode,
  }) => _for(serverCode).revokePeer(deviceId: deviceId, serverCode: serverCode);
}

final subscriptionStoreProvider = Provider<SubscriptionStore>(
  (Ref ref) => FlutterSecureSubscriptionStore(),
);

final subscriptionFetcherProvider = Provider<SubscriptionFetcher>(
  (Ref ref) => SubscriptionFetcher(),
);

/// The subscriptions the free screen shows and edits.
final subscriptionsProvider =
    AsyncNotifierProvider<SubscriptionsNotifier, List<Subscription>>(
      SubscriptionsNotifier.new,
    );

class SubscriptionsNotifier extends AsyncNotifier<List<Subscription>> {
  /// One refresh at a time: a second tap waits for the first.
  Future<void>? _running;

  @override
  Future<List<Subscription>> build() async {
    final SubscriptionStore store = ref.watch(subscriptionStoreProvider);
    final List<Subscription> current = await store.read();
    // Free mode only -- somebody with a server of their own did not ask for
    // it -- and once: removed, it stays removed.
    if (!ref.watch(freeModeProvider) ||
        current.any((Subscription s) => s.url == defaultSubscriptionUrl) ||
        !await store.firstDefaultOffer()) {
      return current;
    }
    final List<Subscription> withDefault = <Subscription>[
      ...current,
      const Subscription(url: defaultSubscriptionUrl),
    ];
    await store.write(withDefault);
    // Its connections are fetched once this build is done; build itself
    // does not wait on the network.
    Future<void>(() async {
      try {
        await refresh(only: defaultSubscriptionUrl);
      } on Object {
        // Kept, empty, until the next refresh reaches it.
      }
    });
    return withDefault;
  }

  /// Adds and fetches it. False for an address that is not HTTPS; one
  /// already added is left as it was.
  Future<bool> add(String address) async {
    final String url = address.trim();
    if (!isSubscriptionAddress(url)) {
      return false;
    }
    final SubscriptionStore store = ref.read(subscriptionStoreProvider);
    final List<Subscription> current = await store.read();
    if (current.every((Subscription s) => s.url != url)) {
      await store.write(<Subscription>[...current, Subscription(url: url)]);
    }
    await refresh(only: url);
    return true;
  }

  Future<void> remove(String url) async {
    final SubscriptionStore store = ref.read(subscriptionStoreProvider);
    await store.write(<Subscription>[
      for (final Subscription s in await store.read())
        if (s.url != url) s,
    ]);
    ref.invalidateSelf();
    await future;
  }

  /// Names a subscription; an empty [label] goes back to its host.
  Future<void> rename(String url, String label) =>
      _change(url, (Subscription s) => s.withLabel(label));

  /// Lists only the connections whose names [Subscription.filter] lets in.
  Future<void> setFilter(String url, String filter) => _change(
    url,
    (Subscription s) =>
        s.withChoices(label: s.label, filter: filter, off: s.off),
  );

  /// Leaves its connections out, or lists them again, without removing it.
  Future<void> setOff(String url, {required bool off}) => _change(
    url,
    (Subscription s) =>
        s.withChoices(label: s.label, filter: s.filter, off: off),
  );

  Future<void> _change(
    String url,
    Subscription Function(Subscription) change,
  ) async {
    final SubscriptionStore store = ref.read(subscriptionStoreProvider);
    await store.write(<Subscription>[
      for (final Subscription s in await store.read())
        s.url == url ? change(s) : s,
    ]);
    ref.invalidateSelf();
    await future;
  }

  /// Fetches what is due -- or everything when [force]d, or just [only] --
  /// one subscription after another, and stores the result in one write.
  /// Only the list changes: a tunnel that is up stays up.
  Future<void> refresh({bool force = false, String? only}) async {
    final Future<void>? running = _running;
    if (running != null) {
      await running;
    }
    final Future<void> run = _refresh(force: force, only: only);
    _running = run;
    try {
      await run;
    } finally {
      if (identical(_running, run)) {
        _running = null;
      }
    }
  }

  Future<void> _refresh({required bool force, String? only}) async {
    final SubscriptionStore store = ref.read(subscriptionStoreProvider);
    final SubscriptionFetcher fetcher = ref.read(subscriptionFetcherProvider);
    final List<Subscription> current = await store.read();
    final DateTime now = DateTime.now().toUtc();
    final Map<String, Subscription> fetched = <String, Subscription>{};
    for (final Subscription s in current) {
      final bool wanted = only == null
          ? !s.off && (force || s.due(now))
          : s.url == only;
      if (wanted) {
        fetched[s.url] = await fetcher.refresh(s, now);
      }
    }
    if (fetched.isEmpty) {
      return;
    }
    // Re-read before writing: one removed while this was fetching stays
    // removed, one added meanwhile stays added, and one renamed keeps its
    // new name.
    await store.write(<Subscription>[
      for (final Subscription s in await store.read())
        fetched[s.url]?.withChoices(
              label: s.label,
              filter: s.filter,
              off: s.off,
            ) ??
            s,
    ]);
    ref.invalidateSelf();
    await future;
  }
}
