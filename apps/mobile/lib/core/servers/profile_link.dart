import 'dart:convert';

import 'dns_tunnel_link.dart';
import 'server_repository.dart';
import 'wireguard_link.dart';

/// A connection somebody made elsewhere and shared as a link: a Cloudflare
/// Worker's `vless://`, typically, or a line of a subscription.
typedef ImportedProfile = ({String name, XrayClientResult client});

final RegExp _uuid = RegExp(
  r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
);

const Map<String, String> _transports = <String, String>{
  'ws': 'websocket',
  'xhttp': 'xhttp',
  'splithttp': 'xhttp',
  'grpc': 'grpc',
  'tcp': 'raw',
  'raw': 'raw',
};

/// The Shadowsocks ciphers Xray-core speaks, under the names it uses.
/// Stream ciphers and `none` are refused: neither protects anything.
const Map<String, String> _ssMethods = <String, String>{
  'aes-128-gcm': 'aes-128-gcm',
  'aes-256-gcm': 'aes-256-gcm',
  'chacha20-poly1305': 'chacha20-poly1305',
  'chacha20-ietf-poly1305': 'chacha20-poly1305',
  'xchacha20-poly1305': 'xchacha20-poly1305',
  'xchacha20-ietf-poly1305': 'xchacha20-poly1305',
  '2022-blake3-aes-128-gcm': '2022-blake3-aes-128-gcm',
  '2022-blake3-aes-256-gcm': '2022-blake3-aes-256-gcm',
  '2022-blake3-chacha20-poly1305': '2022-blake3-chacha20-poly1305',
};

/// Reads any link this app can connect with, or null.
///
/// Strict on purpose: a link read loosely becomes a tunnel that comes up and
/// carries nothing, or one that quietly drops a protection the link asked
/// for. What the config this app writes cannot express is refused, never
/// approximated -- and certificate checks are never turned off, so a link
/// asking for `insecure`/`allowInsecure` is refused rather than obeyed.
ImportedProfile? parseLink(String text) {
  // Control characters, literal or percent-encoded, have no place in a
  // share link and were a way into the configs built from it.
  // The `fm` value is JSON and is decoded and encoded again before it is
  // used, so its line breaks (v2rayNG keeps a mask as typed) are let through.
  if (RegExp(r'[\x00-\x1f\x7f]|%(0[0-9a-fA-F]|1[0-9a-fA-F]|7[fF])')
      .hasMatch(text.trim().replaceAll(_maskParam, r'$1'))) {
    return null;
  }
  final String trimmed = text.trim();
  final int colon = trimmed.indexOf('://');
  if (colon <= 0) {
    return null;
  }
  try {
    return switch (trimmed.substring(0, colon).toLowerCase()) {
      'vless' => parseVlessLink(trimmed),
      'trojan' => _parseTrojan(trimmed),
      'ss' => _parseShadowsocks(trimmed),
      'hysteria2' || 'hy2' => _parseHysteria2(trimmed),
      'vmess' => _parseVmess(trimmed),
      'wireguard' || 'wg' => parseWireGuardLink(trimmed),
      'cottendns' ||
      'stormdns' ||
      'masterdns' ||
      'soar' => parseDnsTunnelLink(trimmed),
      _ => null,
    };
  } on ArgumentError {
    // A stray percent sign.
    return null;
  } on FormatException {
    // Escaped bytes that are not UTF-8. Thrown on, one such link failed the
    // whole subscription it came in.
    return null;
  }
}

/// A link's `fm` parameter, as v2rayNG writes Xray's `finalmask`.
final RegExp _maskParam = RegExp(r'([?&])(fm|finalmask|finalMask)=[^&#]*');

/// The mask types the bundled Xray-core (v26.11.9) builds, per direction.
const Set<String> _tcpMasks = <String>{
  'filter',
  'header-custom',
  'fragment',
  'sudoku',
  'xmc',
};
const Set<String> _udpMasks = <String>{
  'filter',
  'header-custom',
  'mkcp-legacy',
  'noise',
  'salamander',
  'sudoku',
  'xdns',
  'xicmp',
  'realm',
  'udphop',
};

