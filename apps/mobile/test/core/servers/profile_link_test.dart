import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/free/free_mode.dart';
import 'package:nebula_mobile/core/servers/profile_link.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/storage/advanced_settings_store.dart';
import 'package:nebula_mobile/core/xray/local_proxy.dart';
import 'package:nebula_mobile/core/xray/xray_config.dart';

const String _id = '0f1e2d3c-4b5a-4978-8a6b-5c4d3e2f1a0b';

void main() {
  test('a Worker link through a clean address reads as a profile', () {
    // The shape a Cloudflare Worker panel hands out: the address is an edge
    // address, the Worker is named by sni and host.
    final ImportedProfile? profile = parseVlessLink(
      '  vless://$_id@188.114.97.6:443?encryption=none&security=tls'
      '&sni=app.example.workers.dev&fp=randomized&alpn=http%2F1.1&type=ws'
      '&host=app.example.workers.dev&path=%2Fabc%3Fed%3D2560#My%20Worker \n',
    );
    expect(profile, isNotNull);
    expect(profile!.name, 'My Worker');
    expect(profile.client.uuid, _id);
    expect(profile.client.serverAddress, '188.114.97.6');
    expect(profile.client.port, 443);
    expect(profile.client.sni, 'app.example.workers.dev');
    expect(profile.client.transport, 'websocket');
    expect(profile.client.transportSecurity, 'tls');
    expect(profile.client.path, '/abc?ed=2560');
  });

  test('what is left out takes the usual value', () {
    final ImportedProfile profile = parseVlessLink(
      'VLESS://${_id.toUpperCase()}@edge.example.com?security=tls&type=xhttp',
    )!;
    expect(profile.name, 'edge.example.com');
    expect(profile.client.uuid, _id);
    expect(profile.client.port, 443);
    expect(profile.client.sni, 'edge.example.com');
    expect(profile.client.transport, 'xhttp');
    expect(profile.client.path, '/');
  });

  test('a gRPC link carries its service name, not a path', () {
    final ImportedProfile profile = parseVlessLink(
      'vless://$_id@edge.example.com:2053?security=tls&type=grpc'
      '&serviceName=tunnel&sni=edge.example.com',
    )!;
    expect(profile.client.transport, 'grpc');
    expect(profile.client.serviceName, 'tunnel');
    expect(profile.client.path, isNull);
    expect(profile.client.port, 2053);
  });

  test('the config written from a link dials what the link said', () {
    final ImportedProfile profile = parseVlessLink(
      'vless://$_id@188.114.97.6:8443?security=tls&type=ws'
      '&sni=app.example.workers.dev&path=%2Fws',
    )!;
    final Map<String, dynamic> config = jsonDecode(
      renderXrayClientConfigJson(
        profile.client,
        localProxy: const LocalProxy(
          port: 20443,
          username: 'n0011223344556677',
          password: '00112233445566778899aabbccddeeff',
        ),
      ),
    ) as Map<String, dynamic>;
    final Map<String, dynamic> outbound = (config['outbounds'] as List<dynamic>)
        .cast<Map<String, dynamic>>()
        .firstWhere((Map<String, dynamic> o) => o['tag'] == 'proxy');
    final Map<String, dynamic> server =
        outbound['settings'] as Map<String, dynamic>;
    final Map<String, dynamic> stream =
        outbound['streamSettings'] as Map<String, dynamic>;
    expect(server['address'], '188.114.97.6');
    expect(server['port'], 8443);
    expect(stream['network'], 'websocket');
    expect((stream['wsSettings'] as Map<String, dynamic>)['path'], '/ws');
    expect(
      (stream['tlsSettings'] as Map<String, dynamic>)['serverName'],
      'app.example.workers.dev',
    );
  });

  group('refused rather than approximated', () {
    const String base = 'vless://$_id@edge.example.com:443';
    final Map<String, String> links = <String, String>{
      'not a link': 'hello',
      'another protocol':
          'trojan://secret@edge.example.com:443?security=tls&type=ws',
      'no TLS': '$base?security=none&type=ws',
      'TLS not stated': '$base?type=ws',
      'REALITY on WebSocket':
          '$base?security=reality&type=ws&pbk=abc&sni=www.example.com',
      'REALITY with no key': '$base?security=reality&sni=www.example.com',
      'REALITY with no name': '$base?security=reality&pbk=abc',
      'certificate checks off': '$base?security=tls&type=ws&allowInsecure=1',
      'an XTLS flow': '$base?security=tls&type=ws&flow=xtls-rprx-vision',
      'an encryption this app does not speak':
          '$base?security=tls&type=ws&encryption=mlkem768x25519plus',
      'an ECH name with nowhere to look it up':
          '$base?security=tls&type=ws&ech=cloudflare-ech.com',
      'a Host that is no name':
          '$base?security=tls&type=ws&sni=a.example.com&host=b%20c',
      'not a UUID':
          'vless://password@edge.example.com:443?security=tls&type=ws',
      'no address': 'vless://$_id@:443?security=tls&type=ws',
      'port zero': 'vless://$_id@edge.example.com:0?security=tls&type=ws',
    };
    for (final MapEntry<String, String> link in links.entries) {
      test(link.key, () => expect(parseVlessLink(link.value), isNull));
    }
  });

  group('other protocols', () {
    Map<String, dynamic> outbound(ImportedProfile profile) {
      final Map<String, dynamic> config = jsonDecode(
        renderXrayDelayProbeConfigJson(profile.client),
      ) as Map<String, dynamic>;
      return (config['outbounds'] as List<dynamic>).first
          as Map<String, dynamic>;
    }

    test('VLESS REALITY with Vision', () {
      final ImportedProfile profile = parseLink(
        'vless://$_id@203.0.113.10:443?security=reality&type=tcp'
        '&flow=xtls-rprx-vision&sni=www.speedtest.net&fp=chrome'
        '&pbk=sP-3pewJA6ngGyEzunuBw6yLYPLbt00A2dDmVdMP1ks&sid=613165694276f61b'
        '#Reality-443',
      )!;
      expect(profile.name, 'Reality-443');
      final Map<String, dynamic> out = outbound(profile);
      final Map<String, dynamic> stream =
          out['streamSettings'] as Map<String, dynamic>;
      expect(stream['security'], 'reality');
      expect(stream['network'], 'raw');
      final Map<String, dynamic> reality =
          stream['realitySettings'] as Map<String, dynamic>;
      expect(reality['serverName'], 'www.speedtest.net');
      expect(
        reality['publicKey'],
        'sP-3pewJA6ngGyEzunuBw6yLYPLbt00A2dDmVdMP1ks',
      );
      expect(reality['shortId'], '613165694276f61b');
      expect(jsonEncode(out), contains('xtls-rprx-vision'));
      // No TLS settings of its own: REALITY proves the server by its key.
      expect(stream.containsKey('tlsSettings'), isFalse);
    });

    test('Vision is never wrapped in Mux', () {
      final ImportedProfile profile = parseLink(
        'vless://$_id@example.com:443?security=tls&type=tcp'
        '&flow=xtls-rprx-vision&sni=example.com',
      )!;
      final Map<String, dynamic> config = jsonDecode(
        renderXrayDelayProbeConfigJson(
          profile.client,
          settings: AdvancedSettings.defaults.copyWith(muxEnabled: true),
        ),
      ) as Map<String, dynamic>;
      final Map<String, dynamic> out =
          (config['outbounds'] as List<dynamic>).first as Map<String, dynamic>;
      expect(out.containsKey('mux'), isFalse);
    });

    test('Trojan over WebSocket keeps TLS and the certificate check', () {
      final ImportedProfile profile = parseLink(
        'trojan://s3cret%40pw@cdn.example.com:443?type=ws&path=%2Ft'
        '&sni=cdn.example.com#My%20Trojan',
      )!;
      final Map<String, dynamic> out = outbound(profile);
      expect(out['protocol'], 'trojan');
      // Newer Xray servers drop a Trojan client's UDP when it comes in Mux.
      expect(out.containsKey('mux'), isFalse);
      final Map<String, dynamic> server =
          out['settings'] as Map<String, dynamic>;
      expect(server['password'], 's3cret@pw');
      final Map<String, dynamic> stream =
          out['streamSettings'] as Map<String, dynamic>;
      expect(stream['security'], 'tls');
      expect((stream['wsSettings'] as Map<String, dynamic>)['path'], '/t');
      expect(jsonEncode(stream), isNot(contains('allowInsecure')));
    });

    test('Shadowsocks in each form', () {
      final String encoded = base64Url
          .encode(utf8.encode('chacha20-ietf-poly1305:pw-123'))
          .replaceAll('=', '');
      final String old = base64.encode(
        utf8.encode('aes-256-gcm:pw-123@ss.example.com:8388'),
      );
      for (final String link in <String>[
        'ss://$encoded@ss.example.com:8388#SIP002',
        'ss://aes-256-gcm:pw-123@ss.example.com:8388#Plain',
        'ss://$old#Old',
      ]) {
        final ImportedProfile? profile = parseLink(link);
        expect(profile, isNotNull, reason: link);
        final Map<String, dynamic> server =
            outbound(profile!)['settings'] as Map<String, dynamic>;
        expect(server['password'], 'pw-123', reason: link);
        expect(<String>[
          'chacha20-poly1305',
          'aes-256-gcm',
        ], contains(server['method']));
        expect(server['port'], 8388);
      }
    });

    test('Hysteria2 with Salamander', () {
      final ImportedProfile profile = parseLink(
        'hysteria2://auth-1@hy.example.com:8443/?sni=hy.example.com'
        '&obfs=salamander&obfs-password=salt#Hy',
      )!;
      expect(profile.client.transport, 'hysteria');
      expect(profile.client.uuid, 'auth-1');
      expect(profile.client.obfsPassword, 'salt');
    });

    // Nebula's own subscription links: these two shapes were refused, so a
    // Nebula link could not be added under Your links.
    test('VLESS REALITY over XHTTP keeps its path', () {
      final ImportedProfile profile = parseLink(
        'vless://$_id@203.0.113.10:8457?type=xhttp&security=reality'
        '&encryption=none&sni=www.speedtest.net&fp=chrome&pbk=key&sid=ab'
        '&path=%2Fx&host=www.speedtest.net#R',
      )!;
      expect(profile.client.transport, 'xhttp');
      expect(profile.client.transportSecurity, 'reality');
      expect(profile.client.path, '/x');
      expect(profile.client.realityPublicKey, 'key');
    });

    test('Hysteria2 with its ports in the address', () {
      for (final MapEntry<String, (int, String?)> ports
          in <String, (int, String?)>{
            '443,20000-50000': (443, '443,20000-50000'),
            '20000-50000': (20000, '20000-50000'),
            '443': (443, null),
          }.entries) {
        for (final String host in <String>['example.com', '[2001:db8::1]']) {
          for (final String rest in <String>[
            '',
            '/#n',
            '/?sni=a.example.com#n',
            '?sni=a.example.com',
          ]) {
            final XrayClientResult? c = parseLink(
              'hy2://p%40w@$host:${ports.key}$rest',
            )?.client;
            expect(
              (c?.port, c?.portHop, c?.uuid),
              (ports.value.$1, ports.value.$2, 'p@w'),
              reason: '$host:${ports.key}$rest',
            );
          }
        }
      }
    });

    test('Hysteria2 speeds and packet sizes reach its config', () {
      final ImportedProfile profile = parseLink(
        'hysteria2://a@example.com:443?obfs=gecko&obfs-password=x'
        '&minPacketSize=600&maxPacketSize=1300&upmbps=20&downmbps=100',
      )!;
      final String config = renderXrayClientConfigJson(
        profile.client,
        localProxy: const LocalProxy(port: 1, username: 'u', password: 'p'),
      );
      expect(config, contains(r'bandwidth:\n  up: 20 mbps\n  down: 100 mbps'));
      expect(config, contains('minPacketSize: 600'));
      final XrayClientResult plain = parseLink(
        'hysteria2://a@example.com:443?obfs=none&upmbps=fast',
      )!.client;
      expect((plain.obfsPassword, plain.linkExtras), (null, null));
    });

    test('Hysteria2 with port hopping keeps the range', () {
      final ImportedProfile profile = parseLink(
        'hysteria2://a%3Ab@hy.example.com:8450/?sni=hy.example.com'
        '&obfs=salamander&obfs-password=salt&mport=20000-50000#Hy',
      )!;
      expect(profile.client.portHop, '20000-50000');
      expect(profile.client.port, 8450);
    });

    final Map<String, String> refused = <String, String>{
      'Trojan with certificate checks off':
          'trojan://pw@example.com:443?type=ws&allowInsecure=1',
      'Trojan without TLS': 'trojan://pw@example.com:443?security=none',
      'Shadowsocks through a plugin':
          'ss://aes-256-gcm:pw@example.com:8388?plugin=v2ray-plugin',
      'Shadowsocks with a stream cipher':
          'ss://aes-256-cfb:pw@example.com:8388',
      'Hysteria2 with certificate checks off':
          'hysteria2://a@example.com:443/?insecure=1',
      'Hysteria2 port hopping that is not ports':
          'hysteria2://a@example.com:443/?mport=443-abc',
      'Hysteria2 with an unknown obfuscation':
          'hysteria2://a@example.com:443/?obfs=gost&obfs-password=x',
      'VMess, which this app does not speak': 'vmess://eyJhZGQiOiJ4In0=',
      // A newline smuggled into a field became a key of its author's choosing
      // in the Hysteria2 config.
      'Hysteria2 with a line break in its SNI':
          'hysteria2://a@example.com:443/?sni=x%0Ainsecure%3A%20true',
      'Hysteria2 with a line break in its password':
          'hysteria2://a%0Dx@example.com:443/?sni=example.com',
    };
    for (final MapEntry<String, String> link in refused.entries) {
      test('refused: ${link.key}', () => expect(parseLink(link.value), isNull));
    }
  });

  test('a name that is not UTF-8 costs the name, not the link', () {
    const String link =
        'vless://0b6f4a3e-1c2d-4e5f-8a9b-0c1d2e3f4a5b@a.example.test:443'
        '?type=ws&security=tls&sni=a.example.test&path=%2Fws';
    final ImportedProfile? profile = parseLink('$link#%D3%C7%ED%CA');
    expect(profile?.name, 'a.example.test');
    expect(profile?.client.path, '/ws');
    // In the part that decides the connection, it is refused.
    expect(parseLink('$link%FF#Name'), isNull);
  });

  test('a link keeps its Encrypted Client Hello setting', () {
    // v2rayN's own subscription line; without ECH, Cloudflare carried
    // nothing from Iran.
    final ImportedProfile? profile = parseLink(
      'vless://11111111-1111-4111-8111-111111111111@relay.example.org:2053'
      '?path=%2Fapi%2Fv1%2Fupdate&security=tls&encryption=none&insecure=0'
      '&host=relay.example.org&type=ws&allowInsecure=0&sni=relay.example.org'
      '&ech=cloudflare-ech.com%2Budp%3A%2F%2F1.1.1.1#WS-CF-auto',
    );
    expect(profile?.client.echConfigList, 'cloudflare-ech.com+udp://1.1.1.1');
    expect(
      parseLink(
        'vless://$_id@h.example.org:443?security=tls&type=ws&sni=h.example.org',
      )?.client.echConfigList,
      isNull,
    );
  });

  group('vmess', () {
    String vmess(Map<String, Object> fields) =>
        'vmess://${base64.encode(utf8.encode(jsonEncode(fields)))}';
    const Map<String, Object> wsPlain = <String, Object>{
      'v': '2',
      'ps': 'Relay-VMess-WS',
      'add': '203.0.113.10',
      'port': '8880',
      'id': '0f1e2d3c-4b5a-4968-8776-655443322110',
      'aid': '0',
      'scy': 'auto',
      'net': 'ws',
      'type': 'none',
      'host': '',
      'path': '/vm-ws',
      'tls': '',
    };

    test('a WebSocket link without TLS reads, under its own name', () {
      final ImportedProfile? profile = parseLink(vmess(wsPlain));
      expect(profile?.name, 'Relay-VMess-WS');
      expect(profile?.client.protocol, 'vmess');
      expect(profile?.client.transport, 'websocket');
      expect(profile?.client.transportSecurity, 'none');
      expect(profile?.client.port, 8880);
      expect(profile?.client.path, '/vm-ws');
      expect(
        LocalServerRepository.displayNameOf(profile!.client),
        'VMess WebSocket',
      );
    });

    test('a link with TLS keeps its name check', () {
      final ImportedProfile? profile = parseLink(
        vmess(<String, Object>{
          ...wsPlain,
          'tls': 'tls',
          'host': 'cdn.example.com',
          'sni': 'cdn.example.com',
        }),
      );
      expect(profile?.client.transportSecurity, 'tls');
      expect(profile?.client.sni, 'cdn.example.com');
    });

    test('raw TCP dressed as HTTP reads, and is written so', () {
      final ImportedProfile? profile = parseLink(
        vmess(<String, Object>{
          ...wsPlain,
          'net': 'tcp',
          'type': 'http',
          'host': 'www.bing.com',
          'path': '/',
        }),
      );
      expect(profile?.client.httpDisguise, isTrue);
      expect(profile?.client.sni, 'www.bing.com');
      final String config = renderXrayClientConfigJson(
        profile!.client,
        localProxy: const LocalProxy(port: 1, username: 'u', password: 'p'),
      );
      expect(config, contains('"type":"http"'));
      expect(config, contains('"Host":["www.bing.com"]'));
    });

    test('what the app cannot do is refused', () {
      for (final Map<String, Object> bad in <Map<String, Object>>[
        <String, Object>{...wsPlain, 'aid': '64'},
        <String, Object>{...wsPlain, 'net': 'tcp', 'type': 'srtp'},
        <String, Object>{...wsPlain, 'tls': 'tls', 'allowInsecure': '1'},
        <String, Object>{...wsPlain, 'id': 'not-a-uuid'},
      ]) {
        expect(parseLink(vmess(bad)), isNull, reason: '$bad');
      }
      expect(parseLink('vmess://not base64 at all'), isNull);
    });
  });

  test('a VLESS Encryption link reads, with no TLS around it', () {
    final ImportedProfile? profile = parseLink(
      'vless://0f1e2d3c-4b5a-4968-8776-655443322110@203.0.113.7:8461'
      '?type=tcp&security=none&encryption=mlkem768x25519plus.native.0rtt.abc'
      '#Enc',
    );
    expect(profile?.client.transportSecurity, 'none');
    expect(profile?.client.encryption, startsWith('mlkem768x25519plus.'));
    expect(
      parseLink(
        'vless://0f1e2d3c-4b5a-4968-8776-655443322110@203.0.113.7:8461'
        '?type=ws&security=none&encryption=mlkem768x25519plus.x#Enc',
      ),
      isNull,
    );
  });

  group('a link\'s own transport settings', () {
    const String base = 'vless://$_id@edge.example.com:443?security=';
    const LocalProxy proxy = LocalProxy(port: 1, username: 'u', password: 'p');

    Map<String, dynamic> stream(
      String link, {
      AdvancedSettings settings = AdvancedSettings.defaults,
    }) {
      final ImportedProfile? profile = parseLink(link);
      expect(profile, isNotNull, reason: link);
      final Map<String, dynamic> config = jsonDecode(
        renderXrayClientConfigJson(
          profile!.client,
          localProxy: proxy,
          settings: settings,
        ),
      ) as Map<String, dynamic>;
      return (config['outbounds'] as List<dynamic>)
              .cast<Map<String, dynamic>>()
              .firstWhere(
                (Map<String, dynamic> o) => o['tag'] == 'proxy',
              )['streamSettings']
          as Map<String, dynamic>;
    }

    test('a Host beside another TLS name is sent, and the name checked', () {
      const String names = '&sni=a.example.com&host=b.example.com';
      final Map<String, dynamic> ws = stream('${base}tls&type=ws$names');
      expect(
        (ws['wsSettings'] as Map<String, dynamic>)['host'],
        'b.example.com',
      );
      expect(
        (ws['tlsSettings'] as Map<String, dynamic>)['serverName'],
        'a.example.com',
      );
      expect(
        stream('${base}tls&type=xhttp$names')['xhttpSettings'],
        containsPair('host', 'b.example.com'),
      );
      expect(
        stream('${base}tls&type=grpc&mode=multi$names')['grpcSettings'],
        allOf(
          containsPair('authority', 'b.example.com'),
          containsPair('multiMode', true),
        ),
      );
      // Raw TCP has nowhere to send one.
      expect(parseLink('${base}tls&type=tcp$names')?.client.linkExtras, isNull);
    });

    test('REALITY runs under gRPC', () {
      final Map<String, dynamic> s = stream(
        '${base}reality&type=grpc&serviceName=x&pbk=abc&sni=www.example.com',
      );
      expect(s['network'], 'grpc');
      expect(s['realitySettings'], containsPair('publicKey', 'abc'));
    });

    test('VLESS Encryption keeps the TLS around it', () {
      final ImportedProfile? profile = parseLink(
        '${base}tls&type=ws&sni=a.example.com'
        '&encryption=mlkem768x25519plus.native.0rtt.abc',
      );
      expect(profile?.client.transportSecurity, 'tls');
      expect(profile?.client.encryption, startsWith('mlkem768x25519plus.'));
    });

    test('XHTTP takes the known settings, and those only', () {
      final String extra = Uri.encodeQueryComponent(
        jsonEncode(<String, Object>{
          'xPaddingBytes': '100-1000',
          'xmux': <String, Object>{'maxConcurrency': '16-32', 'other': 1},
          'masterKeyLog': '/tmp/x',
          'sockopt': <String, Object>{'dialerProxy': 'x'},
        }),
      );
      final String link =
          '${base}tls&type=xhttp&mode=stream-up&alpn=h3&fp=firefox&extra=$extra';
      for (final bool help in <bool>[false, true]) {
        final Map<String, dynamic> s = stream(
          link,
          settings: AdvancedSettings.defaults.copyWith(extraHelp: help),
        );
        expect(s['xhttpSettings'], <String, dynamic>{
          'path': '/',
          'mode': 'stream-up',
          'xPaddingBytes': '100-1000',
          'xmux': <String, dynamic>{'maxConcurrency': '16-32'},
        });
        expect(s['tlsSettings'], containsPair('fingerprint', 'firefox'));
        expect(s['tlsSettings'], containsPair('alpn', <String>['h3']));
        expect(jsonEncode(s), isNot(contains('masterKeyLog')));
      }
    });

    test('what the engine would not start with is left out', () {
      String extras(String mode, Map<String, Object> extra) =>
          parseLink(
            '${base}tls&type=xhttp&mode=$mode'
            '&extra=${Uri.encodeQueryComponent(jsonEncode(extra))}',
          )!.client.linkExtras ??
          '';
      final Map<String, Object> odd = <String, Object>{
        'downloadSettings': <String, Object>{'address': 'other.example.com'},
        'xPaddingBytes': '0-100',
        'xPaddingMethod': 'none-such',
        'uplinkHTTPMethod': 'GET',
        'scMaxEachPostBytes': 'lots',
        'headers': <String, Object>{'Host': 'x', 'A': 1},
        'xmux': <String, Object>{'maxConcurrency': 1, 'maxConnections': 2},
      };
      expect(extras('auto', odd), isEmpty);
      expect(jsonDecode(extras('packet-up', odd)), <String, dynamic>{
        'xhttp': <String, dynamic>{
          'mode': 'packet-up',
          'uplinkHTTPMethod': 'GET',
        },
      });
    });

    test('a fingerprint the engine does not know leaves the usual one', () {
      expect(
        parseLink('${base}tls&type=ws&fp=netscape')?.client.fingerprint,
        isNull,
      );
      expect(
        parseLink('${base}reality&pbk=abc&sni=www.example.com&fp=unsafe')
            ?.client
            .fingerprint,
        isNull,
      );
    });

    test('raw TCP dressed as HTTP reads from a VLESS link too', () {
      final Map<String, dynamic> s = stream(
        '${base}reality&type=tcp&headerType=http&host=b.example.com'
        '&pbk=abc&sni=www.example.com',
      );
      expect(
        jsonEncode(s['tcpSettings']),
        contains('"Host":["b.example.com"]'),
      );
    });

    test('they are kept with the connection', () async {
      final XrayClientResult client = parseLink(
        '${base}tls&type=xhttp&mode=stream-up&host=b.example.com'
        '&sni=a.example.com',
      )!.client;
      expect(client.linkExtras, contains('stream-up'));
      expect(client.linkExtras, contains('b.example.com'));
      expect(client.atAddress('2001:db8::1').linkExtras, client.linkExtras);
    });

    test('a VMess link names its mode and any cipher', () {
      String vmess(Map<String, Object> f) =>
          'vmess://${base64.encode(utf8.encode(jsonEncode(<String, Object>{'add': 'edge.example.com', 'port': 443, 'id': _id, 'tls': 'tls', ...f})))}';
      expect(
        parseLink(vmess(<String, Object>{'net': 'ws', 'type': 'auto'})),
        isNotNull,
      );
      expect(
        parseLink(vmess(<String, Object>{'net': 'ws', 'scy': 'none'})),
        isNotNull,
      );
      expect(
        stream(
          vmess(<String, Object>{'net': 'xhttp', 'type': 'packet-up'}),
        )['xhttpSettings'],
        containsPair('mode', 'packet-up'),
      );
    });
  });
}
