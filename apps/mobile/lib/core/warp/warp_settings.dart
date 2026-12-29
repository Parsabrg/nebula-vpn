import 'dart:convert';
import 'dart:io';

import '../xray/local_proxy.dart';

/// Cloudflare WARP through Aether (patterniha/Aether, AGPL-3.0), run as a
/// child process that serves a local SOCKS5 proxy. Two uses:
///
/// - WARP mode: the tunnel's traffic leaves through Cloudflare. No server of
///   ours, no account; Cloudflare's free WARP service carries it.
/// - [WarpSettings.throughWarp]: a Nebula server is reached *through* WARP,
///   so the network only ever sees Cloudflare, while the exit, the account
///   and its limits stay ours. Where the server's own address is
///   throttled, this has carried 2.6-2.9 MB/s.
///
/// MASQUE over HTTP/2 is the default because it gets through in Iran where
/// WireGuard and HTTP/3 do not;
/// Aether's own default is HTTP/3.

enum WarpProtocol {
  masque('masque'),
  wireguard('wg'),

  /// WireGuard carried inside MASQUE (Aether's `gool`): another exit address.
  wgOverMasque('gool'),

  /// WireGuard inside WireGuard, the older gool.
  warpInWarp('gool'),

  /// MASQUE inside MASQUE: another exit address over one carrier.
  masqueInMasque('mim');

  const WarpProtocol(this.core);

  /// The word Aether's `--protocol` takes.
  final String core;

  /// Carried by MASQUE, so the MASQUE transport, server name and
  /// fragmenting apply.
  bool get overMasque =>
      this == masque || this == wgOverMasque || this == masqueInMasque;
}

/// What carries WARP: the Aether process, or Xray-core's own MASQUE client
/// with the identity Aether registered (warp_xray.dart).
enum WarpEngine { aether, xray }

enum WarpTransport {
  /// TCP 443: survives networks that drop QUIC.
  http2,

  /// QUIC on UDP.
  http3,
}

enum WarpScan { turbo, balanced, thorough, verified, ironclad }

/// Aether's `--noize` profiles; [auto] leaves the choice to Aether (firewall
/// over MASQUE, balanced for WireGuard).
enum WarpObfuscation { auto, off, light, firewall, balanced, gfw, aggressive }

enum WarpIpVersion {
  v4('v4'),
  v6('v6'),
  both('both');

  const WarpIpVersion(this.core);
  final String core;
}

