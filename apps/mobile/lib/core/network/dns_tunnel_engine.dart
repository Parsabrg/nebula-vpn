import 'dart:convert';
import 'dart:io';

import '../servers/server_repository.dart';
import '../xray/local_proxy.dart';
import 'dns_tunnel_sync.dart';

/// The DNS tunnel as one more protocol on its server, once per engine. Its
/// credential is the server's VLESS Encryption one: the tunnel only carries
/// that connection. Starts with `vless-enc`, so Automatic leaves it out
/// ([AvailableProfile.manualOnly]); listed last ([orderedProfiles]).
const String kDnsTunnelProfileCode = 'vless-enc-dns';
const String _kVlessEncProfileCode = 'vless-enc';

/// The DNS tunnel's engines: each one's profile code and name. CottenDNS
/// keeps the code it had before there were others.
const Map<String, String> kDnsTunnelProfileByEngine = <String, String>{
  'cottendns': kDnsTunnelProfileCode,
  'stormdns': '$kDnsTunnelProfileCode-storm',
  'soar': '$kDnsTunnelProfileCode-soar',
};
const Map<String, String> kDnsTunnelEngineName = <String, String>{
  'cottendns': 'CottenDNS',
  'stormdns': 'StormDNS',
  'soar': 'Soar',
};

/// What the code of a pasted DNS tunnel link starts with.
const String kOwnDnsTunnelCodePrefix = 'free-dns-';

/// Whether [code] is a pasted DNS tunnel link, rather than a server's tunnel.
bool isOwnDnsTunnel(String? code) =>
    code != null && code.startsWith(kOwnDnsTunnelCodePrefix);

/// Whether [code] is a DNS tunnel: slow, and never chosen by itself.
bool isDnsTunnelProfile(String? code) =>
    kDnsTunnelProfileByEngine.containsValue(code) || isOwnDnsTunnel(code);

/// The engine behind a DNS tunnel profile [code] (CottenDNS for any other).
String dnsTunnelEngineOf(String code) {
  for (final MapEntry<String, String> entry
      in kDnsTunnelProfileByEngine.entries) {
    if (entry.value == code) {
      return entry.key;
    }
  }
  return 'cottendns';
}

/// Each engine's executable in the desktop runtime folder (`.exe` added on
/// Windows).
const Map<String, String> kDnsTunnelDesktopBinary = <String, String>{
  'cottendns': 'cottendns_client',
  'stormdns': 'stormdns_client',
  'soar': 'nebula_soar',
};

/// Where the Windows and Linux builds keep their bundled engines.
String desktopRuntimeDirectory() {
  final String base = File(Platform.resolvedExecutable).parent.path;
  return Platform.isWindows
      ? '$base\\data\\flutter_assets\\assets\\windows_runtime'
      : '$base/data/flutter_assets/assets/linux_runtime';
}

/// [engine]'s executable name on this desktop.
String dnsTunnelDesktopBinary(String engine) =>
    '${kDnsTunnelDesktopBinary[engine] ?? kDnsTunnelDesktopBinary['cottendns']}'
    '${Platform.isWindows ? '.exe' : ''}';

/// The engines this build carries: every one on Android; on the desktops
/// CottenDNS, plus each other engine whose executable is bundled, so a build
/// without one never offers it.
Set<String> supportedDnsTunnelEngines({String? runtimeDirectory}) {
  if (Platform.isAndroid) {
    return kDnsTunnelProfileByEngine.keys.toSet();
  }
  final String folder = runtimeDirectory ?? desktopRuntimeDirectory();
  return <String>{
    'cottendns',
    for (final String engine in kDnsTunnelDesktopBinary.keys)
      if (File(
        '$folder${Platform.pathSeparator}${dnsTunnelDesktopBinary(engine)}',
      ).existsSync())
        engine,
  };
}

/// The launch's arguments (from [dnsTunnelLaunch]) with `{config}` and
/// `{resolvers}` replaced by the files written for it, as Android does.
List<String> dnsTunnelLaunchArgs(
  Map<String, dynamic> tunnel, {
  required String config,
  required String resolvers,
}) => <String>[
  for (final Object? argument
      in tunnel['args'] as List<dynamic>? ??
          const <String>['-config', '{config}', '-resolvers', '{resolvers}'])
    '$argument'
        .replaceAll('{config}', config)
        .replaceAll('{resolvers}', resolvers),
];

/// The profile the server knows for [code].
String credentialProfileCode(String code) =>
    isDnsTunnelProfile(code) ? _kVlessEncProfileCode : code;

