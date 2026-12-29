import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/servers/editable_link.dart';
import 'package:nebula_mobile/core/servers/profile_link.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';

const String _id = '0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0';
final String _key = base64.encode(List<int>.filled(32, 251));

String _json(String scheme, Map<String, Object?> json) =>
    '$scheme://${base64.encode(utf8.encode(jsonEncode(json)))}';

final Map<String, String> _links = <String, String>{
  'vless ws':
      'vless://$_id@edge.example.com:8443?security=tls&type=ws&path=%2Fa%3Fed%3D2'
      '&sni=a.example.com&host=a.example.com&alpn=h2#My%20relay%20%E2%9C%93',
  'vless reality':
      'vless://$_id@203.0.113.10:443?security=reality&type=tcp&sni=www.example.org'
      '&pbk=abc_DEF-1&sid=0a1b&fp=chrome&flow=xtls-rprx-vision#r',
  'vless ipv6':
      'vless://$_id@[2001:db8::1]:443?security=tls&type=grpc'
      '&serviceName=s&sni=a.example.com',
  'vless xhttp':
      'vless://$_id@edge.example.com:443?security=tls&type=xhttp&mode=stream-up'
      '&sni=a.example.com&host=b.example.com&alpn=h2&fp=firefox'
      '&extra=%7B%22xPaddingBytes%22%3A%22100-200%22%7D#x',
  'trojan reality':
      'trojan://pw@203.0.113.10:443?security=reality&type=grpc&mode=multi'
      '&serviceName=s&sni=www.example.org&pbk=abc&sid=0a#tr',
  'vmess xhttp': _json('vmess', <String, Object?>{
    'ps': 'vx',
    'add': 'a.example.com',
    'port': 443,
    'id': _id,
    'net': 'xhttp',
    'type': 'packet-up',
    'tls': 'tls',
    'path': '/v',
  }),
  'trojan': 'trojan://s3cret%40pw%3A%2F@cdn.example.com:443?type=ws&path=%2Ft&peer=cdn.example.com#t',
  'vmess': _json('vmess', <String, Object?>{
    'v': '2',
    'ps': 'vm +1',
    'add': 'a.example.com',
    'port': 443,
    'id': _id,
    'aid': '0',
    'net': 'ws',
    'tls': 'tls',
    'path': '/v',
  }),
  'ss':
      'ss://${base64Url.encode(utf8.encode('chacha20-ietf-poly1305:p@ss:w0rd'))}'
      '@203.0.113.10:8388#ss',
  'ss old':
      'ss://${base64.encode(utf8.encode('aes-256-gcm:pw@203.0.113.10:8388'))}#old',
  'hysteria2': 'hy2://pw@203.0.113.10:443?sni=a.example.com&obfs=salamander&obfs-password=x%2By&mport=20000-50000#h',
  'hysteria2 ports': 'hysteria2://pw@203.0.113.10:443,20000-50000/?sni=a.example.com&upmbps=20#hp',
  'wireguard':
      'wg://${Uri.encodeComponent(_key)}@203.0.113.10:51820?publickey=${Uri.encodeQueryComponent(_key)}'
      '&address=10.0.0.2/32&reserved=1,2,3#w',
  'stormdns': _json('masterdns', <String, Object?>{
    'schema': 'whitedns.profile',
    'version': 1,
    'profile': <String, Object?>{
      'name': 'dns',
      'id': 'kept',
      'resolvers': <String>['1.1.1.1', '8.8.8.8'],
      'server': <String, Object?>{
        'domain': 'v.example.com',
        'encryption_key': 'k3y',
        'encryption_method': 5,
      },
    },
  }),
};

List<Object?> _connection(XrayClientResult c) => <Object?>[
  c.protocol,
  c.uuid,
  c.password,
  c.method,
  c.encryption,
  c.flow,
  c.realityPublicKey,
  c.realityShortId,
  c.fingerprint,
  c.serverAddress,
  c.port,
  c.sni,
  c.transport,
  c.transportSecurity,
  c.path,
  c.serviceName,
  c.obfsPassword,
  c.obfsType,
  c.obfsPacketSize,
  c.portHop,
  c.echConfigList,
  c.finalMask,
  c.linkExtras,
  c.httpDisguise,
  c.wireGuard,
  c.dnsTunnel,
];