/// The TLS ClientHello of Aether's handshakes, after a real client's.
/// Ported from PattNG's AetherFingerprint (patterniha/PattNG, GPL-3.0),
/// which documents each capture. On some mobile networks, the maker advises one that is
/// not Chrome.
///
/// The extensions keep one order, the server name first, although Chrome
/// shuffles its own. Its ClientHello takes two packets, and a firewall that
/// looks for an allowed name in the first one dropped the handshakes whose
/// order left the name to the second.
enum WarpFingerprint {
  chrome(
    ciphers: 'ALL:!aPSK:!ECDSA+SHA1:!3DES',
    grease: true,
    groups: 'X25519MLKEM768:X25519:P-256:P-384',
    sigalgs: 'mldsa44:mldsa65:mldsa87:$_chromeEightSigalgs',
    greaseSigalgs: true,
    certCompression: 'brotli',
    alps: 'new',
    trustAnchors: _chromeTrustAnchors,
    echGrease: true,
  ),
  chrome120(
    ciphers: 'ALL:!aPSK:!ECDSA+SHA1:!3DES',
    grease: true,
    groups: 'X25519:P-256:P-384',
    sigalgs: _chromeEightSigalgs,
    certCompression: 'brotli',
    alps: 'old',
    echGrease: true,
  ),
  firefox(
    ciphers:
        'ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:'
        'ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:'
        'ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:'
        'ECDHE-RSA-AES128-SHA:ECDHE-RSA-AES256-SHA:'
        'AES128-GCM-SHA256:AES256-GCM-SHA384:AES128-SHA:AES256-SHA',
    grease: false,
    groups: 'X25519MLKEM768:X25519:P-256:P-384:P-521',
    sigalgs:
        'ecdsa_secp256r1_sha256:ecdsa_secp384r1_sha384:ecdsa_secp521r1_sha512:'
        'rsa_pss_rsae_sha256:rsa_pss_rsae_sha384:rsa_pss_rsae_sha512:'
        'rsa_pkcs1_sha256:rsa_pkcs1_sha384:rsa_pkcs1_sha512:ecdsa_sha1:'
        'rsa_pkcs1_sha1',
    tls13Ciphers:
        'TLS_AES_128_GCM_SHA256:TLS_CHACHA20_POLY1305_SHA256:'
        'TLS_AES_256_GCM_SHA384',
    keyShares: 'X25519MLKEM768:X25519:P-256',
    certCompression: 'zlib:brotli:zstd',
    echGrease: true,
    sessionTicket: false,
  ),
  semiPython(
    ciphers:
        'ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:'
        'ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:'
        'ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:'
        'ECDHE-ECDSA-AES256-SHA:ECDHE-RSA-AES256-SHA:'
        'ECDHE-ECDSA-AES128-SHA256:ECDHE-RSA-AES128-SHA256',
    grease: false,
    groups: 'X25519MLKEM768:X25519:P-256:P-384:P-521',
    sigalgs:
        'mldsa65:mldsa87:mldsa44:ecdsa_secp256r1_sha256:ecdsa_secp384r1_sha384:'
        'ecdsa_secp521r1_sha512:ed25519:rsa_pss_rsae_sha256:'
        'rsa_pss_rsae_sha384:rsa_pss_rsae_sha512:rsa_pkcs1_sha256:'
        'rsa_pkcs1_sha384:rsa_pkcs1_sha512',
    tls13Ciphers:
        'TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256:'
        'TLS_AES_128_GCM_SHA256',
    ocspStapling: false,
    sct: false,
  ),
  go(
    ciphers:
        'ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-RSA-AES128-GCM-SHA256:'
        'ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-RSA-AES256-GCM-SHA384:'
        'ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-CHACHA20-POLY1305:'
        'ECDHE-ECDSA-AES128-SHA:ECDHE-RSA-AES128-SHA:'
        'ECDHE-ECDSA-AES256-SHA:ECDHE-RSA-AES256-SHA',
    grease: false,
    groups: 'X25519MLKEM768:X25519:P-256:P-384:P-521',
    sigalgs:
        'mldsa44:mldsa65:mldsa87:rsa_pss_rsae_sha256:ecdsa_secp256r1_sha256:'
        'ed25519:rsa_pss_rsae_sha384:rsa_pss_rsae_sha512:rsa_pkcs1_sha256:'
        'rsa_pkcs1_sha384:rsa_pkcs1_sha512:ecdsa_secp384r1_sha384:'
        'ecdsa_secp521r1_sha512',
    sessionTicket: false,
  );

  const WarpFingerprint({
    required this.ciphers,
    required this.grease,
    required this.groups,
    required this.sigalgs,
    this.tls13Ciphers,
    this.keyShares,
    this.greaseSigalgs = false,
    this.certCompression,
    this.alps,
    this.trustAnchors,
    this.echGrease = false,
    this.ocspStapling = true,
    this.sct = true,
    this.sessionTicket = true,
  });

  final String ciphers;
  final bool grease;
  final String groups;
  final String sigalgs;
  final String? tls13Ciphers;
  final String? keyShares;
  final bool greaseSigalgs;
  final String? certCompression;
  final String? alps;
  final String? trustAnchors;
  final bool echGrease;
  final bool ocspStapling;
  final bool sct;
  final bool sessionTicket;

