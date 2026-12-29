import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/free/subscriptions.dart';
import 'package:nebula_mobile/core/servers/profile_link.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/servers/xray_json.dart';

const String _id = '0d6c2a3e-6a52-4b8f-9a7e-2f2a0c1b4d11';

Map<String, dynamic> _config(List<Map<String, dynamic>> outbounds) =>
    <String, dynamic>{
      'remarks': 'My server',
      'inbounds': <Object>[],
      'outbounds': <Object>[
        ...outbounds,
        <String, dynamic>{'protocol': 'freedom', 'tag': 'direct'},
        <String, dynamic>{'protocol': 'blackhole', 'tag': 'block'},
      ],
    };

Map<String, dynamic> _vless(Map<String, dynamic> stream, {String? flow}) =>
    <String, dynamic>{
      'tag': 'proxy',
      'protocol': 'vless',
      'settings': <String, dynamic>{
        'vnext': <Object>[
          <String, dynamic>{
            'address': 'example.org',
            'port': 443,
            'users': <Object>[
              <String, dynamic>{'id': _id, 'encryption': 'none', 'flow': ?flow},
            ],
          },
        ],
      },
      'streamSettings': stream,
    };

XrayClientResult _only(Object json) {
  final List<String> links = linksFromXrayJson(jsonEncode(json));
  expect(links, hasLength(1));
  final ImportedProfile? profile = parseLink(links.single);
  expect(profile, isNotNull, reason: links.single);
  return profile!.client;
}

