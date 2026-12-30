import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../tunnel/kill_switch_block.dart';

/// The native engine receives a numeric endpoint so the address excluded from
/// the tunnel is exactly the address used for its transport. TLS SNI stays in
/// the original profile and certificate verification remains enabled.
///
/// Linux uses it too, with its own [interfaceName], [platform] (the name in
/// the messages) and no [route]: there Hysteria's own routing left eight
/// rules and a table behind every session (measured), so the root helper
/// routes it as it routes Xray, keeping the pinned server address out.
String windowsHysteriaFullTunnelConfig(
  String yaml,
  String upstreamIp, {
  String interfaceName = 'Nebula',
  String platform = 'Windows',
  bool route = true,
  List<String> exclude = const <String>[],
}) {
  final String pinned = hysteriaPinnedConfig(
    yaml,
    upstreamIp,
    platform: platform,
  );
  final bool v6 = upstreamIp.contains(':');
  return '''$pinned
tun:
  name: $interfaceName
  mtu: 1500
  address:
    ipv4: 100.100.100.101/30
    ipv6: fd00:19::1/126
${route ? '''  route:
    ipv4: [0.0.0.0/0]
    ipv6: ["::/0"]
    ipv4Exclude: [${<String>[if (!v6) '$upstreamIp/32', ...exclude].join(', ')}]
${v6 ? '    ipv6Exclude: ["$upstreamIp/128"]\n' : ''}''' : ''}''';
}

/// The server's host in a Hysteria2 client [yaml], as the renderer writes
/// it (quoted, maybe with a hopping range); null if there is none.
String? hysteriaServerHost(String yaml) {
  final RegExpMatch? match = _serverLine.firstMatch(yaml);
  if (match == null) {
    return null;
  }
  final String value = _unquoted(match.group(1)!.trim());
  final int colon = value.lastIndexOf(':');
  return colon <= 0
      ? null
      : value.substring(0, colon).replaceAll(RegExp(r'[\[\]]'), '');
}

/// [host] as it stands before a port: an IPv6 address in brackets.
String bracketed(String host) => host.contains(':') ? '[$host]' : host;

final Map<String, String> _lastAddresses = <String, String>{};

/// The address to dial for [host]: itself when it is one, its IPv4 address,
/// or its IPv6 one when it has no other. Looked up before the tunnel is up.
/// Behind a kill switch's block nothing is looked up: the address it had
/// last, or [BlockedByKillSwitch].
Future<String?> resolveServerAddress(String? host) async {
  if (host == null || host.isEmpty) {
    return null;
  }
  if (InternetAddress.tryParse(host) != null) {
    return host;
  }
  if (killSwitchBlock.standing) {
    return _lastAddresses[host] ?? (throw const BlockedByKillSwitch());
  }
  for (final InternetAddressType type in <InternetAddressType>[
    InternetAddressType.IPv4,
    InternetAddressType.IPv6,
  ]) {
    try {
      final List<InternetAddress> found = await InternetAddress.lookup(
        host,
        type: type,
      );
      if (found.isNotEmpty) {
        return _lastAddresses[host] = found.first.address;
      }
    } on SocketException {
      // None of this kind.
    }
  }
  return null;
}

final RegExp _serverLine = RegExp(r'^server:\s*([^\r\n]+)', multiLine: true);

String _unquoted(String value) =>
    value.length >= 2 && value.startsWith('"') && value.endsWith('"')
    ? value.substring(1, value.length - 1)
    : value;

/// [yaml] with its server named by [upstreamIp], the address the app
/// resolved and keeps outside the tunnel; TLS keeps the name.
String hysteriaPinnedConfig(
  String yaml,
  String upstreamIp, {
  String platform = 'Windows',
}) {
  if (InternetAddress.tryParse(upstreamIp) == null) {
    throw StateError('$platform could not resolve the VPN server address.');
  }
  final RegExpMatch? match = _serverLine.firstMatch(yaml);
  if (match == null) {
    throw StateError('$platform received an invalid VPN server profile.');
  }
  // The renderer quotes the value (`"host:443"`), and port hopping adds a
  // range (`host:443,20000-50000`); both were read as a bad port before.
  final String value = _unquoted(match.group(1)!.trim());
  final String ports = value.substring(value.lastIndexOf(':') + 1);
  bool valid(String p) {
    final int? n = int.tryParse(p);
    return n != null && n >= 1 && n <= 65535;
  }

  if (ports.isEmpty ||
      !ports
          .split(',')
          .every(
            (String part) =>
                part.split('-').length <= 2 && part.split('-').every(valid),
          )) {
    throw StateError('$platform received an invalid VPN server port.');
  }
  return yaml.replaceFirst(
    _serverLine,
    // An address and digits, and the Linux helper reads this line. YAML
    // takes an unquoted bracket for a list.
    upstreamIp.contains(':')
        ? 'server: "[$upstreamIp]:$ports"'
        : 'server: $upstreamIp:$ports',
  );
}