/// The link's Xray `finalmask` (`fm`): null when the link has none, and
/// `(ok: false)` when it has one the engine could not run -- not JSON, a
/// key or mask type the bundled Xray does not know, or too large. Such a
/// link is refused: connected without its mask, it would look connected and
/// carry nothing.
({bool ok, Map<String, dynamic>? mask}) _finalMask(Map<String, String> query) {
  const ({bool ok, Map<String, dynamic>? mask}) refused = (
    ok: false,
    mask: null,
  );
  final String raw =
      (query['fm'] ?? query['finalmask'] ?? query['finalMask'] ?? '').trim();
  if (raw.isEmpty) {
    return (ok: true, mask: null);
  }
  if (raw.length > 16384) {
    return refused;
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } on FormatException {
    return refused;
  }
  if (decoded is! Map<String, dynamic> || decoded.isEmpty) {
    return refused;
  }
  for (final MapEntry<String, dynamic> entry in decoded.entries) {
    if (entry.key == 'quicParams') {
      if (entry.value is! Map) {
        return refused;
      }
      continue;
    }
    final Set<String>? known = switch (entry.key) {
      'tcp' => _tcpMasks,
      'udp' => _udpMasks,
      _ => null,
    };
    final Object? masks = entry.value;
    if (known == null ||
        masks is! List ||
        masks.any(
          (Object? m) =>
              m is! Map ||
              !known.contains(m['type']) ||
              (m['settings'] != null && m['settings'] is! Map),
        )) {
      return refused;
    }
  }
  return (ok: true, mask: decoded);
}

/// [mask] as stored on the profile: compact JSON, or null.
String? _maskJson(Map<String, dynamic>? mask) =>
    mask == null ? null : jsonEncode(mask);

/// The link's Encrypted Client Hello setting (Xray's `echConfigList`), as
/// v2rayN and v2rayNG write it: `ech=cloudflare-ech.com+udp://1.1.1.1`.
/// Dropped, a Cloudflare link carried nothing from Iran where the same link
/// worked in v2rayN.
String? _ech(Map<String, String> query) {
  final String value = (query['ech'] ?? '').trim();
  return value.isEmpty ? null : value;
}

bool _insecure(Map<String, String> query) =>
    <String>['insecure', 'allowInsecure', 'allow_insecure'].any(
      (String key) => <String>{'1', 'true'}.contains(query[key]?.toLowerCase()),
    );

String _nameOf(Uri link, String fallback) {
  try {
    final String name = Uri.decodeComponent(link.fragment).trim();
    return name.isEmpty ? fallback : name;
  } on FormatException {
    // Named in an older encoding: the link works without its name.
    return fallback;
  }
}

/// Port from the link, refusing what `Uri` would silently turn into 443:
/// ":0", and a port range for Hysteria2 port hopping.
int? _port(Uri link, String text, {int fallback = 443}) {
  if (RegExp(r'@[^/?#]*:0+([/?#]|$)').hasMatch(text)) {
    return null;
  }
  final int port = link.hasPort ? link.port : fallback;
  return port > 0 && port <= 65535 ? port : null;
}

/// The TLS name and the `Host` a TLS link connects with, or null when they
/// differ -- the config this app writes sends one name for both.
String? _sniFor(Map<String, String> query, String address) {
  final String host = query['host'] ?? '';
  final String sni = switch (query['sni'] ?? query['peer'] ?? '') {
    '' => host.isEmpty ? address : host,
    final String named => named,
  };
  if (host.isNotEmpty && host.toLowerCase() != sni.toLowerCase()) {
    return null;
  }
  return sni;
}