  List<String> get arguments => <String>[
    '--tls-ciphers',
    ciphers,
    if (tls13Ciphers != null) ...<String>['--tls13-ciphers', tls13Ciphers!],
    '--tls-groups',
    groups,
    if (keyShares != null) ...<String>['--tls-key-shares', keyShares!],
    '--tls-sigalgs',
    sigalgs,
    if (certCompression != null) ...<String>[
      '--tls-cert-compression',
      certCompression!,
    ],
    if (alps != null) ...<String>['--tls-alps', alps!],
    if (trustAnchors != null) ...<String>['--tls-trust-anchors', trustAnchors!],
    if (!grease) '--disable-grease',
    if (greaseSigalgs) '--enable-grease-sigalgs',
    if (echGrease) '--enable-ech-grease',
    if (!ocspStapling) '--disable-ocsp-stapling',
    if (!sct) '--disable-sct',
    if (!sessionTicket) '--disable-session-ticket',
    '--disable-extension-permutation',
  ];
}

const String _chromeEightSigalgs =
    'ecdsa_secp256r1_sha256:rsa_pss_rsae_sha256:rsa_pkcs1_sha256:'
    'ecdsa_secp384r1_sha384:rsa_pss_rsae_sha384:rsa_pkcs1_sha384:'
    'rsa_pss_rsae_sha512:rsa_pkcs1_sha512';

const String _chromeTrustAnchors =
    '44947.2.1:44947.2.6:44947.2.13:44947.2.14:44947.2.15:44947.2.18:'
    '44947.2.19:44947.2.20:52580.200109.1.7:52580.200109.1.8:'
    '52580.200109.1.9:52580.200109.1.10:52580.200109.1.11:52580.200109.1.12:'
    '52580.200109.1.13:52580.200109.1.18:52580.200109.1.19:11129.9.1:'
    '11129.9.4:11129.9.5:11129.9.6:11129.9.7:11129.9.8:11129.9.10:'
    '11129.9.11:11129.9.12:11129.9.13:11129.9.15';

const String defaultMasqueSni = 'www.cloudflare.com';

/// Names tried in turn when the MASQUE server name is automatic: some are
/// blocked for MASQUE over IPv4 while others still pass, and that changes.
const List<String> masqueSniCandidates = <String>[
  'chatgpt.com',
  'www.cloudflare.com',
  'claude.ai',
  'www.speedtest.net',
  // Reported to pass a mobile firewall for MASQUE over HTTP/2 on IPv6.
  'www.chess.com',
];

/// Where the app carries Aether: Android, and the Windows and Linux
/// runtimes (desktop_aether.dart).
bool get warpSupported =>
    Platform.isAndroid || Platform.isWindows || Platform.isLinux;

class WarpSettings {
  const WarpSettings({
    this.protocol = WarpProtocol.masque,
    this.transport = WarpTransport.http2,
    this.scan = WarpScan.balanced,
    this.obfuscation = WarpObfuscation.auto,
    this.fingerprint = WarpFingerprint.chrome,
    this.masqueSni = defaultMasqueSni,
    this.masqueSniAuto = true,
    this.fragment = false,
    this.ech = false,
    this.ipVersion = WarpIpVersion.v4,
    this.endpoint,
    this.quickReconnect = true,
    this.throughWarp = false,
    this.leaveOutsideIran = false,
    this.psiphonRegion,
    this.identity = 0,
    this.engine = WarpEngine.aether,
    this.auto = true,
  });

  final WarpProtocol protocol;
  final WarpTransport transport;
  final WarpScan scan;
  final WarpObfuscation obfuscation;
  final WarpFingerprint fingerprint;

  /// The name MASQUE's TLS handshake carries (the HTTP host stays
  /// Cloudflare's own).
  final String masqueSni;

  /// Each connect tries [masqueSni] (the last one that worked) and then
  /// [masqueSniCandidates], and keeps the first that gets through. Off once
  /// a name is typed in by hand.
  final bool masqueSniAuto;

  /// Split the TLS ClientHello (MASQUE over HTTP/2, and the WARP API calls).
  final bool fragment;

  /// Encrypted Client Hello: hides the server name. Without a usable key
  /// Aether does not connect at all rather than send it in the clear.
  final bool ech;
  final WarpIpVersion ipVersion;

  /// A fixed WARP edge (`ip:port`); null scans for one.
  final String? endpoint;

  /// Reuse the last edge that worked instead of scanning again.
  final bool quickReconnect;

