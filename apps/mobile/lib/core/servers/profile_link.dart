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
  // The `fm` and `extra` values are JSON, decoded and encoded again before
  // use, so their line breaks (v2rayNG keeps them as typed) are let through.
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

/// A link's JSON parameters: `fm`, as v2rayNG writes Xray's `finalmask`, and
/// XHTTP's `extra`.
final RegExp _maskParam = RegExp(
  r'([?&])(fm|finalmask|finalMask|extra)=[^&#]*',
);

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

bool _isBase64(String text) {
  try {
    base64.decode(text);
    return true;
  } on FormatException {
    return false;
  }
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

/// The TLS fingerprints the bundled Xray knows by the names links use.
/// `unsafe` (none at all) is for TLS only.
const Set<String> _fingerprints = <String>{
  'chrome',
  'firefox',
  'safari',
  'ios',
  'android',
  'edge',
  '360',
  'qq',
  'random',
  'randomized',
  'randomizednoalpn',
};

final RegExp _hostName = RegExp(r'^[A-Za-z0-9._:\[\]-]+$');
final RegExp _token = RegExp(r'^[A-Za-z0-9_.-]{1,128}$');
final RegExp _span = RegExp(r'^\d{1,9}(-\d{1,9})?$');

const Set<String> _places = <String>{'path', 'cookie', 'header', 'query'};

/// The XHTTP client settings a link's `extra` may hold: a set of the values
/// the engine takes, or what kind of value it is. The two about the look of
/// session names are left to the engine, which has rules between them.
const Map<String, Object> _xhttpExtras = <String, Object>{
  'xPaddingBytes': 'range',
  'xPaddingObfsMode': 'bool',
  'xPaddingKey': 'token',
  'xPaddingHeader': 'token',
  'xPaddingPlacement': <String>{'cookie', 'header', 'query', 'queryInHeader'},
  'xPaddingMethod': <String>{'repeat-x', 'tokenish'},
  'uplinkHTTPMethod': 'token',
  'sessionIDPlacement': _places,
  'sessionIDKey': 'token',
  'seqPlacement': _places,
  'seqKey': 'token',
  'uplinkDataPlacement': <String>{'auto', 'body', 'cookie', 'header'},
  'uplinkDataKey': 'token',
  'uplinkChunkSize': 'range',
  'noGRPCHeader': 'bool',
  'scMaxEachPostBytes': 'range',
  'scMinPostsIntervalMs': 'range',
};
const Set<String> _xmuxRanges = <String>{
  'maxConcurrency',
  'maxConnections',
  'cMaxReuseTimes',
  'hMaxRequestTimes',
  'hMaxReusableSecs',
};

bool _isRange(Object? v) =>
    (v is int && v >= 0) || (v is String && _span.hasMatch(v));

/// The settings in XHTTP's `extra` that a client uses under [mode].
///
/// By name and never as given: a link is a stranger's text, and `extra` can
/// hold settings that reach further than the transport. `downloadSettings`
/// is one: a second server, which nothing around the tunnel knows about; the
/// link's own carries both ways without it. Left out too is a value the
/// engine would not start with, and a name it skips itself.
Map<String, dynamic> _xhttpExtra(String text, String mode) {
  final Object? decoded;
  try {
    decoded = jsonDecode(text.isEmpty ? '{}' : text);
  } on FormatException {
    return const <String, dynamic>{};
  }
  if (decoded is! Map<String, dynamic>) {
    return const <String, dynamic>{};
  }
  // In pieces, each its own request, is the only mode these work in.
  bool fits(String key, Object value) =>
      mode == 'packet-up' ||
      !(key == 'uplinkHTTPMethod' && '$value'.toUpperCase() == 'GET' ||
          key == 'uplinkDataPlacement' &&
              <String>{'cookie', 'header'}.contains(value));
  final Map<String, dynamic> kept = <String, dynamic>{
    for (final MapEntry<String, Object> known in _xhttpExtras.entries)
      if (decoded[known.key] case final Object value
          when fits(known.key, value) &&
              switch (known.value) {
                final Set<String> values => values.contains(value),
                'range' =>
                  _isRange(value) &&
                      // The engine wants some padding.
                      (known.key != 'xPaddingBytes' ||
                          !'$value'
                              .split('-')
                              .any((String n) => int.parse(n) == 0)),
                'bool' => value is bool,
                _ => value is String && _token.hasMatch(value),
              })
        known.key: value,
  };
  if (decoded['headers'] case final Map<String, dynamic> headers) {
    final Map<String, dynamic> good = <String, dynamic>{
      for (final MapEntry<String, dynamic> h in headers.entries)
        if (h.value case final String value
            when _token.hasMatch(h.key) &&
                h.key.toLowerCase() != 'host' &&
                !RegExp(r'[\x00-\x1f\x7f]').hasMatch(value))
          h.key: value,
    };
    if (good.isNotEmpty) {
      kept['headers'] = good;
    }
  }
  if (decoded['xmux'] case final Map<String, dynamic> given) {
    final Map<String, dynamic> xmux = <String, dynamic>{
      for (final String key in _xmuxRanges)
        if (_isRange(given[key])) key: given[key],
      if (given['hKeepAlivePeriod'] case final int seconds)
        'hKeepAlivePeriod': seconds,
    };
    bool limits(String key) =>
        !<Object?>{null, 0, '0', '0-0'}.contains(xmux[key]);
    // One or the other, says the engine.
    if (xmux.isNotEmpty &&
        !(limits('maxConcurrency') && limits('maxConnections'))) {
      kept['xmux'] = xmux;
    }
  }
  return kept;
}

/// How a VLESS, Trojan or VMess link reaches its server.
typedef _Stream = ({
  String transport,
  String security,
  String sni,
  String? path,
  String? serviceName,
  String? fingerprint,
  bool httpDisguise,
  String? ech,
  String? publicKey,
  String? shortId,
  String? mask,
  String? extras,
});

/// Reads [query], under the names a VLESS link uses, or null for what this
/// app cannot connect with. Raw TCP, WebSocket, XHTTP or gRPC; REALITY runs
/// under all but WebSocket. The caller says whether [security] may be none.
_Stream? _streamOf(Map<String, String> query, String address, String security) {
  final String? transport = _transports[(query['type'] ?? 'tcp').toLowerCase()];
  final ({bool ok, Map<String, dynamic>? mask}) mask = _finalMask(query);
  final String? ech = security == 'tls' ? _ech(query) : null;
  if (transport == null ||
      !mask.ok ||
      _insecure(query) ||
      // A lookup (`name+udp://...`) or the keys in Base64; the engine does not
      // start with anything else, a name alone among it.
      (ech != null && !ech.contains('://') && !_isBase64(ech))) {
    return null;
  }
  final bool reality = security == 'reality';
  final bool disguised =
      transport == 'raw' && (query['headerType'] ?? '').toLowerCase() == 'http';
  final String named = (query['sni'] ?? query['peer'] ?? '').trim();
  final String publicKey = query['pbk'] ?? '';
  // REALITY borrows another site's name; without both it has nothing to
  // present and nothing to check.
  if (reality &&
      (transport == 'websocket' || publicKey.isEmpty || named.isEmpty)) {
    return null;
  }
  // A disguise may name several; any of them will do.
  final String host = disguised
      ? (query['host'] ?? '').split(',').first.trim()
      : (query['host'] ?? '').trim();
  final String sni = security != 'none' && named.isNotEmpty
      ? named
      : (host.isEmpty ? address : host);
  final Map<String, dynamic> extras = <String, dynamic>{};
  // Raw TCP has no Host to send. Without TLS, WebSocket and the disguise send
  // the name above.
  final bool sendsHost =
      transport != 'raw' && transport != 'websocket' ||
      security != 'none' && (transport == 'websocket' || disguised);
  if (sendsHost &&
      host.isNotEmpty &&
      host.toLowerCase() !=
          (security == 'none' ? address : sni).toLowerCase()) {
    if (_hostName.hasMatch(host)) {
      extras['host'] = host;
    } else if (!reality) {
      return null;
    }
  }
  if (transport == 'xhttp') {
    final String mode = (query['mode'] ?? '').toLowerCase();
    final Map<String, dynamic> xhttp = <String, dynamic>{
      // `auto` is what the engine does when nothing is said.
      if (<String>{'packet-up', 'stream-up', 'stream-one'}.contains(mode))
        'mode': mode,
      ..._xhttpExtra(query['extra'] ?? '', mode),
    };
    if (xhttp.isNotEmpty) {
      extras['xhttp'] = xhttp;
    }
    // Only here: the engine sets it itself for the other transports.
    final List<String> alpn = <String>[
      if (security == 'tls')
        for (final String p in (query['alpn'] ?? '').split(','))
          if (<String>{'h3', 'h2', 'http/1.1'}.contains(p.trim())) p.trim(),
    ];
    if (alpn.isNotEmpty) {
      extras['alpn'] = alpn;
    }
  }
  if (transport == 'grpc' && (query['mode'] ?? '').toLowerCase() == 'multi') {
    extras['multiMode'] = true;
  }
  final String path = query['path'] ?? '';
  final String fingerprint = (query['fp'] ?? '').trim().toLowerCase();
  return (
    transport: transport,
    security: security,
    sni: sni,
    path: transport == 'grpc' || (transport == 'raw' && !disguised)
        ? null
        : (path.isEmpty ? '/' : path),
    serviceName: transport == 'grpc' ? (query['serviceName'] ?? '') : null,
    fingerprint:
        _fingerprints.contains(fingerprint) ||
            (fingerprint == 'unsafe' && !reality)
        ? fingerprint
        : null,
    httpDisguise: disguised,
    ech: ech,
    publicKey: reality ? publicKey : null,
    shortId: reality ? (query['sid'] ?? '') : null,
    mask: _maskJson(mask.mask),
    extras: extras.isEmpty ? null : jsonEncode(extras),
  );
}

ImportedProfile _profileOver(
  _Stream stream, {
  required String protocol,
  required String name,
  required String address,
  required int port,
  String uuid = '',
  String? password,
  String? flow,
  String? encryption,
}) => (
  name: name,
  client: XrayClientResult(
    // Nothing on a server answers to this; it only has to be stable.
    clientId: 'imported',
    uuid: uuid.toLowerCase(),
    protocol: protocol,
    password: password,
    serverAddress: address,
    port: port,
    sni: stream.sni,
    transport: stream.transport,
    transportSecurity: stream.security,
    adBlock: false,
    flow: flow,
    encryption: encryption,
    path: stream.path,
    serviceName: stream.serviceName,
    fingerprint: stream.fingerprint,
    httpDisguise: stream.httpDisguise,
    echConfigList: stream.ech,
    realityPublicKey: stream.publicKey,
    realityShortId: stream.shortId,
    finalMask: stream.mask,
    linkExtras: stream.extras,
  ),
);

/// VLESS Encryption's client string: how it looks, how it resumes, its keys.
final RegExp _vlessEncryption = RegExp(
  r'^mlkem768x25519plus\.(native|xorpub|random)\.(0rtt|1rtt)\.[A-Za-z0-9._-]+$',
);

/// Reads a `vless://` link: inside TLS or REALITY, or encrypting on its own
/// (VLESS Encryption), with or without either around it.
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
  final String security = switch ((query['security'] ?? '').toLowerCase()) {
    '' => 'none',
    final String given => given,
  };
  final String encryption = switch (query['encryption'] ?? '') {
    '' => 'none',
    final String given => given,
  };
  final bool encrypted = encryption != 'none';
  final String flow = query['flow'] ?? '';
  if (!<String>{'tls', 'reality', if (encrypted) 'none'}.contains(security) ||
      (encrypted && !_vlessEncryption.hasMatch(encryption))) {
    return null;
  }
  final _Stream? stream = _streamOf(query, address, security);
  if (stream == null ||
      // Vision runs on raw TCP only; any other flow is refused.
      (flow.isNotEmpty &&
          (flow != 'xtls-rprx-vision' || stream.transport != 'raw'))) {
    return null;
  }
  return _profileOver(
    stream,
    protocol: 'vless',
    name: _nameOf(link, security == 'tls' ? stream.sni : address),
    address: address,
    port: port,
    uuid: id,
    flow: flow.isEmpty ? null : flow,
    encryption: encrypted ? encryption : null,
  );
}