/// Reads a `vless://` link: WebSocket, XHTTP or gRPC inside TLS, raw TCP
/// inside TLS, or raw TCP inside REALITY (with or without the Vision flow).
ImportedProfile? parseVlessLink(String text) {
  final Uri? link = Uri.tryParse(text.trim());
  if (link == null || link.scheme.toLowerCase() != 'vless') {
    return null;
  }
  final String id = Uri.decodeComponent(link.userInfo);
  final String address = link.host;
  final int? port = _port(link, text.trim());
  if (!_uuid.hasMatch(id) || address.isEmpty || port == null) {
    return null;
  }
  final Map<String, String> query = link.queryParameters;
  final ({bool ok, Map<String, dynamic>? mask}) mask = _finalMask(query);
  if (!mask.ok) {
    return null;
  }
  final String? transport = _transports[(query['type'] ?? 'tcp').toLowerCase()];
  final String security = (query['security'] ?? '').toLowerCase();
  final String flow = query['flow'] ?? '';
  final String encryption = query['encryption'] ?? 'none';
  if (encryption != 'none') {
    // VLESS Encryption (`mlkem768x25519plus...`): VLESS encrypting on its
    // own, with no TLS around it, as Nebula's own vless-enc profile.
    return _vlessEncryption(link, text, id, address, port, query, encryption);
  }
  if (transport == null ||
      _insecure(query) ||
      !<String>{'tls', 'reality'}.contains(security) ||
      // Vision runs on raw TCP only; any other flow is refused.
      (flow.isNotEmpty && (flow != 'xtls-rprx-vision' || transport != 'raw'))) {
    return null;
  }
  final String path = query['path'] ?? '';
  if (security == 'reality') {
    final String publicKey = query['pbk'] ?? '';
    final String sni = query['sni'] ?? '';
    // REALITY borrows another site's name; without both it has nothing to
    // present and nothing to check.
    // Raw TCP (with or without Vision) or XHTTP, as Nebula's own
    // vless-reality-xhttp profile and its subscription links are.
    if (!<String>{'raw', 'xhttp'}.contains(transport) ||
        publicKey.isEmpty ||
        sni.isEmpty) {
      return null;
    }
    return (
      name: _nameOf(link, address),
      client: XrayClientResult(
        clientId: 'imported',
        uuid: id.toLowerCase(),
        serverAddress: address,
        port: port,
        sni: sni,
        transport: transport,
        path: transport == 'xhttp' ? (path.isEmpty ? '/' : path) : null,
        transportSecurity: 'reality',
        adBlock: false,
        flow: flow.isEmpty ? null : flow,
        realityPublicKey: publicKey,
        realityShortId: query['sid'] ?? '',
        fingerprint: query['fp'],
        finalMask: _maskJson(mask.mask),
      ),
    );
  }
  final String? sni = _sniFor(query, address);
  if (sni == null) {
    return null;
  }
  return (
    name: _nameOf(link, sni),
    client: XrayClientResult(
      // Nothing on a server answers to this; it only has to be stable.
      clientId: 'imported',
      uuid: id.toLowerCase(),
      serverAddress: address,
      port: port,
      sni: sni,
      transport: transport,
      transportSecurity: 'tls',
      adBlock: false,
      flow: flow.isEmpty ? null : flow,
      path: switch (transport) {
        'grpc' || 'raw' => null,
        _ => path.isEmpty ? '/' : path,
      },
      serviceName: transport == 'grpc' ? (query['serviceName'] ?? '') : null,
      echConfigList: _ech(query),
      finalMask: _maskJson(mask.mask),
    ),
  );
}

ImportedProfile? _vlessEncryption(
  Uri link,
  String text,
  String id,
  String address,
  int port,
  Map<String, String> query,
  String encryption,
) {
  final String? transport = _transports[(query['type'] ?? 'tcp').toLowerCase()];
  final String flow = query['flow'] ?? '';
  if (transport != 'raw' ||
      !<String>{'', 'none'}.contains((query['security'] ?? '').toLowerCase()) ||
      !encryption.startsWith('mlkem768x25519plus.') ||
      (flow.isNotEmpty && flow != 'xtls-rprx-vision')) {
    return null;
  }
  return (
    name: _nameOf(link, address),
    client: XrayClientResult(
      clientId: 'imported',
      uuid: id.toLowerCase(),
      serverAddress: address,
      port: port,
      sni: address,
      transport: 'raw',
      transportSecurity: 'none',
      adBlock: false,
      encryption: encryption,
      flow: flow.isEmpty ? null : flow,
      finalMask: _maskJson(_finalMask(query).mask),
    ),
  );
}