  /// Reach Nebula servers through WARP.
  final bool throughWarp;

  /// WARP mode leaves through Psiphon, carried by WARP: every WARP exit for
  /// someone in Iran is placed in Iran (seven tries over three protocols,
  /// 2026-11-14), so sites refusing Iran refuse plain WARP; Psiphon's exit
  /// came out in Poland. For free users, who have no server of ours to go
  /// through instead.
  final bool leaveOutsideIran;

  /// The country Psiphon leaves from when [leaveOutsideIran]; null lets
  /// Psiphon pick, which is the default and the most likely to connect.
  final String? psiphonRegion;

  /// Which WARP keys are used: raised by "Get new WARP keys", so the next
  /// connection registers new ones under new file names.
  final int identity;

  /// Aether, or Xray (Android, plain WARP over MASQUE): usesXrayWarp.
  final WarpEngine engine;

  /// Automatic: each connect tries the [WarpRoute]s in turn, the one that
  /// last carried data on this network first, with the defaults for the
  /// rest (warpRouteSettings). Manual: exactly the settings above. "Leave
  /// outside Iran", the exit country, the keys and "Reach servers through
  /// WARP" apply either way.
  final bool auto;

  static const WarpSettings defaults = WarpSettings();

  WarpSettings copyWith({
    WarpProtocol? protocol,
    WarpTransport? transport,
    WarpScan? scan,
    WarpObfuscation? obfuscation,
    WarpFingerprint? fingerprint,
    String? masqueSni,
    bool? masqueSniAuto,
    bool? fragment,
    bool? ech,
    WarpIpVersion? ipVersion,
    String? Function()? endpoint,
    bool? quickReconnect,
    bool? throughWarp,
    bool? leaveOutsideIran,
    String? Function()? psiphonRegion,
    int? identity,
    WarpEngine? engine,
    bool? auto,
  }) => WarpSettings(
    protocol: protocol ?? this.protocol,
    transport: transport ?? this.transport,
    scan: scan ?? this.scan,
    obfuscation: obfuscation ?? this.obfuscation,
    fingerprint: fingerprint ?? this.fingerprint,
    masqueSni: masqueSni ?? this.masqueSni,
    masqueSniAuto: masqueSniAuto ?? this.masqueSniAuto,
    fragment: fragment ?? this.fragment,
    ech: ech ?? this.ech,
    ipVersion: ipVersion ?? this.ipVersion,
    endpoint: endpoint == null ? this.endpoint : endpoint(),
    quickReconnect: quickReconnect ?? this.quickReconnect,
    throughWarp: throughWarp ?? this.throughWarp,
    leaveOutsideIran: leaveOutsideIran ?? this.leaveOutsideIran,
    psiphonRegion: psiphonRegion == null ? this.psiphonRegion : psiphonRegion(),
    identity: identity ?? this.identity,
    engine: engine ?? this.engine,
    auto: auto ?? this.auto,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'protocol': protocol.name,
    'transport': transport.name,
    'scan': scan.name,
    'obfuscation': obfuscation.name,
    'fingerprint': fingerprint.name,
    'masqueSni': masqueSni,
    'masqueSniAuto': masqueSniAuto,
    'fragment': fragment,
    'ech': ech,
    'ipVersion': ipVersion.name,
    'endpoint': endpoint,
    'quickReconnect': quickReconnect,
    'throughWarp': throughWarp,
    'leaveOutsideIran': leaveOutsideIran,
    'psiphonRegion': psiphonRegion,
    'identity': identity,
    'engine': engine.name,
    'auto': auto,
  };