/// Hands Xray the server address the app already resolved, as the Hysteria2
/// path above does, while the config keeps the hostname -- TLS and the
/// gRPC/WebSocket headers need it, and Cloudflare routes on it.
///
/// Without this, Xray looked its own server up through Windows DNS, which
/// the tunnel sends into the tunnel: resolving the server needed the tunnel,
/// the tunnel needed the server, and Windows showed Protected while nothing
/// but failed lookups went anywhere. Measured on a laptop through Cloudflare.
Map<String, dynamic> windowsXrayPinnedUpstream(
  Map<String, dynamic> config,
  String host,
  String upstreamIp,
) {
  if (host == upstreamIp) {
    return config;
  }
  // An IPv6 address is dialled by itself: with IPv4 answers only
  // (`queryStrategy`, any resolver that is not the server's own) Xray drops
  // one named in `hosts` and asks the system instead. The TLS name and the
  // HTTP host are written out in the config and stay.
  if (upstreamIp.contains(':')) {
    return <String, dynamic>{
      ...config,
      'outbounds': <dynamic>[
        for (final dynamic outbound
            in (config['outbounds'] as List<dynamic>?) ?? <dynamic>[])
          if (outbound is Map<String, dynamic> && outbound['tag'] == 'proxy')
            <String, dynamic>{
              ...outbound,
              'settings': _dialledAt(outbound['settings'], host, upstreamIp),
            }
          else
            outbound,
      ],
    };
  }
  final Map<String, dynamic> dns =
      (config['dns'] as Map<String, dynamic>?) ?? <String, dynamic>{};
  final List<dynamic> outbounds =
      (config['outbounds'] as List<dynamic>?) ?? <dynamic>[];
  return <String, dynamic>{
    ...config,
    'dns': <String, dynamic>{
      ...dns,
      'hosts': <String, dynamic>{
        ...((dns['hosts'] as Map<String, dynamic>?) ?? <String, dynamic>{}),
        host: upstreamIp,
      },
    },
    'outbounds': <dynamic>[
      for (final dynamic outbound in outbounds)
        if (outbound is Map<String, dynamic> && outbound['tag'] == 'proxy')
          _resolvedByXray(outbound, 'UseIPv4')
        else
          outbound,
    ],
  };
}

/// An outbound's [settings] with its server, wherever its protocol names it,
/// being [ip] instead of [host].
Object? _dialledAt(Object? settings, String host, String ip) =>
    switch (settings) {
      final Map<String, dynamic> map => <String, dynamic>{
        for (final MapEntry<String, dynamic> e in map.entries)
          e.key: switch (e.value) {
            final String v when e.key == 'address' && v == host => ip,
            // WireGuard's: the name and the port in one.
            final String v when e.key == 'endpoint' && v.startsWith('$host:') =>
              '[$ip]${v.substring(host.length)}',
            final Object? v => _dialledAt(v, host, ip),
          },
      },
      final List<dynamic> list => <dynamic>[
        for (final dynamic item in list) _dialledAt(item, host, ip),
      ],
      _ => settings,
    };

/// Makes the outbound resolve its server through Xray's own DNS -- and so
/// through the `hosts` entry -- instead of the system's.
Map<String, dynamic> _resolvedByXray(
  Map<String, dynamic> outbound,
  String strategy,
) {
  final Map<String, dynamic> stream =
      (outbound['streamSettings'] as Map<String, dynamic>?) ??
      <String, dynamic>{};
  return <String, dynamic>{
    ...outbound,
    'streamSettings': <String, dynamic>{
      ...stream,
      'sockopt': <String, dynamic>{
        ...((stream['sockopt'] as Map<String, dynamic>?) ??
            <String, dynamic>{}),
        'domainStrategy': strategy,
      },
    },
  };
}

