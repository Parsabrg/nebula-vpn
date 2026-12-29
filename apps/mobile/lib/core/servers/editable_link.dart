import 'dart:convert';
import 'dart:io';

import 'profile_link.dart';

/// One thing about a connection that can be changed by hand. [choices] are
/// the values this app connects with; without them it is free text.
typedef LinkField = ({String key, List<String> choices});

LinkField _text(String key) => (key: key, choices: const <String>[]);

const List<String> _tlsTransports = <String>['tcp', 'ws', 'xhttp', 'grpc'];

/// XHTTP's, then gRPC's; empty is the engine's own choice.
const List<String> _modes = <String>[
  '',
  'packet-up',
  'stream-up',
  'stream-one',
  'multi',
];

/// The fields of each kind of link beyond its name, address, port and
/// secret: what [parseLink] reads, no more, as an option it ignores would
/// look set and do nothing.
final Map<String, List<LinkField>> linkOptions = <String, List<LinkField>>{
  'vless': <LinkField>[
    (key: 'security', choices: const <String>['tls', 'reality', 'none']),
    (key: 'type', choices: _tlsTransports),
    _text('sni'),
    _text('host'),
    _text('path'),
    _text('serviceName'),
    (key: 'mode', choices: _modes),
    (key: 'headerType', choices: const <String>['', 'http']),
    (key: 'flow', choices: const <String>['', 'xtls-rprx-vision']),
    _text('pbk'),
    _text('sid'),
    _text('fp'),
    _text('encryption'),
    _text('alpn'),
    _text('ech'),
    _text('extra'),
    _text('fm'),
  ],
  'trojan': <LinkField>[
    (key: 'security', choices: const <String>['tls', 'reality']),
    (key: 'type', choices: _tlsTransports),
    _text('sni'),
    _text('host'),
    _text('path'),
    _text('serviceName'),
    (key: 'mode', choices: _modes),
    (key: 'headerType', choices: const <String>['', 'http']),
    _text('pbk'),
    _text('sid'),
    _text('fp'),
    _text('alpn'),
    _text('ech'),
    _text('extra'),
    _text('fm'),
  ],
  'vmess': <LinkField>[
    (key: 'tls', choices: const <String>['', 'tls']),
    (key: 'net', choices: _tlsTransports),
    (key: 'type', choices: const <String>['none', 'http']),
    _text('sni'),
    _text('host'),
    _text('path'),
    _text('fp'),
    _text('fm'),
  ],
  'ss': <LinkField>[
    (
      key: 'method',
      choices: const <String>[
        '2022-blake3-aes-128-gcm',
        '2022-blake3-aes-256-gcm',
        '2022-blake3-chacha20-poly1305',
        'aes-128-gcm',
        'aes-256-gcm',
        'chacha20-ietf-poly1305',
        'xchacha20-ietf-poly1305',
      ],
    ),
    _text('fm'),
  ],
  'hysteria2': <LinkField>[
    _text('sni'),
    (key: 'obfs', choices: const <String>['', 'salamander', 'gecko']),
    _text('obfs-password'),
    _text('mport'),
    _text('upmbps'),
    _text('downmbps'),
    _text('fm'),
  ],
  'wireguard': <LinkField>[
    _text('publickey'),
    _text('address'),
    _text('presharedkey'),
    _text('dns'),
    _text('mtu'),
    _text('reserved'),
  ],
  'cottendns': _dnsTunnel,
  'stormdns': _dnsTunnel,
  'soar': <LinkField>[_text('resolvers')],
};

final List<LinkField> _dnsTunnel = <LinkField>[
  (
    key: 'encryption_method',
    choices: const <String>['0', '1', '2', '3', '4', '5'],
  ),
  _text('resolvers'),
];

/// What [field] can be set to beside the other [options] chosen.
List<String> choicesFor(LinkField field, Map<String, String> options) =>
    field.key != 'mode'
    ? field.choices
    : <String>[
        for (final String mode in field.choices)
          if (mode.isEmpty || (mode == 'multi') == (options['type'] == 'grpc'))
            mode,
      ];