/// `trojan://password@host:port?type=ws&sni=...#name`: always TLS.
ImportedProfile? _parseTrojan(String text) {
  final Uri? link = Uri.tryParse(text);
  if (link == null) {
    return null;
  }
  final String password = Uri.decodeComponent(link.userInfo);
  final String address = link.host;
  final int? port = _port(link, text);
  final Map<String, String> query = link.queryParameters;
  final String? transport = _transports[(query['type'] ?? 'tcp').toLowerCase()];
  final String security = (query['security'] ?? 'tls').toLowerCase();
  final ({bool ok, Map<String, dynamic>? mask}) mask = _finalMask(query);
  if (!mask.ok ||
      password.isEmpty ||
      address.isEmpty ||
      port == null ||
      transport == null ||
      security != 'tls' ||
      _insecure(query)) {
    return null;
  }
  final String? sni = _sniFor(query, address);
  if (sni == null) {
    return null;
  }
  final String path = query['path'] ?? '';
  return (
    name: _nameOf(link, sni),
    client: XrayClientResult(
      clientId: 'imported',
      uuid: '',
      protocol: 'trojan',
      password: password,
      serverAddress: address,
      port: port,
      sni: sni,
      transport: transport,
      transportSecurity: 'tls',
      adBlock: false,
      path: switch (transport) {
        'grpc' || 'raw' => null,
        _ => path.isEmpty ? '/' : path,
      },
      serviceName: transport == 'grpc' ? (query['serviceName'] ?? '') : null,
      echConfigList: _ech(query),
      finalMask: _maskJson(mask.mask),
    ),
  );
}

String? _base64Text(String text) {
  String compact = text.replaceAll('-', '+').replaceAll('_', '/');
  compact = compact.padRight((compact.length + 3) ~/ 4 * 4, '=');
  try {
    return utf8.decode(base64.decode(compact));
  } on FormatException {
    return null;
  }
}

/// Whether [password] is a key the 2022 cipher [method] takes: 16 or 32 bytes
/// in Base64, or several joined by colons. The engine starts with no other.
bool _is2022Key(String method, String password) {
  final int length = method.contains('aes-128') ? 16 : 32;
  return password.split(':').every((String key) {
    try {
      return base64.decode(key).length == length;
    } on FormatException {
      return false;
    }
  });
}

/// `ss://`, in SIP002 form (`ss://base64(method:password)@host:port`, or
/// the user info in plain text) or the older all-Base64 form. A plugin is
/// refused: the app runs none.
ImportedProfile? _parseShadowsocks(String text) {
  String body = text.substring(text.indexOf('://') + 3);
  final int hash = body.indexOf('#');
  final String fragment = hash >= 0 ? body.substring(hash) : '';
  if (hash >= 0) {
    body = body.substring(0, hash);
  }
  if (!body.contains('@')) {
    // Old form: everything before the name is Base64.
    final String? decoded = _base64Text(body.split('?').first);
    if (decoded == null) {
      return null;
    }
    body = decoded;
  }
  final Uri? link = Uri.tryParse('ss://$body$fragment');
  if (link == null || link.queryParameters.containsKey('plugin')) {
    return null;
  }
  String userInfo = Uri.decodeComponent(link.userInfo);
  if (!userInfo.contains(':')) {
    userInfo = _base64Text(userInfo) ?? '';
  }
  final int split = userInfo.indexOf(':');
  final String? method = split > 0
      ? _ssMethods[userInfo.substring(0, split).toLowerCase()]
      : null;
  final String password = split > 0 ? userInfo.substring(split + 1) : '';
  final int? port = link.hasPort ? link.port : null;
  final ({bool ok, Map<String, dynamic>? mask}) mask = _finalMask(
    link.queryParameters,
  );
  if (!mask.ok ||
      method == null ||
      password.isEmpty ||
      (method.startsWith('2022-') && !_is2022Key(method, password)) ||
      link.host.isEmpty ||
      port == null) {
    return null;
  }
  return (
    name: _nameOf(link, link.host),
    client: XrayClientResult(
      clientId: 'imported',
      uuid: '',
      protocol: 'shadowsocks',
      password: password,
      method: method,
      serverAddress: link.host,
      port: port,
      sni: link.host,
      transport: 'raw',
      transportSecurity: 'none',
      adBlock: false,
      finalMask: _maskJson(mask.mask),
    ),
  );
}