/// The full-device tunnel around a rendered Xray client config: a TUN inbound
/// that carries everything, with DNS answered by Xray itself through the
/// proxy.
///
/// The resolvers are the profile's own -- the deployment's (from the server),
/// the ad-block one, or the person's choice in Advanced settings -- the same
/// list the Android tunnel uses. This used to be a fixed public resolver
/// whatever the profile said, so a deployment's DNS policy did not reach
/// Windows at all. Asked over TCP: a DNS query carried through the proxy as
/// UDP is what some transports cannot carry.
///
/// [localNetworkDirect] is "Allow local network": private and link-local
/// addresses (a NAS, a printer, a dev server on another machine, a work
/// network over 10.x) leave by the real network instead of the server. The
/// TUN still takes them -- its routes are fixed -- and Xray sends them out
/// directly, bound to the real interface like every direct outbound here.
Map<String, dynamic> windowsXrayTunConfig(
  Map<String, dynamic> config, {
  bool localNetworkDirect = false,
}) {
  final List<String> resolvers = windowsTunnelDnsServers(config);
  final Map<String, dynamic> existingRouting =
      (config['routing'] as Map<String, dynamic>?) ?? <String, dynamic>{};
  final List<dynamic> existingRules =
      (existingRouting['rules'] as List<dynamic>?) ?? <dynamic>[];
  final List<dynamic> existingOutbounds =
      (config['outbounds'] as List<dynamic>?) ?? <dynamic>[];
  final Object? sniffing = tunSniffing(config);
  return <String, dynamic>{
    ...config,
    'dns': <String, dynamic>{
      'servers': <Object>[
        for (final String ip in resolvers) 'tcp://$ip',
        ...iranDnsFallbacks(config),
      ],
      'tag': 'nebula-dns',
      // IPv4 only where the route out has no IPv6 (WARP through Psiphon).
      if ((config['dns'] as Map<String, dynamic>?)?['queryStrategy']
          case final Object strategy)
        'queryStrategy': strategy,
    },
    'inbounds': <Map<String, dynamic>>[
      <String, dynamic>{
        'tag': 'tun-in',
        'protocol': 'tun',
        'settings': <String, dynamic>{
          'name': 'Nebula',
          'desc': 'Nebula VPN',
          'mtu': 1500,
          'gateway': <String>['172.19.0.1/30', 'fd00:19::1/64'],
          'dns': resolvers,
          'autoSystemRoutingTable': <String>['0.0.0.0/0', '::/0'],
          'autoOutboundsInterface': 'auto',
        },
        'sniffing': ?sniffing,
      },
    ],
    'outbounds': <dynamic>[
      // The config may carry its own (Iranian sites direct): one tag, once.
      for (final dynamic outbound in existingOutbounds)
        if (!(outbound is Map && outbound['tag'] == 'dns-out')) outbound,
      <String, dynamic>{'tag': 'dns-out', 'protocol': 'dns'},
      if (localNetworkDirect)
        <String, dynamic>{'tag': _localDirectTag, 'protocol': 'freedom'},
    ],
    'routing': <String, dynamic>{
      ...existingRouting,
      'rules': <dynamic>[
        <String, dynamic>{
          'type': 'field',
          'inboundTag': <String>['tun-in'],
          'port': '53',
          'outboundTag': 'dns-out',
        },
        // Asked in Iran over the real network, before the rule below sends
        // every other question through the proxy.
        if (iranDnsFallbacks(config).isNotEmpty)
          <String, dynamic>{
            'type': 'field',
            'inboundTag': <String>['nebula-dns'],
            'ip': <String>[
              for (final Map<String, dynamic> f in iranDnsFallbacks(config))
                f['address'] as String,
            ],
            'outboundTag': 'direct',
          },
        <String, dynamic>{
          'type': 'field',
          'inboundTag': <String>['nebula-dns'],
          'outboundTag': 'proxy',
        },
        if (localNetworkDirect)
          <String, dynamic>{
            'type': 'field',
            'inboundTag': <String>['tun-in'],
            'ip': <String>['geoip:private'],
            'outboundTag': _localDirectTag,
          },
        ...existingRules,
      ],
    },
  };
}