void main() {
  test('a REALITY Vision outbound reads as its link would', () {
    final XrayClientResult c = _only(
      _config(<Map<String, dynamic>>[
        _vless(<String, dynamic>{
          'network': 'tcp',
          'security': 'reality',
          'realitySettings': <String, dynamic>{
            'serverName': 'www.example.com',
            'publicKey': 'pubkey',
            'shortId': 'ab12',
            'fingerprint': 'chrome',
          },
        }, flow: 'xtls-rprx-vision'),
      ]),
    );
    expect(c.transportSecurity, 'reality');
    expect(c.transport, 'raw');
    expect(c.flow, 'xtls-rprx-vision');
    expect(c.realityPublicKey, 'pubkey');
    expect(c.realityShortId, 'ab12');
    expect(c.sni, 'www.example.com');
    expect(c.uuid, _id);
  });

  test('WebSocket over TLS keeps its path and Host, and the name', () {
    final List<String> links = linksFromXrayJson(
      jsonEncode(
        _config(<Map<String, dynamic>>[
          _vless(<String, dynamic>{
            'network': 'ws',
            'security': 'tls',
            'tlsSettings': <String, dynamic>{'serverName': 'cdn.example.org'},
            'wsSettings': <String, dynamic>{
              'path': '/ws?ed=2048',
              'headers': <String, dynamic>{'Host': 'cdn.example.org'},
            },
          }),
        ]),
      ),
    );
    final ImportedProfile profile = parseLink(links.single)!;
    expect(profile.name, 'My server');
    expect(profile.client.transport, 'websocket');
    expect(profile.client.path, '/ws?ed=2048');
    expect(profile.client.sni, 'cdn.example.org');
  });

  test('VMess, Trojan, Shadowsocks and Hysteria2 outbounds', () {
    final List<String> links = linksFromXrayJson(
      jsonEncode(<Object>[
        _config(<Map<String, dynamic>>[
          <String, dynamic>{
            'protocol': 'vmess',
            'settings': <String, dynamic>{
              'vnext': <Object>[
                <String, dynamic>{
                  'address': 'vm.example.org',
                  'port': 8443,
                  'users': <Object>[
                    <String, dynamic>{'id': _id, 'alterId': 0},
                  ],
                },
              ],
            },
            'streamSettings': <String, dynamic>{
              'network': 'grpc',
              'security': 'tls',
              'tlsSettings': <String, dynamic>{'serverName': 'vm.example.org'},
              'grpcSettings': <String, dynamic>{'serviceName': 'svc'},
            },
          },
        ]),
        _config(<Map<String, dynamic>>[
          <String, dynamic>{
            'protocol': 'trojan',
            'settings': <String, dynamic>{
              'servers': <Object>[
                <String, dynamic>{
                  'address': 'tr.example.org',
                  'port': 443,
                  'password': 'p@ss word',
                },
              ],
            },
            'streamSettings': <String, dynamic>{
              'network': 'tcp',
              'security': 'tls',
              'tlsSettings': <String, dynamic>{'serverName': 'tr.example.org'},
            },
          },
          <String, dynamic>{
            'protocol': 'shadowsocks',
            'settings': <String, dynamic>{
              'servers': <Object>[
                <String, dynamic>{
                  'address': '203.0.113.7',
                  'port': 8388,
                  'method': '2022-blake3-aes-128-gcm',
                  'password': 'QUFBQUFBQUFBQUFBQUFBQQ==',
                },
              ],
            },
          },
          <String, dynamic>{
            'protocol': 'hysteria',
            'settings': <String, dynamic>{
              'version': 2,
              'address': 'hy.example.org',
              'port': 443,
            },
            'streamSettings': <String, dynamic>{
              'network': 'hysteria',
              'security': 'tls',
              'tlsSettings': <String, dynamic>{'serverName': 'hy.example.org'},
              'hysteriaSettings': <String, dynamic>{'version': 2, 'auth': 'a'},
              'udpmasks': <Object>[
                <String, dynamic>{
                  'type': 'salamander',
                  'settings': <String, dynamic>{'password': 'obfs'},
                },
              ],
            },
          },
        ]),
      ]),
    );
    final List<XrayClientResult> clients = <XrayClientResult>[
      for (final String link in links) parseLink(link)!.client,
    ];
    expect(clients.map((XrayClientResult c) => c.protocol), <String>[
      'vmess',
      'trojan',
      'shadowsocks',
      'vless',
    ]);
    expect(clients[0].serviceName, 'svc');
    expect(clients[1].password, 'p@ss word');
    expect(clients[2].method, '2022-blake3-aes-128-gcm');
    expect(clients[3].transport, 'hysteria');
    expect(clients[3].obfsPassword, 'obfs');
  });

  test('refused as a link would be: certificate checks off', () {
    final List<String> links = linksFromXrayJson(
      jsonEncode(
        _config(<Map<String, dynamic>>[
          _vless(<String, dynamic>{
            'network': 'ws',
            'security': 'tls',
            'tlsSettings': <String, dynamic>{
              'serverName': 'example.org',
              'allowInsecure': true,
            },
          }),
        ]),
      ),
    );
    expect(links.where((String l) => parseLink(l) != null), isEmpty);
  });

  test('left out: a chained outbound, and a disguise a link cannot carry', () {
    expect(
      linksFromXrayJson(
        jsonEncode(
          _config(<Map<String, dynamic>>[
            _vless(<String, dynamic>{
              'network': 'tcp',
              'security': 'tls',
              'sockopt': <String, dynamic>{'dialerProxy': 'fragment'},
            }),
            _vless(<String, dynamic>{
              'network': 'tcp',
              'security': 'tls',
              'tcpSettings': <String, dynamic>{
                'header': <String, dynamic>{'type': 'other'},
              },
            }),
          ]),
        ),
      ),
      isEmpty,
    );
  });

  test('XHTTP settings beside the path, or in a block of their own', () {
    for (final Map<String, dynamic> xhttp in <Map<String, dynamic>>[
      <String, dynamic>{
        'path': '/x',
        'mode': 'stream-up',
        'xPaddingBytes': '1-9',
      },
      <String, dynamic>{
        'path': '/x',
        'mode': 'stream-up',
        'extra': <String, dynamic>{'xPaddingBytes': '1-9'},
      },
    ]) {
      final List<String> links = linksFromXrayJson(
        jsonEncode(
          _config(<Map<String, dynamic>>[
            _vless(<String, dynamic>{
              'network': 'xhttp',
              'security': 'tls',
              'tlsSettings': <String, dynamic>{
                'serverName': 'example.org',
                'alpn': <String>['h3'],
              },
              'xhttpSettings': xhttp,
            }),
          ]),
        ),
      );
      expect(
        jsonDecode(parseLink(links.single)!.client.linkExtras!),
        <String, dynamic>{
          'xhttp': <String, dynamic>{
            'mode': 'stream-up',
            'xPaddingBytes': '1-9',
          },
          'alpn': <String>['h3'],
        },
      );
    }
  });

  test('not JSON, or no proxy in it: nothing', () {
    expect(linksFromXrayJson('{not json'), isEmpty);
    expect(linksFromXrayJson(jsonEncode(_config(const []))), isEmpty);
  });

  test('a subscription serving JSON configs gives their links', () {
    final String body = jsonEncode(<Object>[
      _config(<Map<String, dynamic>>[
        _vless(<String, dynamic>{
          'network': 'ws',
          'security': 'tls',
          'tlsSettings': <String, dynamic>{
            'serverName': 'example.org',
            // A "://" inside must not make it read as a list of links.
            'echConfigList': 'cloudflare-ech.com+udp://1.1.1.1',
          },
        }),
      ]),
    ]);
    final List<String> links = decodeSubscription(body);
    expect(links, hasLength(1));
    expect(parseLink(links.single)!.client.echConfigList, isNotNull);
  });
}
