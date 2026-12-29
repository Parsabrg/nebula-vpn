import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/routing/tunnel_routes.dart';
import 'package:nebula_mobile/core/xray/linux_tunnel_config.dart';
import 'package:nebula_mobile/core/xray/windows_tunnel_config.dart';

void main() {
  _killSwitchRanges();

  const String profile = '''server: vpn.example.org:8450
auth: test-credential
tls:
  sni: vpn.example.org
  insecure: false
''';

  test(
    'all IPv4 and IPv6 traffic is captured with only transport excluded',
    () {
      final String config = windowsHysteriaFullTunnelConfig(
        profile,
        '203.0.113.4',
      );
      expect(config, contains('server: 203.0.113.4:8450\n'));
      expect(config, contains('sni: vpn.example.org'));
      expect(config, contains('insecure: false'));
      expect(config, contains('ipv4: [0.0.0.0/0]'));
      expect(config, contains('ipv6: ["::/0"]'));
      expect(config, contains('ipv4Exclude: [203.0.113.4/32]'));
      expect(config, isNot(contains('youtube')));
    },
  );

  test('the quoted server the renderer writes, with port hopping', () {
    // As renderXrayClientConfigJson writes it since the YAML was quoted.
    final String config = windowsHysteriaFullTunnelConfig(
      'server: "vpn.example.org:443,20000-50000"\nauth: "x"\n',
      '203.0.113.4',
    );
    expect(config, contains('server: 203.0.113.4:443,20000-50000\n'));
    expect(
      windowsHysteriaFullTunnelConfig(
        'server: "vpn.example.org:8450"\n',
        '203.0.113.4',
      ),
      contains('server: 203.0.113.4:8450\n'),
    );
    expect(
      () => windowsHysteriaFullTunnelConfig(
        'server: "vpn.example.org:99999"\n',
        '203.0.113.4',
      ),
      throwsStateError,
    );
  });

  test('"Allow local network" keeps private networks off the TUN', () {
    // A work network behind the office router (192.168.150.x) went into
    // the tunnel with Hysteria2 on a Windows desktop.
    final String config = windowsHysteriaFullTunnelConfig(
      profile,
      '203.0.113.4',
      exclude: kPrivateRanges,
    );
    expect(
      config,
      contains(
        'ipv4Exclude: [203.0.113.4/32, 10.0.0.0/8, 172.16.0.0/12, '
        '192.168.0.0/16, 169.254.0.0/16]',
      ),
    );
    expect(
      routesSkipLocalNetwork(tunnelRoutes(bypassLocalNetwork: true)),
      isTrue,
    );
    expect(
      routesSkipLocalNetwork(tunnelRoutes(bypassLocalNetwork: false)),
      isFalse,
    );
    expect(routesSkipLocalNetwork(null), isFalse);
  });

  test('a server reached over IPv6 is pinned and kept out by that address', () {
    final String config = windowsHysteriaFullTunnelConfig(
      'server: "[2001:db8::7]:8450,20000-50000"\nauth: x\n',
      '2001:db8::7',
      exclude: <String>['10.0.0.0/8'],
    );
    expect(config, startsWith('server: "[2001:db8::7]:8450,20000-50000"\n'));
    expect(config, contains('ipv6Exclude: ["2001:db8::7/128"]\n'));
    expect(config, contains('ipv4Exclude: [10.0.0.0/8]\n'));
    expect(hysteriaServerHost(config), '2001:db8::7');
  });

  test("WireGuard's endpoint takes the IPv6 address in brackets", () {
    final Map<String, dynamic> pinned = windowsXrayPinnedUpstream(
      <String, dynamic>{
        'outbounds': <dynamic>[
          <String, dynamic>{
            'tag': 'proxy',
            'settings': <String, dynamic>{
              'address': <dynamic>['10.0.0.2/32'],
              'peers': <dynamic>[
                <String, dynamic>{'endpoint': 'wg.example.org:51820'},
              ],
            },
          },
        ],
      },
      'wg.example.org',
      '2001:db8::7',
    );
    expect(
      jsonEncode(pinned),
      allOf(contains('"[2001:db8::7]:51820"'), contains('"10.0.0.2/32"')),
    );
  });

  test('Xray dials a server that has only an IPv6 address', () async {
    final ServerSocket server = await ServerSocket.bind('::1', 0);
    final ServerSocket free = await ServerSocket.bind('127.0.0.1', 0);
    final int port = free.port;
    await free.close();
    final Directory folder = await Directory.systemTemp.createTemp('v6-');
    final File file = File('${folder.path}/c.json');
    await file.writeAsString(
      jsonEncode(
        windowsXrayPinnedUpstream(
          <String, dynamic>{
            // As the app writes it: IPv4 answers only for what people open.
            'dns': <String, dynamic>{
              'servers': <String>['127.0.0.1'],
              'queryStrategy': 'UseIPv4',
            },
            'inbounds': <dynamic>[
              <String, dynamic>{
                'port': port,
                'listen': '127.0.0.1',
                'protocol': 'dokodemo-door',
                'settings': <String, dynamic>{
                  'address': '192.0.2.1',
                  'port': 80,
                },
              },
            ],
            'outbounds': <dynamic>[
              <String, dynamic>{
                'tag': 'proxy',
                'protocol': 'trojan',
                'settings': <String, dynamic>{
                  'servers': <dynamic>[
                    <String, dynamic>{
                      'address': 'only6.example.test',
                      'port': server.port,
                      'password': 'x',
                    },
                  ],
                },
              },
            ],
          },
          'only6.example.test',
          '::1',
        ),
      ),
    );
    final Process xray = await Process.start(
      Platform.environment['NEBULA_XRAY']!,
      <String>['run', '-c', file.path],
    );
    try {
      final Future<Socket> reached = server.first;
      for (int i = 0; i < 40; i++) {
        try {
          final Socket client = await Socket.connect('127.0.0.1', port);
          client.write('hello');
          break;
        } on SocketException {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
      (await reached.timeout(const Duration(seconds: 5))).destroy();
    } finally {
      xray.kill();
      await xray.exitCode;
      await server.close();
      await folder.delete(recursive: true);
    }
  }, skip: Platform.environment['NEBULA_XRAY'] == null);

  test('missing numeric upstream fails instead of allowing a route loop', () {
    expect(
      () => windowsHysteriaFullTunnelConfig(profile, ''),
      throwsStateError,
    );
    expect(
      () => windowsHysteriaFullTunnelConfig(profile, 'vpn.example.org'),
      throwsStateError,
    );
    expect(
      () => windowsHysteriaFullTunnelConfig('auth: secret', '203.0.113.4'),
      throwsStateError,
    );
  });

  test(
    'Windows preserves profile DNS including ad-block and custom choices',
    () {
      for (final String ip in <String>[
        '94.140.14.140',
        '94.140.14.14',
        '1.1.1.1',
      ]) {
        expect(
          windowsTunnelDnsServers(<String, dynamic>{
            'dns': <String, dynamic>{
              'servers': <String>[ip],
            },
          }),
          <String>[ip],
        );
      }
      expect(
        () => windowsTunnelDnsServers(<String, dynamic>{}),
        throwsStateError,
      );
      expect(
        () => windowsTunnelDnsServers(<String, dynamic>{
          'dns': <String, dynamic>{
            'servers': <String>['resolver; injected'],
          },
        }),
        throwsStateError,
      );
    },
  );

  test('helper command preserves spaces, apostrophes and Unicode', () {
    final String quoted = windowsPowerShellLiteral(
      "C:\\Users\\Test O'Name\\VPN فارسی\\config.yaml",
    );
    expect(quoted, "'C:\\Users\\Test O''Name\\VPN فارسی\\config.yaml'");
    final List<int> bytes = base64Decode(windowsEncodedCommand(quoted));
    expect(
      String.fromCharCodes(<int>[
        for (int i = 0; i < bytes.length; i += 2) bytes[i] | bytes[i + 1] << 8,
      ]),
      quoted,
    );
  });

  group('Xray full tunnel', () {
    // Measured on a laptop: with the server named by hostname, Xray looked it
    // up through Windows DNS, which the tunnel sends into the tunnel. Nothing
    // went anywhere while the app said Protected.
    final Map<String, dynamic> config = <String, dynamic>{
      'dns': <String, dynamic>{
        'servers': <String>['tcp://94.140.14.140'],
      },
      'outbounds': <Map<String, dynamic>>[
        <String, dynamic>{
          'tag': 'proxy',
          'protocol': 'vless',
          'settings': <String, dynamic>{
            'vnext': <Map<String, dynamic>>[
              <String, dynamic>{'address': 'cdn.example.org', 'port': 443},
            ],
          },
          'streamSettings': <String, dynamic>{
            'network': 'grpc',
            'tlsSettings': <String, dynamic>{'serverName': 'cdn.example.org'},
          },
        },
        <String, dynamic>{'tag': 'dns-out', 'protocol': 'dns'},
      ],
    };

    test('resolves its server to the address the app pinned', () {
      final Map<String, dynamic> pinned = windowsXrayPinnedUpstream(
        config,
        'cdn.example.org',
        '104.16.1.1',
      );
      final Map<String, dynamic> dns = pinned['dns'] as Map<String, dynamic>;
      expect(dns['hosts'], <String, dynamic>{'cdn.example.org': '104.16.1.1'});
      expect(dns['servers'], <String>['tcp://94.140.14.140']);
      final Map<String, dynamic> proxy =
          (pinned['outbounds'] as List<dynamic>).first as Map<String, dynamic>;
      final Map<String, dynamic> stream =
          proxy['streamSettings'] as Map<String, dynamic>;
      expect(stream['sockopt'], <String, dynamic>{'domainStrategy': 'UseIPv4'});
      // The hostname stays for TLS and the headers Cloudflare routes on.
      expect(jsonEncode(proxy), contains('"address":"cdn.example.org"'));
      expect(stream['network'], 'grpc');
      expect((pinned['outbounds'] as List<dynamic>)[1], <String, dynamic>{
        'tag': 'dns-out',
        'protocol': 'dns',
      });
    });

    test('a server named by address is left alone', () {
      expect(
        windowsXrayPinnedUpstream(config, '104.16.1.1', '104.16.1.1'),
        same(config),
      );
    });
  });

  test("the full tunnel asks the profile's resolvers, not a fixed one", () {
    final Map<String, dynamic> tun = windowsXrayTunConfig(<String, dynamic>{
      'dns': <String, dynamic>{
        'servers': <String>['9.9.9.9', '1.1.1.1'],
      },
      'outbounds': <Map<String, dynamic>>[
        <String, dynamic>{'tag': 'proxy', 'protocol': 'vless'},
      ],
    });

    final Map<String, dynamic> dns = tun['dns'] as Map<String, dynamic>;
    expect(dns['servers'], <String>['tcp://9.9.9.9', 'tcp://1.1.1.1']);
    final Map<String, dynamic> inbound =
        (tun['inbounds'] as List<dynamic>).single as Map<String, dynamic>;
    expect((inbound['settings'] as Map<String, dynamic>)['dns'], <String>[
      '9.9.9.9',
      '1.1.1.1',
    ]);
    expect(jsonEncode(tun), isNot(contains('94.140.14.140')));
  });

  test('the TUN reads hostnames as the local inbound did', () {
    // Without it, every domain rule matched nothing on the desktop.
    const Map<String, dynamic> sniffing = <String, dynamic>{
      'enabled': true,
      'routeOnly': true,
    };
    final Map<String, dynamic> source = <String, dynamic>{
      'dns': <String, dynamic>{
        'servers': <String>['9.9.9.9'],
      },
      'inbounds': <Map<String, dynamic>>[
        <String, dynamic>{'tag': 'socks-in', 'sniffing': sniffing},
      ],
      'outbounds': <Map<String, dynamic>>[
        <String, dynamic>{'tag': 'proxy', 'protocol': 'vless'},
      ],
    };
    Map<String, dynamic> inbound(Map<String, dynamic> tun) =>
        (tun['inbounds'] as List<dynamic>).single as Map<String, dynamic>;
    expect(inbound(windowsXrayTunConfig(source))['sniffing'], sniffing);
    expect(
      inbound(linuxXrayTunConfig(source, <String>['9.9.9.9']))['sniffing'],
      sniffing,
    );
    expect(
      inbound(
        windowsXrayTunConfig(<String, dynamic>{...source}..remove('inbounds')),
      ),
      isNot(contains('sniffing')),
    );
  });

  test('"Allow local network" sends private addresses out directly', () {
    final Map<String, dynamic> source = <String, dynamic>{
      'dns': <String, dynamic>{
        'servers': <String>['9.9.9.9'],
      },
      'outbounds': <Map<String, dynamic>>[
        <String, dynamic>{'tag': 'proxy', 'protocol': 'vless'},
      ],
      'routing': <String, dynamic>{
        'rules': <Map<String, dynamic>>[
          <String, dynamic>{'type': 'field', 'outboundTag': 'proxy'},
        ],
      },
    };
    final Map<String, dynamic> tun = windowsXrayTunConfig(
      source,
      localNetworkDirect: true,
    );

    final List<dynamic> rules =
        (tun['routing'] as Map<String, dynamic>)['rules'] as List<dynamic>;
    final int local = rules.indexWhere((dynamic r) {
      final Object? ip = (r as Map<String, dynamic>)['ip'];
      return ip is List<dynamic> && ip.contains('geoip:private');
    });
    // Ahead of the profile's own rules, so nothing sends them to the server.
    expect(local, lessThan(rules.length - 1));
    final String tag =
        (rules[local] as Map<String, dynamic>)['outboundTag'] as String;
    expect(
      (tun['outbounds'] as List<dynamic>).any(
        (dynamic o) =>
            (o as Map<String, dynamic>)['tag'] == tag &&
            o['protocol'] == 'freedom',
      ),
      isTrue,
    );
    expect(
      jsonEncode(windowsXrayTunConfig(source)),
      isNot(contains('geoip:private')),
    );
  });
}

void _killSwitchRanges() {
  bool blocked(List<String> ranges, String ip) {
    int n(String a) =>
        a.split('.').map(int.parse).fold(0, (int v, int o) => (v << 8) | o);
    return ranges.any((String r) {
      final List<String> ends = r.split('-');
      return n(ends[0]) <= n(ip) && n(ip) <= n(ends[1]);
    });
  }

  test('the kill switch blocks the internet but not the server or the LAN', () {
    final List<String> ranges = windowsKillSwitchBlockedIpv4(<String>[
      '203.0.113.4',
    ]);
    for (final String ip in <String>[
      '1.1.1.1',
      '8.8.8.8',
      '203.0.113.3',
      '203.0.113.5',
      '172.32.0.1',
      '240.0.0.1',
    ]) {
      expect(blocked(ranges, ip), isTrue, reason: ip);
    }
    for (final String ip in <String>[
      '203.0.113.4',
      '10.1.2.3',
      '192.168.1.1',
      '172.16.5.5',
      '169.254.1.1',
      '127.0.0.1',
      '224.0.0.251',
      '255.255.255.255',
    ]) {
      expect(blocked(ranges, ip), isFalse, reason: ip);
    }
    expect(ranges.first, '1.0.0.0-9.255.255.255');
    expect(ranges.last, '240.0.0.0-255.255.255.254');
  });

  test('the kill switch leaves a server on IPv6 open, and only it', () {
    expect(windowsKillSwitchBlockedIpv6('2001:db8::7'), <String>[
      '::-2001:db8::6',
      '2001:db8::8-fe7f:ffff:ffff:ffff:ffff:ffff:ffff:ffff',
      'fec0::-feff:ffff:ffff:ffff:ffff:ffff:ffff:ffff',
    ]);
    // Carried over a zero and over a full group.
    expect(
      windowsKillSwitchBlockedIpv6('2001:db8::').first,
      '::-2001:db7:ffff:ffff:ffff:ffff:ffff:ffff',
    );
    expect(
      windowsKillSwitchBlockedIpv6('2001:db8::ffff')[1],
      startsWith('2001:db8::1:0-'),
    );
    expect(windowsKillSwitchBlockedIpv6(), hasLength(2));
  });

  test('over WARP the kill switch opens only Cloudflare\'s gateways', () {
    final List<String> ranges = windowsKillSwitchBlockedIpv4(kWarpGatewayIpv4);
    // Gateways Aether has picked, and the edges of its ranges.
    for (final String ip in <String>[
      '162.159.198.75',
      '162.159.199.204',
      '162.159.192.0',
      '162.159.207.255',
      '188.114.96.1',
      '188.114.99.255',
      '192.168.1.1',
    ]) {
      expect(blocked(ranges, ip), isFalse, reason: ip);
    }
    for (final String ip in <String>[
      '1.1.1.1',
      '162.159.191.255',
      '162.159.208.0',
      '188.114.100.0',
      '104.16.123.96',
    ]) {
      expect(blocked(ranges, ip), isTrue, reason: ip);
    }
  });

  test('over the DNS tunnel DNS reaches its resolvers and nothing else', () {
    final List<String> ranges = windowsKillSwitchBlockedIpv4(<String>[
      '5.6.7.8',
      '9.9.9.9',
    ], local: false);
    expect(blocked(ranges, '5.6.7.8'), isFalse);
    expect(blocked(ranges, '9.9.9.9'), isFalse);
    // Not even the router: a lookup there leaks the name.
    expect(blocked(ranges, '192.168.1.1'), isTrue);
    expect(blocked(ranges, '8.8.8.8'), isTrue);
  });
}