const String _localDirectTag = 'local-direct';

/// The rendered config's hostname reading, for the TUN inbound that takes
/// its local inbound's place. Without it every domain rule -- websites that
/// skip the VPN, Iranian sites, sanctioned services, the ad block -- matched
/// nothing on the desktop, where connections arrive addressed by IP.
Object? tunSniffing(Map<String, dynamic> config) {
  final Object? inbounds = config['inbounds'];
  return inbounds is List && inbounds.isNotEmpty && inbounds.first is Map
      ? (inbounds.first as Map)['sniffing']
      : null;
}

/// What a config has started beside Xray: Hysteria2's client, the DNS
/// tunnel's engine, Cloudflare WARP's. Rules change without a reconnect only
/// while it stays the same.
String besideXray(Map<String, dynamic> source) =>
    jsonEncode(<Object?>[for (final String key in kBesideXray) source[key]]);

/// The parts [besideXray] reads, which Xray itself does not know.
const Set<String> kBesideXray = <String>{
  'nebulaHysteriaConfig',
  'nebulaHysteriaFront',
  'nebulaDnsTunnel',
  'nebulaAether',
};

/// Whether [next] is [running] with other rules: other DNS, routing, reading
/// of names, and outbounds that only drop, pass on or send out directly. The
/// supervisor takes exactly this into a running session (`Read-Swap` there).
bool windowsOnlyRulesDiffer(
  Map<String, dynamic> running,
  Map<String, dynamic> next,
) {
  const Set<String> plain = <String>{'blackhole', 'freedom', 'loopback', 'dns'};
  bool isPlain(dynamic o) => plain.contains((o as Map)['protocol']);
  // What no rule matches leaves by the first, so that one has to stay first.
  if (isPlain((running['outbounds'] as List<dynamic>).first) ||
      isPlain((next['outbounds'] as List<dynamic>).first)) {
    return false;
  }
  String rest(Map<String, dynamic> config) {
    final Map<String, dynamic> copy =
        jsonDecode(jsonEncode(config)) as Map<String, dynamic>
          ..remove('dns')
          ..remove('routing');
    (copy['outbounds'] as List<dynamic>).removeWhere(isPlain);
    for (final dynamic inbound in copy['inbounds'] as List<dynamic>) {
      if ((inbound as Map<String, dynamic>)['tag'] == 'tun-in') {
        inbound.remove('sniffing');
        (inbound['settings'] as Map<String, dynamic>).remove('dns');
      }
    }
    return jsonEncode(copy);
  }

  return rest(running) == rest(next);
}

/// Reuse the profile's normal/ad-block/custom DNS selection on Windows.
/// Passing these literal addresses to the elevated helper avoids any command
/// or hostname interpretation and makes resolver routes independently testable.
List<String> windowsTunnelDnsServers(Map<String, dynamic> source) {
  final dynamic dns = source['dns'];
  final dynamic configured = dns is Map ? dns['servers'] : null;
  final List<String> servers = <String>[];
  if (configured is List) {
    for (final dynamic value in configured) {
      // Iranian fallbacks (see iranDnsFallbacks): Xray's alone, never the
      // tunnel's resolvers.
      if (value is Map) {
        continue;
      }
      if (value is! String || InternetAddress.tryParse(value) == null) {
        throw StateError('Windows VPN DNS servers must be IP addresses.');
      }
      servers.add(value);
    }
  }
  if (servers.isEmpty) {
    // Every config the app renders names its resolvers (see dnsModuleFor);
    // one that does not is not something to fill in with a guess.
    throw StateError('Windows VPN needs at least one DNS server.');
  }
  return servers;
}

/// Encode fixed helper arguments without Start-Process's lossy array joining.
/// Windows PowerShell -EncodedCommand accepts UTF-16LE.
String windowsEncodedCommand(String command) {
  return base64Encode(<int>[
    for (final int unit in command.codeUnits) ...<int>[unit & 255, unit >> 8],
  ]);
}

String windowsPowerShellLiteral(String value) =>
    "'${value.replaceAll("'", "''")}'";