/// Whether [key] means anything beside the other [options] chosen: REALITY's
/// key without REALITY would look set and do nothing.
bool optionApplies(String scheme, String key, Map<String, String> options) {
  final String transport = (options[scheme == 'vmess' ? 'net' : 'type'] ?? '')
      .toLowerCase();
  final bool raw = <String>{'', 'tcp', 'raw'}.contains(transport);
  final bool grpc = transport == 'grpc';
  final bool xhttp = <String>{'xhttp', 'splithttp'}.contains(transport);
  final String security = (options['security'] ?? '').toLowerCase();
  // A Trojan link that does not say is under TLS.
  final bool tls = switch (security) {
    '' => scheme == 'trojan',
    'none' => false,
    _ => true,
  };
  return switch ((scheme, key)) {
    ('vless' || 'trojan', 'pbk' || 'sid') => security == 'reality',
    ('vless' || 'trojan', 'ech') => security != 'reality' && tls,
    ('vless' || 'trojan', 'sni' || 'fp') => tls,
    ('vless' || 'trojan', 'host') =>
      !raw || (options['headerType'] ?? '').toLowerCase() == 'http',
    ('vless' || 'trojan', 'headerType') => raw,
    ('vless' || 'trojan', 'mode') => grpc || xhttp,
    ('vless' || 'trojan', 'extra') => xhttp,
    ('vless' || 'trojan', 'alpn') => xhttp && tls && security != 'reality',
    ('vless', 'flow') => raw,
    ('vless' || 'trojan', 'path') =>
      !grpc && (!raw || (options['headerType'] ?? '').toLowerCase() == 'http'),
    ('vless' || 'trojan', 'serviceName') => grpc,
    ('vmess', 'type') => raw,
    ('vmess', 'path') =>
      !raw || (options['type'] ?? '').toLowerCase() == 'http',
    ('vmess', 'sni') => (options['tls'] ?? '').toLowerCase() == 'tls',
    ('hysteria2', 'obfs-password') => (options['obfs'] ?? '').isNotEmpty,
    _ => true,
  };
}

/// Left behind by another choice, these make the whole link refused.
const Set<String> _refusedElsewhere = <String>{'flow'};

/// Other names links use for the same option; kept under the first.
const Map<String, List<String>> _aliases = <String, List<String>>{
  'sni': <String>['peer'],
  'fm': <String>['finalmask', 'finalMask'],
  'publickey': <String>['peerpublickey'],
  'presharedkey': <String>['psk'],
  'address': <String>['ip'],
};

const Map<String, String> _schemes = <String, String>{
  'hy2': 'hysteria2',
  'wg': 'wireguard',
  'masterdns': 'stormdns',
};

/// Where VMess's JSON keeps what every link has.
const Map<String, String> _vmessKeys = <String, String>{
  'name': 'ps',
  'address': 'add',
  'secret': 'id',
};

bool _isDnsTunnel(String scheme) =>
    <String>{'cottendns', 'stormdns', 'soar'}.contains(scheme);

/// A connection's link, taken apart to be changed by hand and put together
/// again. What it does not know in a link it keeps as it was.
class EditableLink {
  EditableLink._(
    this.scheme, {
    required this.name,
    required this.address,
    required this.port,
    required this.secret,
    required this.options,
    Map<String, dynamic>? json,
    String? given,
  }) : _json = json ?? <String, dynamic>{},
       _given = given ?? scheme,
       _firstName = InternetAddress.tryParse(address) == null ? address : '';

  /// An empty one of [scheme], to be filled in by hand.
  factory EditableLink.blank(String scheme) {
    final EditableLink link = EditableLink._(
      scheme,
      name: '',
      address: '',
      port: switch (scheme) {
        'wireguard' => '51820',
        'ss' => '',
        _ => '443',
      },
      secret: '',
      options: <String, String>{},
      json: _isDnsTunnel(scheme)
          ? <String, dynamic>{
              'schema': 'whitedns.profile',
              'version': 1,
              'profile': <String, dynamic>{'server': <String, dynamic>{}},
            }
          : null,
    );
    for (final LinkField field in linkOptions[scheme]!) {
      if (field.choices.isNotEmpty) {
        link.options[field.key] = field.choices.first;
      }
    }
    return link;
  }

  /// `vless`, `trojan`, `vmess`, `ss`, `hysteria2`, `wireguard`,
  /// `cottendns`, `stormdns` or `soar`: a key of [linkOptions].
  final String scheme;
  String name;
  String address;

  /// As typed. Not used by a DNS tunnel ([hasPort]).
  String port;

  /// The id, password or key it signs in with.
  String secret;
  final Map<String, String> options;
  final Map<String, dynamic> _json;

  /// The scheme as the link had it: `masterdns`, `hy2`.
  final String _given;

  /// The server's name at first. A link without an SNI presents its address,
  /// so an IP address put in its place would be presented instead.
  final String _firstName;

  /// [options] with that name written out, where an IP address needs it.
  Map<String, String> get _sent {
    final String key =
        scheme == 'vmess' && !optionApplies(scheme, 'sni', options)
        ? 'host'
        : 'sni';
    final bool needed =
        _firstName.isNotEmpty &&
        <String>{'vless', 'trojan', 'vmess', 'hysteria2'}.contains(scheme) &&
        optionApplies(scheme, key, options) &&
        (options['sni'] ?? '').trim().isEmpty &&
        (options['host'] ?? '').trim().isEmpty &&
        InternetAddress.tryParse(address.trim()) != null;
    return needed ? <String, String>{...options, key: _firstName} : options;
  }