/// [servers] with a DNS tunnel offered on each server one reaches, once per
/// engine this build carries, when that server lists VLESS Encryption.
List<AvailableServer> withDnsTunnelProfile(
  List<AvailableServer> servers,
  List<DnsTunnelDetails> tunnels, {
  Set<String>? engines,
}) {
  final Set<String> supported = engines ?? supportedDnsTunnelEngines();
  final Map<String, List<String>> reached = <String, List<String>>{};
  for (final String engine in kDnsTunnelProfileByEngine.keys) {
    for (final DnsTunnelDetails tunnel in tunnels) {
      if (tunnel.engine == engine && supported.contains(engine)) {
        (reached[tunnel.serverCode] ??= <String>[]).add(engine);
      }
    }
  }
  if (reached.isEmpty) {
    return servers;
  }
  return <AvailableServer>[
    for (final AvailableServer server in servers)
      if (!reached.containsKey(server.code))
        server
      else
        AvailableServer(
          code: server.code,
          displayName: server.displayName,
          publicHost: server.publicHost,
          maintenance: server.maintenance,
          country: server.country,
          viaCountry: server.viaCountry,
          profiles: <AvailableProfile>[
            ...server.profiles,
            for (final AvailableProfile profile in server.profiles)
              if (profile.code == _kVlessEncProfileCode)
                for (final String engine in reached[server.code]!)
                  AvailableProfile(
                    code: kDnsTunnelProfileByEngine[engine]!,
                    displayName:
                        'DNS tunnel: ${kDnsTunnelEngineName[engine]} (slow)',
                    protocolId: profile.protocolId,
                    protocolCode: profile.protocolCode,
                    adBlock: false,
                  ),
          ],
        ),
  ];
}

/// The rendered Xray config, pointed at the DNS tunnel's loopback port and
/// carrying what the plugin needs to start the tunnel first.
///
/// With [socks] (a pasted tunnel) the engine is a SOCKS proxy on that port and
/// account, and names are asked over TCP: its server carries no UDP. Android
/// takes the device's own resolvers from the same list, as plain addresses,
/// so there the list also keeps an entry Xray never asks.
String withDnsTunnelConfig(
  String xrayConfigJson,
  DnsTunnelDetails details, {
  required int port,
  required String resolvers,
  LocalProxy? socks,
  bool android = false,
}) {
  final Map<String, dynamic> config =
      jsonDecode(xrayConfigJson) as Map<String, dynamic>;
  final Map<String, dynamic> proxy =
      (config['outbounds'] as List<dynamic>).first as Map<String, dynamic>;
  final Map<String, dynamic> server = proxy['settings'] as Map<String, dynamic>;
  server['address'] = '127.0.0.1';
  server['port'] = port;
  if (socks != null) {
    server['user'] = socks.username;
    server['pass'] = socks.password;
    final Map<String, dynamic> dns = config['dns'] as Map<String, dynamic>;
    if (android) {
      dns['servers'] = <Object?>[
        for (final Object? s in dns['servers'] as List<dynamic>)
          if (s is String && InternetAddress.tryParse(s) != null) ...<Object>[
            'tcp://$s',
            <String, Object>{
              'address': s,
              'domains': <String>['full:device.invalid'],
              'skipFallback': true,
            },
          ] else
            s,
      ];
    }
  }
  config['nebulaDnsTunnel'] = <String, Object>{
    ...dnsTunnelLaunch(details, port, socks: socks),
    'resolvers': resolvers,
    'port': port,
  };
  return jsonEncode(config);
}

/// How the plugin starts [details]'s engine: its binary (from jniLibs), its
/// arguments (`{config}` and `{resolvers}` stand for the files it writes)
/// and the config file's text.
Map<String, Object> dnsTunnelLaunch(
  DnsTunnelDetails details,
  int port, {
  LocalProxy? socks,
}) => switch (details.engine) {
  'stormdns' => <String, Object>{
    'engine': 'stormdns',
    'binary': 'libstormdns_client.so',
    'args': <String>['-config', '{config}', '-resolvers', '{resolvers}'],
    'config': renderStormDnsConfig(details, port, socks: socks),
  },
  'soar' => <String, Object>{
    'engine': 'soar',
    'binary': 'libnebula_soar.so',
    'args': <String>[
      'client',
      '-zone',
      details.domains.first,
      '-pubkey',
      details.key,
      '-resolvers',
      '{resolvers}',
      '-listen',
      '127.0.0.1:$port',
      if (socks != null) '-socks',
    ],
    'config': '',
    // Not an argument: other programs can read those.
    if (socks != null)
      'environment': <String, String>{
        'NEBULA_SOCKS': '${socks.username}:${socks.password}',
      },
  },
  _ => <String, Object>{
    'engine': 'cottendns',
    'binary': 'libcottendns_client.so',
    'args': <String>['-config', '{config}', '-resolvers', '{resolvers}'],
    'config': renderDnsTunnelConfig(details, port, socks: socks),
  },
};

/// What the engine does with a connection to its port: carry it to the
/// server's one target, or be a SOCKS proxy, always with an account.
List<String> _localMode(LocalProxy? socks) => socks == null
    ? const <String>['PROTOCOL_TYPE = "TCP"']
    : <String>[
        'PROTOCOL_TYPE = "SOCKS5"',
        'SOCKS5_AUTH = true',
        'SOCKS5_USER = "${socks.username}"',
        'SOCKS5_PASS = "${socks.password}"',
      ];