/// Writes [text] to [file] and returns the SHA-256 of what was written, for
/// an elevated step to check before it uses the file: it lies in the
/// person's own folder, open to their other programs while the permission
/// prompt waits.
Future<List<int>> windowsWriteHashed(File file, String text) async {
  final List<int> bytes = utf8.encode(text);
  await file.writeAsBytes(bytes, flush: true);
  return (await Sha256().hash(bytes)).bytes;
}

String windowsHex(List<int> bytes) =>
    bytes.map((int byte) => byte.toRadixString(16).padLeft(2, '0')).join();

/// PowerShell that runs the script at [path], followed by its arguments, only
/// if its SHA-256 is still [sha256]; exit code 3 otherwise. Read once: what
/// was checked is what runs.
String windowsCheckedScript(String path, List<int> sha256) {
  final String hash = windowsHex(sha256);
  return '\$b = [IO.File]::ReadAllBytes(${windowsPowerShellLiteral(path)}); '
      '\$h = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash(\$b)); '
      "if (\$h.Replace('-', '') -ne '$hash') { exit 3 }; "
      '& ([scriptblock]::Create([Text.Encoding]::UTF8.GetString(\$b)))';
}

/// The Start-Process call that runs PowerShell with [powershellArguments]
/// as administrator, by way of this app's own executable.
///
/// It used to ask for powershell.exe, and Windows' permission prompt said
/// "Windows PowerShell", with PowerShell's icon, which reads like something
/// other than this app asking. The runner (windows/runner/main.cpp) starts
/// the same hidden PowerShell when given `--nebula-elevated`, so the prompt
/// names Nebula VPN. Callers add -Wait and -PassThru as they need them.
String windowsElevatedLaunch(
  String powershellArguments, {
  String? executable,
}) =>
    'Start-Process -FilePath '
    '${windowsPowerShellLiteral(executable ?? Platform.resolvedExecutable)} '
    '-ArgumentList ${windowsPowerShellLiteral('--nebula-elevated $powershellArguments')} '
    '-Verb RunAs -WindowStyle Hidden';

/// The IPv4 address [config] already pins [host] to -- a clean Cloudflare
/// address the person chose -- so the tunnel's own resolving keeps it rather
/// than replacing it with whatever DNS says.
String? pinnedUpstream(Map<String, dynamic> config, String? host) {
  if (host == null) {
    return null;
  }
  final Object? dns = config['dns'];
  final Object? hosts = dns is Map<String, dynamic> ? dns['hosts'] : null;
  final Object? value = hosts is Map<String, dynamic> ? hosts[host] : null;
  if (value is! String) {
    return null;
  }
  final InternetAddress? address = InternetAddress.tryParse(value);
  return address != null && address.type == InternetAddressType.IPv4
      ? value
      : null;
}

/// The IPv4 ranges the Windows kill switch blocks on the real adapters:
/// every address except [allowed] (the VPN server's; over WARP, Cloudflare's
/// WARP blocks; over the DNS tunnel, its resolvers -- addresses or CIDR
/// ranges) and, with [local], the local network, loopback, link-local,
/// multicast and broadcast. Windows Firewall block rules cannot say "all
/// but", so the rest is written out as ranges.
List<String> windowsKillSwitchBlockedIpv4(
  List<String> allowed, {
  bool local = true,
}) {
  int parse(String ip) => ip
      .split('.')
      .map(int.parse)
      .fold(0, (int value, int octet) => (value << 8) | octet);
  String show(int value) => <int>[
    value >> 24 & 255,
    value >> 16 & 255,
    value >> 8 & 255,
    value & 255,
  ].join('.');
  (int, int) cidr(String network, int bits) {
    final int start = parse(network);
    return (start, start + (1 << (32 - bits)) - 1);
  }

  final List<(int, int)> open = <(int, int)>[
    for (final String entry in allowed)
      entry.contains('/')
          ? cidr(entry.split('/')[0], int.parse(entry.split('/')[1]))
          : (parse(entry), parse(entry)),
    cidr('0.0.0.0', 8),
    cidr('127.0.0.0', 8),
    if (local) ...<(int, int)>[
      cidr('10.0.0.0', 8),
      cidr('169.254.0.0', 16),
      cidr('172.16.0.0', 12),
      cidr('192.168.0.0', 16),
      cidr('224.0.0.0', 4),
      cidr('255.255.255.255', 32),
    ],
  ]..sort(((int, int) a, (int, int) b) => a.$1.compareTo(b.$1));
  final List<String> blocked = <String>[];
  int next = 0;
  for (final (int start, int end) in open) {
    if (start > next) {
      blocked.add('${show(next)}-${show(start - 1)}');
    }
    if (end + 1 > next) {
      next = end + 1;
    }
  }
  if (next <= 0xFFFFFFFF) {
    blocked.add('${show(next)}-255.255.255.255');
  }
  return blocked;
}