  bool get hasPort => !_isDnsTunnel(scheme);

  /// [link] taken apart, or null when this app cannot connect with it.
  static EditableLink? of(String link) {
    final String text = link.trim();
    if (parseLink(text) == null) {
      return null;
    }
    final int at = text.indexOf('://');
    final String given = text.substring(0, at).toLowerCase();
    final String scheme = _schemes[given] ?? given;
    if (scheme == 'vmess' || _isDnsTunnel(scheme)) {
      return _fromJson(scheme, given, _decoded(text)!);
    }
    String readable = text;
    if (scheme == 'ss' && !text.split('#').first.contains('@')) {
      // The older form: all of it in Base64.
      final List<String> parts = text.substring(5).split('#');
      readable =
          'ss://${_base64Text(parts.first.split('?').first)}'
          '${parts.length > 1 ? '#${parts.sublist(1).join('#')}' : ''}';
    }
    final Uri uri = Uri.parse(withOnePort(readable));
    final Map<String, String> options = <String, String>{
      for (final MapEntry<String, String> e in uri.queryParameters.entries)
        scheme == 'wireguard' ? e.key.toLowerCase() : e.key: e.value,
    };
    for (final MapEntry<String, List<String>> alias in _aliases.entries) {
      for (final String other in alias.value) {
        final String? value = options.remove(other);
        if (value != null) {
          options.putIfAbsent(alias.key, () => value);
        }
      }
    }
    if (scheme == 'vless' || scheme == 'trojan') {
      // Given once, it is the name for both; the same twice is one field.
      final String host = options['host'] ?? '';
      final String sni = options['sni'] ?? '';
      if (host.isNotEmpty &&
          !<String>{'reality', 'none'}.contains(options['security']) &&
          (sni.isEmpty || sni.toLowerCase() == host.toLowerCase())) {
        options.remove('host');
        options['sni'] = host;
      }
      // Several links write out what is the engine's own choice.
      for (final String key in <String>['mode', 'headerType']) {
        if (options[key] case final String value
            when !linkOptions[scheme]!
                .firstWhere((LinkField f) => f.key == key)
                .choices
                .contains(value.toLowerCase())) {
          options[key] = '';
        }
      }
    }
    if (scheme == 'wireguard') {
      // A `+` in a key, which a query reads as a space.
      for (final String key in <String>[
        'publickey',
        'presharedkey',
        'reserved',
      ]) {
        options.update(
          key,
          (String v) => v.replaceAll(' ', '+'),
          ifAbsent: () => '',
        );
      }
    }
    String secret = Uri.decodeComponent(uri.userInfo);
    if (scheme == 'ss') {
      final String pair = secret.contains(':') ? secret : _base64Text(secret);
      final int split = pair.indexOf(':');
      options['method'] = pair.substring(0, split).toLowerCase();
      secret = pair.substring(split + 1);
    }
    return EditableLink._(
      scheme,
      name: uri.hasFragment ? _readable(uri.fragment) : '',
      address: uri.host,
      port: uri.hasPort
          ? '${uri.port}'
          : scheme == 'wireguard'
          ? '51820'
          : '443',
      secret: secret,
      options: options,
      given: given,
    );
  }

  static EditableLink _fromJson(
    String scheme,
    String given,
    Map<String, dynamic> json,
  ) {
    if (scheme == 'vmess') {
      return EditableLink._(
        scheme,
        name: '${json['ps'] ?? ''}',
        address: '${json['add'] ?? ''}',
        port: '${json['port'] ?? ''}',
        secret: '${json['id'] ?? ''}',
        options: <String, String>{
          for (final LinkField f in linkOptions[scheme]!)
            if (json[f.key] case final Object value)
              f.key: value is Map ? jsonEncode(value) : '$value',
        },
        json: json,
      );
    }
    final Map<String, dynamic> profile =
        json['profile'] as Map<String, dynamic>;
    final Map<String, dynamic> server =
        profile['server'] as Map<String, dynamic>;
    final Object? resolvers = profile['resolvers'];
    return EditableLink._(
      scheme,
      name: '${profile['name'] ?? ''}',
      address: '${server['domain'] ?? ''}',
      port: '',
      secret: '${server[_keyName(scheme)] ?? ''}',
      options: <String, String>{
        if (scheme != 'soar')
          'encryption_method': '${server['encryption_method']}',
        'resolvers': resolvers is List ? resolvers.join(', ') : '',
      },
      json: json,
      given: given,
    );
  }