/// StormDNS's client config: the same family as CottenDNS's, without the
/// keys only CottenDNS has.
String renderStormDnsConfig(
  DnsTunnelDetails details,
  int port, {
  LocalProxy? socks,
}) {
  String quote(String value) =>
      '"${value.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';
  return <String>[
    'DOMAINS = [${details.domains.map(quote).join(', ')}]',
    'DATA_ENCRYPTION_METHOD = ${details.encryptionMethod}',
    'ENCRYPTION_KEY = ${quote(details.key)}',
    ..._localMode(socks),
    'LISTEN_IP = "127.0.0.1"',
    'LISTEN_PORT = $port',
    // Unset, it asks in its terminal how to start and waits 10 seconds.
    'STARTUP_MODE = "resolvers"',
    'LOG_TO_FILE = false',
    'LOG_LEVEL = "INFO"',
    // As for CottenDNS: one try per size and a short timeout at connect.
    'MTU_TEST_RETRIES_RESOLVERS = 1',
    'MTU_TEST_TIMEOUT_RESOLVERS = 1.5',
    '',
  ].join('\n');
}

/// The DNS tunnel's client config (CottenDNS TOML) for the details the
/// server gave. Only what differs from the engine's defaults, plus what its
/// Android notes ask to be explicit.
///
/// TCP mode: every connection to [port] on loopback reaches the server's
/// VLESS Encryption inbound, which Xray's outbound then dials.
String renderDnsTunnelConfig(
  DnsTunnelDetails details,
  int port, {
  int? scanParallelism,
  LocalProxy? socks,
}) {
  String quote(String value) =>
      '"${value.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';
  String list(Iterable<String> values) => '[${values.map(quote).join(', ')}]';
  return <String>[
    'TUNNEL_MODE = "legacy"',
    // The first name; the rest are tried in turn when it stops answering.
    'DOMAINS = ${list(details.domains.take(1))}',
    'STANDBY_DOMAINS = ${list(details.domains.skip(1))}',
    'DATA_ENCRYPTION_METHOD = ${details.encryptionMethod}',
    'ENCRYPTION_KEY = ${quote(details.key)}',
    ..._localMode(socks),
    'LISTEN_IP = "127.0.0.1"',
    'LISTEN_PORT = $port',
    'RESOLVER_IP_MODE = "auto"',
    'STARTUP_MODE = "resolvers"',
    'TERMINAL_UI = "plain"',
    'FAST_CONNECT = true',
    'LOG_TO_FILE = false',
    'LOG_LEVEL = "INFO"',
    // Resolver tests, at connect too: one try per size and a short timeout.
    // The defaults (3 tries, 2 s) made four resolvers take 80 s on mobile
    // data, and a connect waited ~45 s on the slowest of its list.
    'MTU_TEST_RETRIES_RESOLVERS = 1',
    'MTU_TEST_TIMEOUT_RESOLVERS = 1.5',
    if (scanParallelism != null)
      'MTU_TEST_PARALLELISM_RESOLVERS = $scanParallelism',
    '',
  ].join('\n');
}

/// [resolvers] without the entries a desktop full tunnel cannot route around
/// itself: only the addresses [dnsTunnelResolverIpv4s] names get a route by
/// the physical gateway (and a kill-switch exception), so an IPv6 one, or one
/// past its limit, would send its queries into the tunnel they are meant to
/// carry. Left out rather than looped.
String dnsTunnelRoutableResolvers(String resolvers) {
  final Set<String> routed = dnsTunnelResolverIpv4s(resolvers).toSet();
  return resolvers
      .split(RegExp(r'[\s,]+'))
      .where((String entry) => routed.contains(entry.split(':').first))
      .join('\n');
}

/// What [tunnel]'s engine is given in its environment, if anything.
Map<String, String>? dnsTunnelEnvironment(Map<String, dynamic> tunnel) =>
    (tunnel['environment'] as Map<String, dynamic>?)?.cast<String, String>();

/// The IPv4 addresses among [resolvers] (one per line, `ip`, `ip:port` or
/// `[ipv6]:port`), each once, at most 64: on Windows and Linux the engine
/// runs outside the VPN and these leave by the physical gateway.
List<String> dnsTunnelResolverIpv4s(String resolvers) {
  final Set<String> found = <String>{};
  for (final String raw in resolvers.split(RegExp(r'[\s,]+'))) {
    final String entry = raw.trim();
    if (entry.isEmpty || entry.startsWith('[') || entry.startsWith('#')) {
      continue;
    }
    final String host = entry.split(':').first;
    final InternetAddress? address = InternetAddress.tryParse(host);
    if (address != null && address.type == InternetAddressType.IPv4) {
      found.add(address.address);
    }
    if (found.length == 64) {
      break;
    }
  }
  return found.toList();
}
