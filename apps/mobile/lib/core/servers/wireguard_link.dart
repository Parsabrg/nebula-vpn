import 'dart:convert';
import 'dart:io';

import 'profile_link.dart';
import 'server_repository.dart';

/// The transport a pasted WireGuard connection has: it is run by Xray's own
/// WireGuard client, unlike a Nebula server's WireGuard profile, which the
/// system's does.
const String kOwnWireGuard = 'own-wireguard';

/// Whether [text] is a WireGuard config file, as a server's `wg0.conf`, a VPN
/// provider or a WARP generator writes one.
bool looksLikeWireGuardConfig(String text) => RegExp(
  r'^\s*\[interface\]\s*$',
  multiLine: true,
  caseSensitive: false,
).hasMatch(text);

/// The `wireguard://` link that says what the config file [text] does, or null
/// when it asks for something this app cannot do: more than one peer, only
/// part of the internet, or AmneziaWG's disguise. Refused rather than left
/// out, as for every link ([parseLink]).
String? linkFromWireGuardConfig(String text) {
  final Map<String, List<String>> interface = <String, List<String>>{};
  final Map<String, List<String>> peer = <String, List<String>>{};
  Map<String, List<String>>? section;
  int peers = 0;
  for (final String raw in const LineSplitter().convert(text)) {
    final String line = raw.split('#').first.split(';').first.trim();
    if (line.isEmpty) {
      continue;
    }
    if (line.startsWith('[')) {
      switch (line.toLowerCase()) {
        case '[interface]':
          section = interface;
        case '[peer]':
          section = peer;
          peers++;
        default:
          return null;
      }
      continue;
    }
    final int at = line.indexOf('=');
    if (at <= 0 || section == null) {
      return null;
    }
    (section[line.substring(0, at).trim().toLowerCase()] ??= <String>[]).addAll(
      <String>[
        for (final String value in line.substring(at + 1).split(','))
          if (value.trim().isNotEmpty) value.trim(),
      ],
    );
  }
  if (peers != 1 ||
      interface.keys.any(_disguise.hasMatch) ||
      !_wholeInternet(peer['allowedips'] ?? const <String>[])) {
    return null;
  }
  String? one(Map<String, List<String>> from, String key) {
    final List<String> values = from[key] ?? const <String>[];
    return values.isEmpty ? null : values.join(',');
  }

  final String? key = one(interface, 'privatekey');
  final String? endpoint = one(peer, 'endpoint');
  final String? publicKey = one(peer, 'publickey');
  if (key == null || endpoint == null || publicKey == null) {
    return null;
  }
  final Map<String, String?> query = <String, String?>{
    'publickey': publicKey,
    'address': one(interface, 'address'),
    'presharedkey': one(peer, 'presharedkey'),
    'mtu': one(interface, 'mtu'),
    'keepalive': one(peer, 'persistentkeepalive'),
    'dns': interface['dns']
        ?.where((String s) => InternetAddress.tryParse(s) != null)
        .join(','),
    'reserved': one(peer, 'reserved') ?? one(interface, 'reserved'),
  };
  return 'wireguard://${Uri.encodeComponent(key)}@$endpoint?'
      '${<String>[for (final MapEntry<String, String?> e in query.entries)
        if (e.value?.isNotEmpty ?? false) '${e.key}=${Uri.encodeComponent(e.value!)}'].join('&')}';
}

/// AmneziaWG's settings (`Jc`, `Jmin`, `S1`, `H1`, `I1`...): a server set up
/// for them answers nothing else.
final RegExp _disguise = RegExp(r'^(jc|jmin|jmax|[shij]\d|itime)$');

/// Whether these ranges carry everything. A config for one office network
/// would come up and hold the rest of the internet back.
bool _wholeInternet(List<String> ranges) =>
    ranges.contains('0.0.0.0/0') ||
    (ranges.contains('0.0.0.0/1') && ranges.contains('128.0.0.0/1'));

/// A Nebula server's own WireGuard on the client pasted links use, which can
/// get it through a network that blocks it.
XrayClientResult serverWireGuard({
  required String privateKeyBase64,
  required WireGuardPeerResult peer,
}) {
  final Uri endpoint = Uri.parse('wg://${peer.publicEndpoint}');
  return XrayClientResult(
    clientId: peer.peerId,
    uuid: '',
    serverAddress: endpoint.host,
    port: endpoint.port,
    sni: '',
    transport: kOwnWireGuard,
    transportSecurity: 'none',
    adBlock: false,
    protocol: kOwnWireGuard,
    password: privateKeyBase64,
    clientDns: _list(peer.clientDns),
    wireGuard: jsonEncode(<String, Object>{
      'address': <String>['${peer.assignedAddress}/32'],
      'publicKey': peer.serverPublicKey,
      'preSharedKey': ?peer.presharedKey,
      'mtu': 1280,
    }),
  );
}

