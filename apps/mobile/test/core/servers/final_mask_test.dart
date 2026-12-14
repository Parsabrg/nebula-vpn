import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/servers/profile_link.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/servers/xray_json.dart';
import 'package:nebula_mobile/core/storage/advanced_settings_store.dart';
import 'package:nebula_mobile/core/xray/local_proxy.dart';
import 'package:nebula_mobile/core/xray/xray_config.dart';

/// A link's own Xray mask (`fm`, as v2rayNG shares `finalmask`) reaches the
/// engine, or the link is refused. It is never dropped: a link connected
/// without its mask looks connected and carries nothing.
const String _id = '11111111-2222-3333-4444-555555555555';
const LocalProxy _proxy = LocalProxy(port: 1, username: 'u', password: 'p');

String _fm(Object mask) => Uri.encodeQueryComponent(jsonEncode(mask));

const Map<String, Object> _fragment = <String, Object>{
  'tcp': <Object>[
    <String, Object>{
      'type': 'fragment',
      'settings': <String, Object>{'packets': 'tlshello', 'lengths': '10-20'},
    },
  ],
};

Map<String, dynamic> _stream(
  XrayClientResult client, {
  AdvancedSettings settings = AdvancedSettings.defaults,
}) {
  final Map<String, dynamic> config = jsonDecode(
    renderXrayClientConfigJson(client, localProxy: _proxy, settings: settings),
  ) as Map<String, dynamic>;
  final Map<String, dynamic> proxy = (config['outbounds'] as List<dynamic>)
      .cast<Map<String, dynamic>>()
      .firstWhere((Map<String, dynamic> o) => o['tag'] == 'proxy');
  return proxy['streamSettings'] as Map<String, dynamic>;
}

String _yaml(XrayClientResult client) =>
    (jsonDecode(renderXrayClientConfigJson(client, localProxy: _proxy))
            as Map<String, dynamic>)['nebulaHysteriaConfig']
        as String;