/// `hysteria2://auth@host:port/?sni=...&obfs=salamander&obfs-password=...`.
/// Salamander or Gecko obfuscation and port hopping (`mport`) are kept, from
/// the link's own parameters or from its `fm` mask as v2rayNG writes it.
/// Hysteria2 runs on the reference client, so a mask it has no equivalent
/// for is refused.
ImportedProfile? _parseHysteria2(String text) {
  final Uri? link = Uri.tryParse(text);
  if (link == null) {
    return null;
  }
  final String auth = Uri.decodeComponent(link.userInfo);
  final int? port = _port(link, text);
  final Map<String, String> query = link.queryParameters;
  String obfs = (query['obfs'] ?? '').toLowerCase();
  String obfsPassword = query['obfs-password'] ?? '';
  String? packetSize;
  // Port hopping, as Nebula's own links and v2rayNG write it: "20000-50000"
  // or several, comma-separated.
  String? hop = query['mport'];
  final ({bool ok, Map<String, dynamic>? mask}) mask = _finalMask(query);
  if (!mask.ok) {
    return null;
  }
  for (final MapEntry<String, dynamic> entry
      in (mask.mask ?? const <String, dynamic>{}).entries) {
    // QUIC tuning has no bearing on reaching the server; the reference
    // client keeps its own.
    if (entry.key == 'quicParams') {
      continue;
    }
    if (entry.key != 'udp') {
      return null;
    }
    for (final Object? item in entry.value as List<dynamic>) {
      final Map<dynamic, dynamic> m = item! as Map<dynamic, dynamic>;
      final Map<dynamic, dynamic> settings =
          (m['settings'] as Map<dynamic, dynamic>?) ??
          const <String, dynamic>{};
      switch (m['type']) {
        case 'salamander' when obfs.isEmpty:
          obfsPassword = '${settings['password'] ?? ''}';
          // Xray's Salamander with a packet size is Gecko.
          final Object? size = settings['packetSize'];
          obfs = size == null ? 'salamander' : 'gecko';
          packetSize = size == null ? null : _range(size);
          if (size != null && packetSize == null) {
            return null;
          }
        case 'udphop' when hop == null:
          final String? ports = _ports(settings['remotePorts']);
          if (ports == null) {
            return null;
          }
          hop = ports;
        default:
          return null;
      }
    }
  }
  if (auth.isEmpty ||
      link.host.isEmpty ||
      port == null ||
      _insecure(query) ||
      (hop != null && !_portRanges.hasMatch(hop)) ||
      (obfs.isNotEmpty &&
          (!<String>{'salamander', 'gecko'}.contains(obfs) ||
              obfsPassword.isEmpty))) {
    return null;
  }
  final String sni = query['sni'] ?? query['peer'] ?? link.host;
  return (
    name: _nameOf(link, sni),
    client: XrayClientResult(
      clientId: 'imported',
      uuid: auth,
      serverAddress: link.host,
      port: port,
      sni: sni,
      transport: 'hysteria',
      transportSecurity: 'tls',
      adBlock: false,
      obfsPassword: obfs.isEmpty ? null : obfsPassword,
      obfsType: obfs == 'gecko' ? 'gecko' : null,
      obfsPacketSize: packetSize,
      portHop: hop,
    ),
  );
}

/// Xray's range value (`1200`, `"1000-1400"`) as "min-max", or null.
String? _range(Object? value) {
  final RegExpMatch? m = RegExp(r'^(\d{1,4})(?:-(\d{1,4}))?$')
      .firstMatch('$value'.trim());
  if (m == null) {
    return null;
  }
  final int from = int.parse(m.group(1)!);
  final int to = int.parse(m.group(2) ?? m.group(1)!);
  return from > 0 && from <= to && to <= 2048 ? '$from-$to' : null;
}