/// Reads `wireguard://key@host:port?publickey=...&address=...`, as v2rayN and
/// v2rayNG share one (`wg://` for short), or null.
ImportedProfile? parseWireGuardLink(String text) {
  final Uri? link = Uri.tryParse(text);
  if (link == null || link.host.isEmpty || link.userInfo.isEmpty) {
    return null;
  }
  final Map<String, String> query = <String, String>{
    for (final MapEntry<String, String> e in link.queryParameters.entries)
      e.key.toLowerCase(): e.value,
  };
  if (query.keys.any(_unknownDisguise)) {
    return null;
  }
  // A `+` in a key is a plus sign; Uri reads it in a query as a space.
  String? key(String? value) => _key(value?.replaceAll(' ', '+'));
  final String? secret = key(Uri.decodeComponent(link.userInfo));
  final String? public = key(query['publickey'] ?? query['peerpublickey']);
  final String shared = query['presharedkey'] ?? query['psk'] ?? '';
  final int port = link.hasPort ? link.port : 51820;
  final List<String> addresses = <String>[
    for (final String a in _list(query['address'] ?? query['ip'])) ?_network(a),
  ];
  final int? mtu = (query['mtu'] ?? '').isEmpty
      ? 1280
      : int.tryParse(query['mtu']!);
  final List<int>? reserved = _reserved(query['reserved'] ?? '');
  // Seconds between keepalive packets; 0 or `off` sends none.
  final String every = query['keepalive'] ?? '';
  final int? keepAlive = every.isEmpty
      ? 25
      : (every == 'off' ? 0 : int.tryParse(every));
  if (secret == null ||
      public == null ||
      (shared.isNotEmpty && key(shared) == null) ||
      port < 1 ||
      port > 65535 ||
      addresses.isEmpty ||
      addresses.length != _list(query['address'] ?? query['ip']).length ||
      mtu == null ||
      mtu < 576 ||
      mtu > 9000 ||
      keepAlive == null ||
      keepAlive < 0 ||
      keepAlive > 65535 ||
      reserved == null) {
    return null;
  }
  final String name = link.hasFragment
      ? Uri.decodeComponent(link.fragment).trim()
      : '';
  return (
    name: name.isEmpty ? link.host : name,
    client: XrayClientResult(
      clientId: 'imported',
      uuid: '',
      serverAddress: link.host,
      port: port,
      sni: '',
      transport: kOwnWireGuard,
      transportSecurity: 'none',
      adBlock: false,
      protocol: kOwnWireGuard,
      password: secret,
      clientDns: <String>[
        for (final String s in _list(query['dns']))
          if (InternetAddress.tryParse(s)?.type == InternetAddressType.IPv4) s,
      ],
      wireGuard: jsonEncode(<String, Object>{
        'address': addresses,
        'publicKey': public,
        if (shared.isNotEmpty) 'preSharedKey': key(shared)!,
        'mtu': mtu,
        if (keepAlive != 25) 'keepAlive': keepAlive,
        if (reserved.isNotEmpty) 'reserved': reserved,
      }),
    ),
  );
}

/// Hiddify's noise (`wnoise`, `ifp`) and AmneziaWG's keys in a link.
bool _unknownDisguise(String key) =>
    _disguise.hasMatch(key) ||
    key.startsWith('wnoise') ||
    key.startsWith('ifp');

List<String> _list(String? value) => <String>[
  for (final String part in (value ?? '').split(','))
    if (part.trim().isNotEmpty) part.trim(),
];

/// A WireGuard key: 32 bytes in Base64, as written by `wg genkey`.
String? _key(String? value) {
  if (value == null) {
    return null;
  }
  try {
    return base64.decode(value).length == 32 ? value : null;
  } on FormatException {
    return null;
  }
}

/// `10.0.0.2` or `10.0.0.2/24` as the address alone with its full prefix:
/// what this device is, not the network around it.
String? _network(String value) {
  final InternetAddress? address = InternetAddress.tryParse(
    value.split('/').first,
  );
  return address == null
      ? null
      : '${address.address}/${address.type == InternetAddressType.IPv4 ? 32 : 128}';
}

/// Cloudflare WARP's three reserved bytes, as `1,2,3` or Base64; empty when
/// there are none, null when it is neither.
List<int>? _reserved(String value) {
  if (value.isEmpty) {
    return const <int>[];
  }
  List<int> bytes;
  try {
    bytes = value.contains(',')
        ? <int>[for (final String b in value.split(',')) int.parse(b.trim())]
        : base64.decode(value.replaceAll(' ', '+'));
  } on FormatException {
    return null;
  }
  return bytes.length == 3 && bytes.every((int b) => b >= 0 && b < 256)
      ? bytes
      : null;
}