void main() {
  test('a VLESS, Trojan and Shadowsocks link keeps its mask', () {
    for (final String link in <String>[
      'vless://$_id@1.2.3.4:443?type=tcp&security=tls&sni=a.com&fm=${_fm(_fragment)}#a',
      'trojan://pw@1.2.3.4:443?type=ws&sni=a.com&path=%2Fw&fm=${_fm(_fragment)}#a',
      'ss://${base64Url.encode(utf8.encode('aes-256-gcm:pw'))}@1.2.3.4:8388?fm=${_fm(_fragment)}#a',
    ]) {
      final ImportedProfile? profile = parseLink(link);
      expect(profile, isNotNull, reason: link);
      expect(_stream(profile!.client)['finalmask'], _fragment, reason: link);
    }
  });

  test('a VMess link keeps its mask', () {
    final String body = base64.encode(
      utf8.encode(
        jsonEncode(<String, Object>{
          'v': '2',
          'add': '1.2.3.4',
          'port': '443',
          'id': _id,
          'net': 'ws',
          'tls': 'tls',
          'sni': 'a.com',
          'fm': _fragment,
        }),
      ),
    );
    expect(_stream(parseLink('vmess://$body')!.client)['finalmask'], _fragment);
  });

  test('a mask written over several lines is read', () {
    final String fm = Uri.encodeQueryComponent(
      const JsonEncoder.withIndent('  ').convert(_fragment),
    );
    expect(fm, contains('%0A'));
    final ImportedProfile? profile = parseLink(
      'vless://$_id@1.2.3.4:443?type=tcp&security=tls&sni=a.com&fm=$fm',
    );
    expect(profile?.client.finalMask, jsonEncode(_fragment));
  });

  test('a mask the engine cannot run is refused, not dropped', () {
    for (final String fm in <String>[
      'not-json',
      _fm(<String, Object>{
        'tcp': <Object>[
          <String, Object>{'type': 'made-up'},
        ],
      }),
      _fm(<String, Object>{
        'udp': <Object>[
          <String, Object>{'type': 'fragment'},
        ],
      }),
      _fm(<String, Object>{'other': <Object>[]}),
      _fm(<Object>[]),
    ]) {
      expect(
        parseLink(
          'vless://$_id@1.2.3.4:443?type=tcp&security=tls&sni=a.com&fm=$fm',
        ),
        isNull,
        reason: fm,
      );
    }
  });

  test('a mask still refuses control characters outside it', () {
    expect(
      parseLink(
        'vless://$_id@1.2.3.4:443?type=tcp&security=tls&sni=a%0A.com'
        '&fm=${_fm(_fragment)}',
      ),
      isNull,
    );
  });

  test("the app's fragment setting does not fragment a fragmented link", () {
    final XrayClientResult client = parseLink(
      'vless://$_id@1.2.3.4:443?type=tcp&security=tls&sni=a.com&fm=${_fm(_fragment)}',
    )!.client;
    final AdvancedSettings fragmenting = AdvancedSettings.defaults.copyWith(
      fragment: const FragmentSettings(
        enabled: true,
        packets: 'tlshello',
        length: '100-200',
        interval: '10-20',
      ),
    );
    expect(
      _stream(client, settings: fragmenting)['sockopt'],
      isNot(contains('dialerProxy')),
    );
  });

  group('Hysteria2', () {
    test('obfs=gecko runs Gecko', () {
      final ImportedProfile? profile = parseLink(
        'hysteria2://pw@1.2.3.4:443?sni=a.com&obfs=gecko&obfs-password=x#a',
      );
      final String yaml = _yaml(profile!.client);
      expect(yaml, contains('type: gecko'));
      expect(yaml, contains('password: "x"'));
    });

    test('a mask with Salamander, a packet size and port hopping', () {
      final XrayClientResult client = parseLink(
        'hysteria2://pw@1.2.3.4:443?sni=a.com&fm=${_fm(<String, Object>{
          'udp': <Object>[
            <String, Object>{
              'type': 'salamander',
              'settings': <String, Object>{'password': 'x', 'packetSize': '900-1200'},
            },
            <String, Object>{
              'type': 'udphop',
              'settings': <String, Object>{'remotePorts': '20000-30000'},
            },
          ],
          'quicParams': <String, Object>{},
        })}',
      )!.client;
      expect(client.portHop, '20000-30000');
      final String yaml = _yaml(client);
      expect(yaml, contains('type: gecko'));
      expect(yaml, contains('minPacketSize: 900'));
      expect(yaml, contains('maxPacketSize: 1200'));
    });

    test('a mask the reference client has no equivalent for is refused', () {
      for (final Object mask in <Object>[
        <String, Object>{
          'udp': <Object>[
            <String, Object>{'type': 'noise'},
          ],
        },
        <String, Object>{
          'tcp': <Object>[
            <String, Object>{'type': 'fragment'},
          ],
        },
        <String, Object>{
          'udp': <Object>[
            <String, Object>{
              'type': 'salamander',
              'settings': <String, Object>{
                'password': 'x',
                'packetSize': '0-99999',
              },
            },
          ],
        },
      ]) {
        expect(
          parseLink('hysteria2://pw@1.2.3.4:443?sni=a.com&fm=${_fm(mask)}'),
          isNull,
          reason: '$mask',
        );
      }
    });
  });

  group('Xray JSON', () {
    test("a Hysteria2 outbound's Salamander is kept", () {
      final List<String> links = linksFromXrayJson(
        jsonEncode(<String, Object>{
          'outbounds': <Object>[
            <String, Object>{
              'protocol': 'hysteria',
              'settings': <String, Object>{'address': '1.2.3.4', 'port': 443},
              'streamSettings': <String, Object>{
                'network': 'hysteria',
                'security': 'tls',
                'tlsSettings': <String, Object>{'serverName': 'a.com'},
                'hysteriaSettings': <String, Object>{
                  'version': 2,
                  'auth': 'pw',
                },
                'finalmask': <String, Object>{
                  'udp': <Object>[
                    <String, Object>{
                      'type': 'salamander',
                      'settings': <String, Object>{'password': 'x'},
                    },
                  ],
                },
              },
            },
          ],
        }),
      );
      final XrayClientResult client = parseLink(links.single)!.client;
      expect(client.obfsPassword, 'x');
      expect(_yaml(client), contains('type: salamander'));
    });

    test("a VLESS outbound's mask is kept", () {
      final List<String> links = linksFromXrayJson(
        jsonEncode(<String, Object>{
          'outbounds': <Object>[
            <String, Object>{
              'protocol': 'vless',
              'settings': <String, Object>{
                'address': '1.2.3.4',
                'port': 443,
                'id': _id,
                'encryption': 'none',
              },
              'streamSettings': <String, Object>{
                'network': 'raw',
                'security': 'tls',
                'tlsSettings': <String, Object>{'serverName': 'a.com'},
                'finalmask': _fragment,
              },
            },
          ],
        }),
      );
      expect(_stream(parseLink(links.single)!.client)['finalmask'], _fragment);
    });
  });
}
