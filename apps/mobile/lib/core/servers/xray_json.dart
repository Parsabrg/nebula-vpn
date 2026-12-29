import 'dart:convert';

/// Whether [text] looks like an Xray JSON config (or a list of them) rather
/// than share links.
bool looksLikeXrayJson(String text) {
  final String trimmed = text.trimLeft();
  return trimmed.startsWith('{') || trimmed.startsWith('[');
}

/// The share links equivalent to the proxy outbounds of an Xray JSON
/// config, as v2rayN and v2rayNG export one: a whole config, a list of
/// configs, or bare outbounds.
///
/// Each outbound becomes the link it would have been, so it then passes the
/// same strict reading as a pasted link (parseLink): certificate checks
/// never off, nothing the app's own config cannot express. What this app
/// writes is its own config, around the server only: an outbound chained
/// through another (`dialerProxy`, as a fragment setup is) is left out,
/// since its other half would be dropped.
List<String> linksFromXrayJson(String text) {
  final Object? decoded;
  try {
    decoded = jsonDecode(text);
  } on FormatException {
    return const <String>[];
  }
  final List<String> links = <String>[];
  void config(Map<String, dynamic> c) {
    final Object? outbounds = c['outbounds'];
    final String remarks = '${c['remarks'] ?? ''}'.trim();
    if (outbounds is List) {
      for (final Object? o in outbounds) {
        if (o is Map<String, dynamic>) {
          final String? link = _linkFor(o, remarks);
          if (link != null) {
            links.add(link);
          }
        }
      }
    } else if (c.containsKey('protocol')) {
      final String? link = _linkFor(c, remarks);
      if (link != null) {
        links.add(link);
      }
    }
  }

  if (decoded is Map<String, dynamic>) {
    config(decoded);
  } else if (decoded is List) {
    for (final Object? c in decoded) {
      if (c is Map<String, dynamic>) {
        config(c);
      }
    }
  }
  return links;
}

Map<String, dynamic> _map(Object? value) =>
    value is Map<String, dynamic> ? value : const <String, dynamic>{};

String _s(Object? value) => value == null ? '' : '$value'.trim();

/// The first of a list, or the value itself (Xray takes both for `Host`).
String _first(Object? value) =>
    value is List ? (value.isEmpty ? '' : _s(value.first)) : _s(value);