  /// Never throws: a value from another build or edited by hand falls back
  /// field by field, so the app can always connect.
  static WarpSettings fromJsonString(String? text) {
    if (text == null) {
      return defaults;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      return defaults;
    }
    if (decoded is! Map<String, Object?>) {
      return defaults;
    }
    T pick<T extends Enum>(List<T> values, Object? name, T fallback) =>
        values.where((T v) => v.name == name).firstOrNull ?? fallback;
    final Object? sni = decoded['masqueSni'];
    final Object? endpoint = decoded['endpoint'];
    final Object? identity = decoded['identity'];
    final Object? region = decoded['psiphonRegion'];
    final WarpSettings read = WarpSettings(
      protocol: pick(
        WarpProtocol.values,
        decoded['protocol'],
        defaults.protocol,
      ),
      transport: pick(
        WarpTransport.values,
        decoded['transport'],
        defaults.transport,
      ),
      scan: pick(WarpScan.values, decoded['scan'], defaults.scan),
      obfuscation: pick(
        WarpObfuscation.values,
        decoded['obfuscation'],
        defaults.obfuscation,
      ),
      fingerprint: pick(
        WarpFingerprint.values,
        decoded['fingerprint'],
        defaults.fingerprint,
      ),
      masqueSni: sni is String && isValidMasqueSni(sni)
          ? sni
          : defaultMasqueSni,
      // Saved before it existed: automatic unless a name was typed in.
      masqueSniAuto: switch (decoded['masqueSniAuto']) {
        final bool auto => auto,
        _ => sni is! String || sni == defaultMasqueSni,
      },
      fragment: decoded['fragment'] == true,
      ech: decoded['ech'] == true,
      ipVersion: pick(
        WarpIpVersion.values,
        decoded['ipVersion'],
        defaults.ipVersion,
      ),
      endpoint: endpoint is String && isValidWarpEndpoint(endpoint)
          ? endpoint
          : null,
      quickReconnect: decoded['quickReconnect'] != false,
      throughWarp: decoded['throughWarp'] == true,
      leaveOutsideIran: decoded['leaveOutsideIran'] == true,
      psiphonRegion: region is String && psiphonRegions.contains(region)
          ? region
          : null,
      identity: identity is int && identity >= 0 ? identity : 0,
      engine: pick(WarpEngine.values, decoded['engine'], defaults.engine),
    );
    return read.copyWith(
      auto: switch (decoded['auto']) {
        final bool auto => auto,
        // Saved before it existed: automatic only where nothing about how
        // WARP connects was changed. Someone who pinned an address or
        // turned on fragment did it because only that worked for them.
        _ =>
          read.protocol == defaults.protocol &&
              read.transport == defaults.transport &&
              read.scan == defaults.scan &&
              read.obfuscation == defaults.obfuscation &&
              read.fingerprint == defaults.fingerprint &&
              !read.fragment &&
              !read.ech &&
              read.ipVersion == defaults.ipVersion &&
              read.endpoint == null &&
              read.engine == defaults.engine &&
              read.masqueSniAuto,
      },
    );
  }

  @override
  bool operator ==(Object other) =>
      other is WarpSettings &&
      jsonEncode(other.toJson()) == jsonEncode(toJson());

  @override
  int get hashCode => jsonEncode(toJson()).hashCode;
}

/// What Automatic tries, fastest first, unless one carried data on this
/// network before. On 2026-12-15 MASQUE over HTTP/2 on IPv4 carried nothing
/// on some mobile or home networks, while HTTP/3 with Aether's opener (a STUN packet
/// ahead of the QUIC handshake) got through on both; which one passes
/// changes, so each is tried rather than one chosen. Only what a firewall
/// tells apart is a route: the carrier and the engine. Aether varies the
/// rest itself (gateways, ports, obfuscation profiles, IPv6 where there is
/// one); fingerprints, fragmenting and the nested protocols stay in Manual.
enum WarpRoute {
  /// Xray's own MASQUE client: connects in a second or two, but needs the
  /// keys Aether registered and does plain WARP over HTTP/2 only
  /// (Cloudflare refuses Xray's HTTP/3).
  xrayHttp2,

  /// Aether over QUIC, its opener on (Aether's default).
  aetherHttp3,

  /// Aether over TCP.
  aetherHttp2,

  /// Aether's WireGuard (UDP), no MASQUE at all: reported to pass on
  /// networks where MASQUE is the one held back.
  aetherWireguard,
}