/// Xray's port list (`20000`, `"20000-50000"`, `[443, "2000-3000"]`) as the
/// comma-separated ranges the reference client takes, or null.
String? _ports(Object? value) {
  final List<Object?> parts = value is List ? value : <Object?>[value];
  final String joined = parts
      .map((Object? p) => '$p'.trim().replaceAll(' ', ''))
      .join(',');
  return value != null && _portRanges.hasMatch(joined) ? joined : null;
}

final RegExp _portRanges = RegExp(
  r'^\d{1,5}(-\d{1,5})?(,\d{1,5}(-\d{1,5})?)*$',
);

/// `vmess://` + Base64 of v2rayN's JSON (`add`, `port`, `id`, `net`, `tls`,
/// `host`, `path`, ...). WebSocket, XHTTP, gRPC or raw TCP, with TLS or
/// without (VMess encrypts on its own).
///
/// Raw TCP may wear Xray's HTTP header disguise (`type: http`).
///
/// Refused: a non-zero `aid` (the old MD5 handshake Xray no longer speaks),
/// a cipher other than auto, a header type other than none or http, skipping the
/// certificate check, and a TLS name that differs from the `Host`.
ImportedProfile? _parseVmess(String text) {
  final String? json = _base64Text(text.substring('vmess://'.length).trim());
  if (json == null) {
    return null;
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(json);
  } on FormatException {
    return null;
  }
  if (decoded is! Map<String, dynamic>) {
    return null;
  }
  final Map<String, dynamic> fields = decoded;
  String field(String key) => '${fields[key] ?? ''}'.trim();
  final String id = field('id');
  final String address = field('add');
  final int? port = int.tryParse(field('port'));
  final String? transport =
      _transports[(field('net').isEmpty ? 'tcp' : field('net')).toLowerCase()];
  final String security = field('tls').toLowerCase();
  final String cipher = field('scy').toLowerCase();
  final String header = field('type').toLowerCase();
  if (!_uuid.hasMatch(id) ||
      address.isEmpty ||
      port == null ||
      port <= 0 ||
      port > 65535 ||
      transport == null ||
      !<String>{'', '0'}.contains(field('aid')) ||
      !<String>{'', 'auto'}.contains(cipher) ||
      (transport == 'raw' && !<String>{'', 'none', 'http'}.contains(header)) ||
      (transport != 'raw' && !<String>{'', 'none'}.contains(header)) ||
      !<String>{'', 'none', 'tls'}.contains(security) ||
      <String>{'1', 'true'}.contains(field('allowInsecure').toLowerCase())) {
    return null;
  }
  final ({bool ok, Map<String, dynamic>? mask}) mask = _finalMask(
    <String, String>{
      'fm': fields['fm'] is Map ? jsonEncode(fields['fm']) : field('fm'),
    },
  );
  if (!mask.ok) {
    return null;
  }
  final String host = field('host');
  final bool tls = security == 'tls';
  final String? sni = tls
      ? _sniFor(<String, String>{'host': host, 'sni': field('sni')}, address)
      : (host.isEmpty ? address : host);
  if (sni == null) {
    return null;
  }
  final String path = field('path');
  final String name = field('ps');
  return (
    name: name.isEmpty ? sni : name,
    client: XrayClientResult(
      clientId: 'imported',
      uuid: id.toLowerCase(),
      protocol: 'vmess',
      serverAddress: address,
      port: port,
      // Without TLS this is the WebSocket's Host, sent as given.
      sni: sni,
      transport: transport,
      transportSecurity: tls ? 'tls' : 'none',
      adBlock: false,
      path: switch (transport) {
        'raw' when header == 'http' => path.isEmpty ? '/' : path,
        'grpc' || 'raw' => null,
        _ => path.isEmpty ? '/' : path,
      },
      serviceName: transport == 'grpc' ? path : null,
      fingerprint: field('fp').isEmpty ? null : field('fp'),
      httpDisguise: transport == 'raw' && header == 'http',
      finalMask: _maskJson(mask.mask),
    ),
  );
}