String? _linkFor(Map<String, dynamic> outbound, String remarks) {
  final String protocol = _s(outbound['protocol']).toLowerCase();
  final Map<String, dynamic> settings = _map(outbound['settings']);
  final Map<String, dynamic> stream = _map(outbound['streamSettings']);
  if (_s(_map(stream['sockopt'])['dialerProxy']).isNotEmpty ||
      _s(_map(outbound['proxySettings'])['tag']).isNotEmpty) {
    return null;
  }
  // The outbound's own mask, carried as the link's `fm` the way v2rayNG
  // shares one; `udpmasks` is the field's name in older configs.
  final Map<String, dynamic> finalMask = <String, dynamic>{
    ..._map(stream['finalmask']),
    if (stream['finalmask'] == null && stream['udpmasks'] is List)
      'udp': stream['udpmasks'],
  };
  final String fm = finalMask.isEmpty ? '' : jsonEncode(finalMask);
  final String tag = _s(outbound['tag']);
  final String name = remarks.isNotEmpty
      ? remarks
      : (tag.isEmpty || tag == 'proxy' ? '' : tag);

  if (protocol == 'wireguard') {
    final List<dynamic> peers = settings['peers'] is List
        ? settings['peers'] as List<dynamic>
        : const <dynamic>[];
    // A mask changes the packets, and this app's own config has none here.
    if (peers.length != 1 || finalMask.isNotEmpty) {
      return null;
    }
    final Map<String, dynamic> peer = _map(peers.first);
    final Object? address = settings['address'];
    final Object? reserved = settings['reserved'];
    final Object? ranges = peer['allowedIPs'];
    if (ranges is List && !ranges.contains('0.0.0.0/0')) {
      return null;
    }
    final Map<String, String> query = <String, String>{
      'publickey': _s(peer['publicKey']),
      'address': address is List ? address.map(_s).join(',') : _s(address),
      if (_s(peer['preSharedKey']).isNotEmpty)
        'presharedkey': _s(peer['preSharedKey']),
      if (_s(settings['mtu']).isNotEmpty) 'mtu': _s(settings['mtu']),
      if (reserved is List && reserved.isNotEmpty)
        'reserved': reserved.map(_s).join(','),
    };
    return 'wireguard://${Uri.encodeComponent(_s(settings['secretKey']))}'
        '@${_s(peer['endpoint'])}${_query(query)}'
        '${name.isEmpty ? '' : '#${Uri.encodeComponent(name)}'}';
  }

  // The server: `vnext` / `servers` as most configs write it, or flat on
  // `settings` in Xray's newer form.
  final Map<String, dynamic> server = switch (settings) {
    {'vnext': final List<dynamic> v} when v.isNotEmpty => _map(v.first),
    {'servers': final List<dynamic> v} when v.isNotEmpty => _map(v.first),
    _ => settings,
  };
  final Map<String, dynamic> user = switch (server['users']) {
    final List<dynamic> u when u.isNotEmpty => _map(u.first),
    _ => server,
  };
  final String address = _s(server['address']);
  final String port = _s(server['port']);
  if (address.isEmpty || port.isEmpty) {
    return null;
  }
  final String host = address.contains(':') ? '[$address]' : address;
  final String fragment = name.isEmpty ? '' : '#${Uri.encodeComponent(name)}';

  if (protocol == 'shadowsocks') {
    final String userInfo = base64Url
        .encode(
          utf8.encode('${_s(server['method'])}:${_s(server['password'])}'),
        )
        .replaceAll('=', '');
    return 'ss://$userInfo@$host:$port'
        '${_query(<String, String>{if (fm.isNotEmpty) 'fm': fm})}$fragment';
  }
  if (protocol == 'hysteria') {
    final Map<String, dynamic> hy = _map(stream['hysteriaSettings']);
    final Map<String, dynamic> tls = _map(stream['tlsSettings']);
    final Map<String, String> query = <String, String>{
      if (_s(tls['serverName']).isNotEmpty) 'sni': _s(tls['serverName']),
      if (tls['allowInsecure'] == true) 'insecure': '1',
      if (fm.isNotEmpty) 'fm': fm,
    };
    return 'hysteria2://${Uri.encodeComponent(_s(hy['auth']))}@$host:$port'
        '${_query(query)}$fragment';
  }

  final Map<String, String> query = _streamQuery(stream);
  if (query.isEmpty) {
    return null;
  }
  if (fm.isNotEmpty) {
    query['fm'] = fm;
  }
  // The one disguise a link can name.
  if (query['headerType'] case final String type when type != 'http') {
    return null;
  }
  switch (protocol) {
    case 'vless':
      final String flow = _s(user['flow']);
      final String encryption = _s(user['encryption']);
      return 'vless://${_s(user['id'])}@$host:$port${_query(<String, String>{...query, if (flow.isNotEmpty) 'flow': flow, 'encryption': encryption.isEmpty ? 'none' : encryption})}$fragment';
    case 'trojan':
      return 'trojan://${Uri.encodeComponent(_s(server['password']))}'
          '@$host:$port${_query(query)}$fragment';
    case 'vmess':
      final Map<String, Object> fields = <String, Object>{
        'v': '2',
        'ps': name,
        'add': address,
        'port': port,
        'id': _s(user['id']),
        'aid': _s(user['alterId']).isEmpty ? '0' : _s(user['alterId']),
        'scy': _s(user['security']).isEmpty ? 'auto' : _s(user['security']),
        'net': query['type']!,
        'type': query['headerType'] ?? query['mode'] ?? 'none',
        'host': query['host'] ?? '',
        'path': query['type'] == 'grpc'
            ? (query['serviceName'] ?? '')
            : (query['path'] ?? ''),
        'tls': query['security'] == 'tls' ? 'tls' : '',
        'sni': query['sni'] ?? '',
        'fp': query['fp'] ?? '',
        for (final String key in <String>['alpn', 'ech', 'extra'])
          if (query[key] case final String value) key: value,
        if (query['allowInsecure'] == '1') 'allowInsecure': '1',
        if (fm.isNotEmpty) 'fm': fm,
      };
      return 'vmess://${base64.encode(utf8.encode(jsonEncode(fields)))}';
  }
  return null;
}

