import 'dart:convert';
import 'dart:io';

import 'profile_link.dart';
import 'server_repository.dart';

/// The protocol a pasted DNS tunnel has: Xray hands its traffic to the
/// engine's SOCKS port, and the engine's server is the exit. A Nebula
/// server's DNS tunnel only carries a VLESS connection to that server.
const String kOwnDnsTunnel = 'own-dns-tunnel';

/// Which engine runs each link. MasterDNS servers speak StormDNS's protocol,
/// and other apps open their links with it too.
const Map<String, String> _engineOf = <String, String>{
  'cottendns': 'cottendns',
  'stormdns': 'stormdns',
  'masterdns': 'stormdns',
  'soar': 'soar',
};

/// More would each be a route of their own on a computer.
const int _maxResolvers = 64;

/// A `cottendns://`, `stormdns://`, `masterdns://` or `soar://` link: base64 of
/// a JSON profile naming the server's domain, its key and how it encrypts (Soar:
/// its public key, which settles that by itself). Null for
/// anything else, or a value the engine's config could not hold.
ImportedProfile? parseDnsTunnelLink(String link) {
  final int at = link.indexOf('://');
  final String? engine = _engineOf[link.substring(0, at).toLowerCase()];
  final String body = link
      .substring(at + 3)
      .split(RegExp('[?#]'))
      .first
      .replaceAll('-', '+')
      .replaceAll('_', '/')
      .replaceAll('=', '');
  final Object? root = jsonDecode(
    utf8.decode(base64.decode(body.padRight((body.length + 3) ~/ 4 * 4, '='))),
  );
  if (engine == null ||
      root is! Map<String, dynamic> ||
      root['schema'] != 'whitedns.profile' ||
      (root['version'] ?? 1) != 1) {
    return null;
  }
  final Object? profile = root['profile'];
  final Object? server = profile is Map<String, dynamic>
      ? profile['server']
      : null;
  if (profile is! Map<String, dynamic> || server is! Map<String, dynamic>) {
    return null;
  }
  final String domain = '${server['domain'] ?? ''}'.trim().replaceFirst(
    RegExp(r'\.$'),
    '',
  );
  final bool soar = engine == 'soar';
  final String key = '${server[soar ? 'public_key' : 'encryption_key'] ?? ''}'
      .trim();
  final Object? method = soar ? 0 : server['encryption_method'];
  if (domain.length > 253 ||
      !_domain.hasMatch(domain) ||
      !(soar ? _publicKey : _printable).hasMatch(key) ||
      method is! int ||
      method < 0 ||
      method > 5) {
    return null;
  }
  final Object? resolvers = profile['resolvers'];
  final String name = '${profile['name'] ?? ''}'.trim();
  return (
    name: name.isEmpty ? domain : name,
    client: XrayClientResult(
      clientId: 'imported',
      uuid: '',
      serverAddress: domain,
      port: 53,
      sni: '',
      transport: engine,
      transportSecurity: 'none',
      adBlock: false,
      protocol: kOwnDnsTunnel,
      password: key,
      dnsTunnel: jsonEncode(<String, Object>{
        'domains': <String>[domain],
        'key': key,
        'encryption_method': method,
        'server_code': kOwnDnsTunnel,
        'engine': engine,
        'resolvers': <String>[
          if (resolvers is List)
            for (final Object? r in resolvers.take(_maxResolvers))
              if (r is String && _isResolver(r.trim())) r.trim(),
        ],
      }),
    ),
  );
}

final RegExp _domain = RegExp(
  r'^([a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?\.)+[a-z0-9-]{2,63}$',
  caseSensitive: false,
);

/// No line break: the key becomes a line of the engine's config file.
final RegExp _printable = RegExp(r'^[\x21-\x7e]{1,512}$');

/// 32 bytes in base64.
final RegExp _publicKey = RegExp(r'^[A-Za-z0-9+/]{43}=$');

/// An IPv4 address, with or without a port.
bool _isResolver(String text) {
  final List<String> parts = text.split(':');
  final int? port = parts.length == 2 ? int.tryParse(parts.last) : 53;
  return parts.length <= 2 &&
      port != null &&
      port > 0 &&
      port < 65536 &&
      InternetAddress.tryParse(parts.first)?.type == InternetAddressType.IPv4;
}