/// `trojan://password@host:port?type=ws&sni=...#name`: always TLS or REALITY.
ImportedProfile? _parseTrojan(String text) {
  final Uri? link = Uri.tryParse(text);
  if (link == null) {
    return null;
  }
  final String password = Uri.decodeComponent(link.userInfo);
  final String address = link.host;
  final int? port = _port(link, text);
  final Map<String, String> query = link.queryParameters;
  final String security = (query['security'] ?? 'tls').toLowerCase();
  if (password.isEmpty ||
      address.isEmpty ||
      port == null ||
      !<String>{'tls', 'reality'}.contains(security)) {
    return null;
  }
  final _Stream? stream = _streamOf(query, address, security);
  return stream == null
      ? null
      : _profileOver(
          stream,
          protocol: 'trojan',
          name: _nameOf(link, stream.sni),
          address: address,
          port: port,
          password: password,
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
final RegExp _severalPorts = RegExp(
  r'^([^/?#]*@(?:\[[^\]]*\]|[^:/?#]*)):(\d{1,5})((?:-\d{1,5})?(?:,\d{1,5}(?:-\d{1,5})?)*)(/?)(\?[^#]*)?(#.*)?$',
);

/// A Hysteria2 link with its ports the official way, several in the address
/// (`host:443,20000-50000`), as one with a single port there and the rest
/// under `mport`; any other link as it is.
String withOnePort(String link) {
  final int at = link.indexOf('://') + 3;
  if (!<String>{
    'hysteria2://',
    'hy2://',
  }.contains(link.substring(0, at).toLowerCase())) {
    return link;
  }
  final RegExpMatch? m = _severalPorts.firstMatch(link.substring(at));
  if (m == null || m[3]!.isEmpty) {
    return link;
  }
  final String query = m[5] ?? '';
  return '${link.substring(0, at)}${m[1]}:${m[2]}${m[4]}'
      '${query.isEmpty ? '?' : '$query&'}'
      'mport=${m[2]}${m[3]}${m[6] ?? ''}';
}

/// A speed in Mbit/s: whole, and one a line could have.
int? _mbps(String? text) {
  final int? speed = int.tryParse((text ?? '').trim());
  return speed == null || speed < 1 || speed > 100000 ? null : speed;
}

ImportedProfile? _parseHysteria2(String text) {
  final Uri? link = Uri.tryParse(withOnePort(text));
  if (link == null) {
    return null;
  }
  final String auth = Uri.decodeComponent(link.userInfo);
  final int? port = _port(link, text);
  final Map<String, String> query = link.queryParameters;
  String obfs = (query['obfs'] ?? '').toLowerCase();
  if (obfs == 'none') {
    obfs = '';
  }
  String obfsPassword = query['obfs-password'] ?? '';
  String? packetSize = obfs != 'gecko'
      ? null
      : _range('${query['minPacketSize']}-${query['maxPacketSize']}');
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
  final Map<String, int> speeds = <String, int>{
    'up': ?_mbps(query['upmbps']),
    'down': ?_mbps(query['downmbps']),
  };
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
      linkExtras: speeds.isEmpty ? null : jsonEncode(speeds),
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
/// Raw TCP may wear Xray's HTTP header disguise (`type: http`). The cipher
/// (`scy`) is the client's to choose and a server takes any, so this app uses
/// its own choice, a safe one, whatever the link names.
///
/// Refused: a non-zero `aid` (the old MD5 handshake Xray no longer speaks),
/// another header disguise, and skipping the certificate check.
ImportedProfile? _parseVmess(String text) {
  final String? json = _base64Text(
    text.substring('vmess://'.length).split('#').first.trim(),
  );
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
  String field(String key) => switch (fields[key]) {
    null => '',
    final Map<dynamic, dynamic> map => jsonEncode(map),
    final Object value => '$value'.trim(),
  };
  final String id = field('id');
  final String address = field('add');
  final int? port = int.tryParse(field('port'));
  final String net = field('net').isEmpty ? 'tcp' : field('net').toLowerCase();
  final String security = field('tls').isEmpty
      ? 'none'
      : field('tls').toLowerCase();
  // The header disguise on raw TCP; on the others, the mode if anything.
  final String type = field('type').toLowerCase();
  final bool raw = _transports[net] == 'raw';
  if (!_uuid.hasMatch(id) ||
      address.isEmpty ||
      port == null ||
      port <= 0 ||
      port > 65535 ||
      !<String>{'', '0'}.contains(field('aid')) ||
      (raw && !<String>{'', 'none', '---', 'http'}.contains(type)) ||
      !<String>{'none', 'tls'}.contains(security)) {
    return null;
  }
  final _Stream? stream = _streamOf(
    <String, String>{
      'type': net,
      if (raw) 'headerType': type else 'mode': type,
      if (net == 'grpc')
        'serviceName': field('path')
      else
        'path': field('path'),
      for (final String key in <String>[
        'host',
        'sni',
        'fp',
        'alpn',
        'ech',
        'extra',
        'fm',
        'allowInsecure',
      ])
        key: field(key),
    },
    address,
    security,
  );
  if (stream == null) {
    return null;
  }
  final String name = field('ps');
  return _profileOver(
    stream,
    protocol: 'vmess',
    name: name.isEmpty ? stream.sni : name,
    address: address,
    port: port,
    uuid: id,
  );
}