/// Cloudflare's WARP gateways: every address Aether scans or remembers
/// lies in these (its own lists: 162.159.192-199.x, 188.114.96-99.x). The
/// registration API (162.159.137.105) is outside them; it is needed only to
/// enrol, which happens before the tunnel and its kill switch.
const List<String> kWarpGatewayIpv4 = <String>[
  '162.159.192.0/20',
  '188.114.96.0/22',
];

/// The IPv6 the kill switch blocks: everything but link-local (fe80::/10)
/// and multicast (ff00::/8), which neighbour discovery needs, and [server]
/// when the VPN server is reached over IPv6.
List<String> windowsKillSwitchBlockedIpv6([String? server]) {
  const String first = '::';
  const String last = 'fe7f:ffff:ffff:ffff:ffff:ffff:ffff:ffff';
  const String rest = 'fec0::-feff:ffff:ffff:ffff:ffff:ffff:ffff:ffff';
  final Uint8List? raw = server == null
      ? null
      : InternetAddress(server).rawAddress;
  // A server above fe7f:: is on the local network, and open already.
  if (raw == null || raw.length != 16 || raw[0] >= 0xfe) {
    return const <String>['$first-$last', rest];
  }
  String beside(int step) {
    final Uint8List next = Uint8List.fromList(raw);
    for (int i = 15; i >= 0; i--) {
      next[i] = (next[i] + step) & 0xff;
      if (next[i] != (step > 0 ? 0 : 0xff)) {
        break;
      }
    }
    return InternetAddress.fromRawAddress(next).address;
  }

  return <String>['$first-${beside(-1)}', '${beside(1)}-$last', rest];
}

/// Every IPv6 address, for the DNS block over the DNS tunnel: lookups go
/// to its resolvers only, not to a router over link-local either.
const List<String> windowsAllIpv6 = <String>[
  '::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff',
];

/// Iranian resolvers, asked over the device's own connection only when the
/// usual resolver says a name does not exist, and only while Iranian sites
/// skip the VPN.
///
/// Some Iranian sites exist only in Iran's DNS: abroad their name is
/// NXDOMAIN (www.varzesh3.com, measured from the servers), so through the
/// tunnel it never resolved, and the rule that sends Iranian addresses
/// direct never got an address to match. Xray moves to the next server on
/// NXDOMAIN (measured with the shipped 26.11.9), so a name is asked here
/// only after it failed abroad -- or got no answer at all, when the tunnel
/// is not working anyway. These two answered such names from inside Iran
/// where other public Iranian resolvers did not.
/// Entries with `expectIPs`, which the Android plugin never makes system
/// resolvers.
const List<String> iranFallbackResolvers = <String>[
  '78.157.42.100',
  '78.157.42.101',
];

/// Stands for the resolver of the network the device is on, which knows every
/// local name the public ones above may not: measured 2026-12-29, they had no
/// answer for a site its own network's resolver found every time. Replaced
/// just before the engine starts (own_resolver.dart; on Android the plugin).
/// An address set aside for documentation, so it never means anything else.
const String ownResolver = '192.0.2.53';

/// The Iranian fallback entries a rendered config's DNS block carries.
List<Map<String, dynamic>> iranDnsFallbacks(Map<String, dynamic> config) {
  final Object? dns = config['dns'];
  final Object? servers = dns is Map ? dns['servers'] : null;
  return <Map<String, dynamic>>[
    if (servers is List)
      for (final Object? server in servers)
        if (server is Map<String, dynamic> &&
            server.containsKey('expectIPs') &&
            // A pasted WireGuard server's own name (dnsModuleFor).
            server['address'] != 'localhost')
          server,
  ];
}