  static String _keyName(String scheme) =>
      scheme == 'soar' ? 'public_key' : 'encryption_key';

  /// The link these parts make. [parseLink] says whether it can connect.
  String toLink() {
    if (scheme == 'vmess') {
      return _encoded(<String, dynamic>{
        ..._json,
        _vmessKeys['name']!: name.trim(),
        _vmessKeys['address']!: address.trim(),
        _vmessKeys['secret']!: secret.trim(),
        'port': port.trim(),
        for (final MapEntry<String, String> e in _sent.entries)
          // Off raw TCP it is the mode, which the disguise is not.
          e.key:
              e.key == 'type' &&
                  e.value.trim().toLowerCase() == 'http' &&
                  !optionApplies(scheme, e.key, options)
              ? 'none'
              : e.value.trim(),
      });
    }
    if (_isDnsTunnel(scheme)) {
      final Map<String, dynamic> profile =
          _json['profile'] as Map<String, dynamic>;
      return _encoded(<String, dynamic>{
        ..._json,
        'profile': <String, dynamic>{
          ...profile,
          'name': name.trim(),
          'server': <String, dynamic>{
            ...profile['server'] as Map<String, dynamic>,
            'domain': address.trim(),
            _keyName(scheme): secret.trim(),
            if (scheme != 'soar')
              'encryption_method': int.tryParse(
                options['encryption_method'] ?? '',
              ),
          },
          'resolvers': <String>[
            for (final String r in (options['resolvers'] ?? '').split(
              RegExp(r'[\s,]+'),
            ))
              if (r.isNotEmpty) r,
          ],
        },
      });
    }
    final String host = address.trim();
    final String user = scheme == 'ss'
        ? base64Url
              .encode(utf8.encode('${options['method']}:${secret.trim()}'))
              .replaceAll('=', '')
        : Uri.encodeComponent(secret.trim());
    final String query = <String>[
      for (final MapEntry<String, String> e in _sent.entries)
        if (e.value.trim().isNotEmpty &&
            !(scheme == 'ss' && e.key == 'method') &&
            !(_refusedElsewhere.contains(e.key) &&
                !optionApplies(scheme, e.key, options)))
          '${Uri.encodeQueryComponent(e.key)}='
              '${Uri.encodeQueryComponent(e.value.trim())}',
    ].join('&');
    return '$_given://$user@${host.contains(':') ? '[$host]' : host}'
        ':${port.trim()}${query.isEmpty ? '' : '?$query'}'
        '${name.trim().isEmpty ? '' : '#${Uri.encodeComponent(name.trim())}'}';
  }

  String _encoded(Map<String, dynamic> json) =>
      '$_given://${base64.encode(utf8.encode(jsonEncode(json)))}';
}

/// [link] as text a person can read and change: the JSON inside a link that
/// is Base64, the link itself otherwise.
String linkAsText(String link) {
  final Map<String, dynamic>? json = _decoded(link.trim());
  return json == null
      ? link.trim()
      : const JsonEncoder.withIndent('  ').convert(json);
}

/// The link [text] stands for, where [linkAsText] made it from [original];
/// null when the text is no longer JSON.
String? linkFromText(String text, String original) {
  if (_decoded(original.trim()) == null) {
    return text.trim();
  }
  try {
    final Object? json = jsonDecode(text);
    final String scheme = original.trim().split('://').first;
    return json is Map<String, dynamic>
        ? '$scheme://${base64.encode(utf8.encode(jsonEncode(json)))}'
        : null;
  } on FormatException {
    return null;
  }
}

/// The JSON inside a VMess or DNS tunnel link; null for any other.
Map<String, dynamic>? _decoded(String link) {
  final int at = link.indexOf('://');
  final String given = at < 0 ? '' : link.substring(0, at).toLowerCase();
  if (given != 'vmess' && !_isDnsTunnel(_schemes[given] ?? given)) {
    return null;
  }
  try {
    final Object? json = jsonDecode(
      _base64Text(link.substring(at + 3).split(RegExp('[?#]')).first),
    );
    return json is Map<String, dynamic> ? json : null;
  } on FormatException {
    return null;
  }
}

String _base64Text(String text) {
  final String compact = text
      .trim()
      .replaceAll('-', '+')
      .replaceAll('_', '/')
      .replaceAll('=', '');
  return utf8.decode(
    base64.decode(compact.padRight((compact.length + 3) ~/ 4 * 4, '=')),
  );
}

/// A name written in an older encoding is shown as it came.
String _readable(String fragment) {
  try {
    return Uri.decodeComponent(fragment);
  } on Object {
    return fragment;
  }
}