/// [settings] as [route] runs it: the route's engine and carrier,
/// both IP versions (Aether keeps to IPv4 where there is no IPv6 route), the
/// server name as set (a name typed in is kept, never replaced), and the
/// defaults for everything else.
WarpSettings warpRouteSettings(WarpSettings settings, WarpRoute route) =>
    WarpSettings.defaults.copyWith(
      engine: route == WarpRoute.xrayHttp2
          ? WarpEngine.xray
          : WarpEngine.aether,
      transport: route == WarpRoute.aetherHttp3
          ? WarpTransport.http3
          : WarpTransport.http2,
      protocol: route == WarpRoute.aetherWireguard
          ? WarpProtocol.wireguard
          : WarpProtocol.masque,
      ipVersion: WarpIpVersion.both,
      masqueSni: settings.masqueSni,
      masqueSniAuto: settings.masqueSniAuto,
      quickReconnect: settings.quickReconnect,
      throughWarp: settings.throughWarp,
      leaveOutsideIran: settings.leaveOutsideIran,
      psiphonRegion: () => settings.psiphonRegion,
      identity: settings.identity,
      auto: true,
    );

/// The routes Automatic tries for [settings], fastest first, [lastWorked]
/// first of all. Xray's only with WARP keys already registered ([hasKeys])
/// and for plain WARP: Psiphon and WARP as the way to a server run in
/// Aether. After Aether over HTTP/2 won, Xray goes first: it dials the
/// gateway Aether just found over the same carrier, in a second and a half
/// -- unless it already failed there after that win ([xrayFailedAfter]).
List<WarpRoute> warpRouteOrder(
  WarpSettings settings, {
  required bool hasKeys,
  WarpRoute? lastWorked,
  bool xrayFailedAfter = false,
}) {
  final List<WarpRoute> routes = <WarpRoute>[
    for (final WarpRoute r in WarpRoute.values)
      if (r != WarpRoute.xrayHttp2 ||
          (hasKeys && !settings.leaveOutsideIran && !settings.throughWarp))
        r,
  ];
  if (!routes.contains(lastWorked)) {
    return routes;
  }
  final List<WarpRoute> first = <WarpRoute>[
    if (lastWorked == WarpRoute.aetherHttp2 &&
        !xrayFailedAfter &&
        routes.contains(WarpRoute.xrayHttp2))
      WarpRoute.xrayHttp2,
    lastWorked!,
  ];
  return <WarpRoute>[
    ...first,
    ...routes.where((WarpRoute r) => !first.contains(r)),
  ];
}

/// How a [route] reads in "Tried: ...". Names, the same in every language; which
/// engine dials HTTP/2 makes no difference to the network.
String warpRouteLabel(WarpRoute route) => switch (route) {
  WarpRoute.xrayHttp2 || WarpRoute.aetherHttp2 => 'HTTP/2',
  WarpRoute.aetherHttp3 => 'HTTP/3',
  WarpRoute.aetherWireguard => 'WireGuard',
};

/// Countries Psiphon can leave from (its AvailableEgressRegions), as ISO
/// codes. Psiphon offers what its servers cover today; one asked for that
/// has none right now does not connect, so Automatic stays the default.
const List<String> psiphonRegions = <String>[
  'AT', 'BE', 'BG', 'CA', 'CH', 'CZ', 'DE', 'DK', 'EE', 'ES', 'FI', 'FR', //
  'GB', 'HU', 'IE', 'IN', 'IT', 'JP', 'LV', 'NL', 'NO', 'PL', 'RO', 'RS', //
  'SE', 'SG', 'US',
];

/// A domain name Aether takes for `--masque-sni` (it refuses an address).
bool isValidMasqueSni(String value) {
  if (value.length > 253 || InternetAddress.tryParse(value) != null) {
    return false;
  }
  final RegExp label = RegExp(r'^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$');
  final List<String> labels = value.toLowerCase().split('.');
  return labels.length >= 2 && labels.every(label.hasMatch);
}