void main() {
  _links.forEach((String kind, String link) {
    test('$kind: taken apart and put together, it is the same connection', () {
      final ImportedProfile before = parseLink(link)!;
      final ImportedProfile? after = parseLink(EditableLink.of(link)!.toLink());
      expect(after, isNotNull);
      expect(_connection(after!.client), _connection(before.client));
      expect(after.name, before.name);
    });

    test('$kind: a new name, address and port are all that changes', () {
      final XrayClientResult before = parseLink(link)!.client;
      final EditableLink edited = EditableLink.of(link)!
        ..name = 'New #1 ✓'
        ..address = 'new.example.net';
      if (edited.hasPort) {
        edited.port = '2053';
      }
      final ImportedProfile after = parseLink(edited.toLink())!;
      expect(after.name, 'New #1 ✓');
      expect(after.client.serverAddress, 'new.example.net');
      expect(after.client.port, edited.hasPort ? 2053 : before.port);
      expect(after.client.uuid, before.uuid);
      expect(after.client.password, before.password);
      expect(after.client.path, before.path);
      expect(after.client.transport, before.transport);
    });

    test('$kind: as text and back', () {
      final String? back = linkFromText(linkAsText(link), link);
      expect(
        _connection(parseLink(back!)!.client),
        _connection(parseLink(link)!.client),
      );
    });
  });

  test('what a link says that this app does not read is kept', () {
    expect(EditableLink.of(_links['vless ws']!)!.toLink(), contains('alpn=h2'));
    expect(
      linkAsText(EditableLink.of(_links['stormdns']!)!.toLink()),
      contains('"id": "kept"'),
    );
    expect(
      EditableLink.of(_links['stormdns']!)!.toLink(),
      startsWith('masterdns://'),
    );
  });

  test('the SNI can be changed where the link gave the Host too', () {
    final EditableLink link = EditableLink.of(_links['vless ws']!)!
      ..options['sni'] = 'b.example.com';
    expect(parseLink(link.toLink())!.client.sni, 'b.example.com');
  });

  test('an IP address in place of the name keeps presenting the name', () {
    for (final String link in <String>[
      'vless://$_id@a.example.com:443?security=tls&type=ws',
      'trojan://pw@a.example.com:443',
      'hysteria2://pw@a.example.com:443',
      _json('vmess', <String, Object?>{
        'add': 'a.example.com',
        'port': 443,
        'id': _id,
        'net': 'ws',
        'tls': 'tls',
      }),
      _json('vmess', <String, Object?>{
        'add': 'a.example.com',
        'port': 80,
        'id': _id,
        'net': 'ws',
      }),
    ]) {
      final EditableLink edited = EditableLink.of(link)!
        ..address = '203.0.113.9';
      final XrayClientResult after = parseLink(edited.toLink())!.client;
      expect(after.serverAddress, '203.0.113.9');
      expect(after.sni, 'a.example.com', reason: link);
    }
  });

  test('a flow left behind by another transport does not refuse the link', () {
    final EditableLink link = EditableLink.of(_links['vless reality']!)!
      ..options['type'] = 'xhttp';
    expect(optionApplies('vless', 'flow', link.options), isFalse);
    expect(parseLink(link.toLink())!.client.flow, isNull);
  });

  test('a mode is offered under the transport that has it', () {
    final LinkField mode = linkOptions['vless']!.firstWhere(
      (LinkField f) => f.key == 'mode',
    );
    expect(choicesFor(mode, <String, String>{'type': 'grpc'}), <String>[
      '',
      'multi',
    ]);
    expect(
      choicesFor(mode, <String, String>{'type': 'xhttp'}),
      isNot(contains('multi')),
    );
  });

  test('every kind can be filled in by hand', () {
    for (final String scheme in linkOptions.keys) {
      final EditableLink link = EditableLink.blank(scheme)
        ..name = 'mine'
        ..address = 'a.example.com'
        ..secret = switch (scheme) {
          'vless' || 'vmess' => _id,
          'wireguard' || 'soar' => _key,
          'ss' => 'QUFBQUFBQUFBQUFBQUFBQQ==',
          _ => 'secret',
        };
      if (scheme == 'ss') {
        link.port = '8388';
      }
      if (scheme == 'wireguard') {
        link.options['publickey'] = _key;
        link.options['address'] = '10.0.0.2';
      }
      expect(parseLink(link.toLink())?.name, 'mine', reason: scheme);
    }
  });

  test('a 2022 cipher is refused without a key of its length', () {
    ImportedProfile? ss(String method, String password) => parseLink(
      'ss://${base64Url.encode(utf8.encode('$method:$password'))}'
      '@a.example.com:8388',
    );
    const String short = 'QUFBQUFBQUFBQUFBQUFBQQ==';
    expect(ss('2022-blake3-aes-128-gcm', 'password'), isNull);
    expect(ss('2022-blake3-aes-256-gcm', short), isNull);
    expect(ss('2022-blake3-aes-128-gcm', '$short:$short'), isNotNull);
    expect(ss('2022-blake3-aes-256-gcm', _key), isNotNull);
    expect(ss('aes-256-gcm', 'password'), isNotNull);
  });

  test('a link that cannot connect, or text that is no JSON, is refused', () {
    expect(EditableLink.of('vless://nobody@a.example.com:443'), isNull);
    expect(linkFromText('{', _links['vmess']!), isNull);
    final EditableLink bad = EditableLink.of(_links['trojan']!)!
      ..port = '99999';
    expect(parseLink(bad.toLink()), isNull);
  });
}