/// The share-link query for an outbound's `streamSettings`, or empty for a
/// transport no link can name.
Map<String, String> _streamQuery(Map<String, dynamic> stream) {
  final String network = _s(stream['network']).isEmpty
      ? 'tcp'
      : _s(stream['network']).toLowerCase();
  final String security = _s(stream['security']).toLowerCase();
  final Map<String, String> query = <String, String>{
    'type': network,
    if (security.isNotEmpty && security != 'none') 'security': security,
  };
  void put(String key, Object? value) {
    final String text = _s(value);
    if (text.isNotEmpty) {
      query[key] = text;
    }
  }

  switch (network) {
    case 'ws':
      final Map<String, dynamic> ws = _map(stream['wsSettings']);
      put('path', ws['path']);
      put(
        'host',
        _s(ws['host']).isNotEmpty
            ? ws['host']
            : _first(_map(ws['headers'])['Host']),
      );
    case 'xhttp' || 'splithttp':
      final Map<String, dynamic> x = _map(
        stream['xhttpSettings'] ?? stream['splithttpSettings'],
      );
      put('path', x['path']);
      put('host', x['host']);
      put('mode', x['mode']);
      // Beside the path or in a block of its own, which the engine then
      // takes instead.
      final Map<String, dynamic> extra = x['extra'] is Map<String, dynamic>
          ? x['extra'] as Map<String, dynamic>
          : (<String, dynamic>{...x}..removeWhere(
              (String key, _) =>
                  <String>{'path', 'host', 'mode', 'extra'}.contains(key),
            ));
      if (extra.isNotEmpty) {
        query['extra'] = jsonEncode(extra);
      }
    case 'grpc':
      final Map<String, dynamic> grpc = _map(stream['grpcSettings']);
      put('serviceName', grpc['serviceName']);
      put('host', grpc['authority']);
      if (grpc['multiMode'] == true) {
        query['mode'] = 'multi';
      }
    case 'tcp' || 'raw':
      final Map<String, dynamic> header = _map(
        _map(stream['rawSettings'] ?? stream['tcpSettings'])['header'],
      );
      final String type = _s(header['type']).toLowerCase();
      if (type.isNotEmpty && type != 'none') {
        final Map<String, dynamic> request = _map(header['request']);
        query['headerType'] = type;
        put('path', _first(request['path']));
        put('host', _first(_map(request['headers'])['Host']));
      }
    default:
      return const <String, String>{};
  }

  if (security == 'tls') {
    final Map<String, dynamic> tls = _map(stream['tlsSettings']);
    put('sni', tls['serverName']);
    put('fp', tls['fingerprint']);
    put('ech', tls['echConfigList']);
    final Object? alpn = tls['alpn'];
    put('alpn', alpn is List ? alpn.map(_s).join(',') : alpn);
    if (tls['allowInsecure'] == true) {
      query['allowInsecure'] = '1';
    }
  } else if (security == 'reality') {
    final Map<String, dynamic> reality = _map(stream['realitySettings']);
    put('sni', reality['serverName']);
    put('fp', reality['fingerprint']);
    put('pbk', reality['publicKey'] ?? reality['password']);
    put('sid', reality['shortId']);
  }
  return query;
}

String _query(Map<String, String> query) => query.isEmpty
    ? ''
    : '?${query.entries.map((MapEntry<String, String> e) => '${e.key}=${Uri.encodeComponent(e.value)}').join('&')}';