/// `ip:port`, an IPv6 address in brackets: the port is required.
bool isValidWarpEndpoint(String value) {
  final RegExpMatch? match = RegExp(
    r'^(\[[0-9a-fA-F:.]+\]|[0-9.]+):([0-9]{1,5})$',
  ).firstMatch(value);
  if (match == null) {
    return false;
  }
  final String host = match.group(1)!.replaceAll(RegExp(r'[\[\]]'), '');
  final int port = int.parse(match.group(2)!);
  return InternetAddress.tryParse(host) != null && port >= 1 && port <= 65535;
}

/// Aether's command line for [settings], serving SOCKS5 on loopback [port],
/// keeping its WARP identities in its working directory.
/// Where Psiphon serves when WARP mode leaves through it: two after
/// Aether's port, as the desktop bridge takes the one after.
int psiphonPortFor(int aetherPort) => aetherPort + 2;

/// The line Aether logs once the proxy Xray dials serves: its own SOCKS5,
/// or Psiphon's. Only the port tells them apart, and WireGuard inside MASQUE
/// logs the same words for an inner port before its tunnel exists.
String aetherReadyLine(int port, {bool psiphon = false}) => psiphon
    ? 'psiphon is ready; 127.0.0.1:${psiphonPortFor(port)}'
    : 'socks5 server listening on 127.0.0.1:$port';

/// How long to wait for Aether to serve: its scan mode's own budget, plus
/// half a minute to verify the address it chose, and never less than the
/// 150 s every mode was given before. Thorough sweeps for up to 300 s and
/// Ironclad 180 s (Aether 2.4.0's log): with a flat 150 s, Thorough from
/// scratch could never finish.
Duration aetherReadyWithin(List<String> args) {
  final int at = args.indexOf('--scan');
  final String mode = at < 0 || at + 1 >= args.length ? '' : args[at + 1];
  final int budget = switch (mode) {
    'thorough' => 300,
    'ironclad' => 180,
    _ => 120,
  };
  return Duration(seconds: budget + 30 < 150 ? 150 : budget + 30);
}

/// [psiphon]: leave through Psiphon (WARP mode with "Leave outside Iran");
/// the binary is found next to Aether, or named by the Android plugin.
/// [account]: the username and password Aether's listeners require, its own
/// and Psiphon's; without one they take any app on the device.
List<String> aetherArguments(
  WarpSettings settings,
  int port, {
  bool psiphon = false,
  LocalProxy? account,
}) {
  final WarpProtocol protocol = settings.protocol;
  final String keys = 'warp-${settings.identity}';
  return <String>[
    '--bind',
    '127.0.0.1:$port',
    if (account != null) ...<String>[
      '--socks-auth',
      '${account.username}:${account.password}',
    ],
    '--protocol',
    protocol.core,
    if (protocol == WarpProtocol.warpInWarp) '--gool-classic',
    '--scan',
    settings.scan.name,
    if (settings.obfuscation != WarpObfuscation.auto) ...<String>[
      '--noize',
      settings.obfuscation.name,
    ],
    '--ip',
    settings.ipVersion.core,
    if (settings.endpoint != null) ...<String>['--peer', settings.endpoint!],
    if (protocol.overMasque) ...<String>[
      '--masque-sni',
      settings.masqueSni,
      if (settings.transport == WarpTransport.http2) '--h2' else '--h3',
      // Its own 30 s is far past any handshake that completes (about 1 s,
      // measured): a lost one was waited out before it looked for another
      // gateway, which then took 9 s.
      '--startup-secs',
      '12',
    ],
    if (settings.fragment) '--fragment',
    if (settings.ech) ...<String>['--ech', 'auto'],
    ...settings.fingerprint.arguments,
    if (settings.quickReconnect)
      '--quick-reconnect'
    else
      '--no-quick-reconnect',
    '--config',
    '$keys.toml',
    '--wg-config',
    '$keys.toml',
    '--masque-config',
    '$keys-masque.toml',
    if (psiphon) ...<String>[
      '--psiphon',
      '--psiphon-bind',
      '127.0.0.1:${psiphonPortFor(port)}',
      if (settings.psiphonRegion != null) ...<String>[
        '--psiphon-region',
        settings.psiphonRegion!,
      ],
    ],
    '--log-level',
    'info',
  ];
}
