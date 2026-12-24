import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/network/dns_tunnel_engine.dart';
import 'package:nebula_mobile/core/network/dns_tunnel_sync.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/features/devices/devices_state.dart';
import 'package:nebula_mobile/features/devices/profile_order.dart';

const DnsTunnelDetails _details = DnsTunnelDetails(
  domains: <String>['nt.example.test', 'nt.backup.test'],
  key: '0123456789abcdef0123456789abcdef',
  encryptionMethod: 5,
  serverCode: 'server-1',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('first name active, the rest standby; TCP on the given port', () {
    final String config = renderDnsTunnelConfig(_details, 41234);

    expect(config, contains('DOMAINS = ["nt.example.test"]'));
    expect(config, contains('STANDBY_DOMAINS = ["nt.backup.test"]'));
    expect(config, contains('DATA_ENCRYPTION_METHOD = 5'));
    expect(
      config,
      contains('ENCRYPTION_KEY = "0123456789abcdef0123456789abcdef"'),
    );
    expect(config, contains('PROTOCOL_TYPE = "TCP"'));
    expect(config, contains('LISTEN_IP = "127.0.0.1"'));
    expect(config, contains('LISTEN_PORT = 41234'));
    expect(config, contains('TUNNEL_MODE = "legacy"'));
    // A connect tests its resolvers as quickly as a scan does.
    expect(config, contains('MTU_TEST_RETRIES_RESOLVERS = 1'));
    expect(config, contains('MTU_TEST_TIMEOUT_RESOLVERS = 1.5'));
    expect(config, isNot(contains('MTU_TEST_PARALLELISM_RESOLVERS')));
  });

  test('quotes cannot break out of a TOML string', () {
    final String config = renderDnsTunnelConfig(
      const DnsTunnelDetails(
        domains: <String>['a"b'],
        key: r'k\"',
        encryptionMethod: 5,
        serverCode: 's',
      ),
      1,
    );
    expect(config, contains(r'DOMAINS = ["a\"b"]'));
    expect(config, contains(r'ENCRYPTION_KEY = "k\\\""'));
  });

  AvailableProfile profile(String code) => AvailableProfile(
    code: code,
    displayName: code,
    protocolId: 'p',
    protocolCode: 'vless',
    adBlock: false,
  );

  test('offered on its server only, after VLESS Encryption', () {
    final List<AvailableServer> servers = withDnsTunnelProfile(
      <AvailableServer>[
        AvailableServer(
          code: 'server-1',
          displayName: 'germany',
          publicHost: 'h',
          profiles: <AvailableProfile>[profile('vless-enc'), profile('xhttp')],
        ),
        AvailableServer(
          code: 'other',
          displayName: 'other',
          publicHost: 'h',
          profiles: <AvailableProfile>[profile('vless-enc')],
        ),
      ],
      <DnsTunnelDetails>[_details],
    );

    expect(servers[0].profiles.map((AvailableProfile p) => p.code), <String>[
      'vless-enc',
      'xhttp',
      kDnsTunnelProfileCode,
    ]);
    expect(servers[0].profiles.last.manualOnly, isTrue);
    expect(servers[1].profiles, hasLength(1));
    expect(credentialProfileCode(kDnsTunnelProfileCode), 'vless-enc');
    expect(credentialProfileCode('xhttp'), 'xhttp');
  });

  test('listed last even when it measured fastest', () {
    final List<AvailableProfile> ordered = orderedProfiles(
      <AvailableProfile>[profile(kDnsTunnelProfileCode), profile('xhttp')],
      <String, ProtocolDelay>{
        kDnsTunnelProfileCode: const ProtocolDelay.measured(10),
        'xhttp': const ProtocolDelay.measured(500),
      },
      pinging: false,
    );
    expect(ordered.last.code, kDnsTunnelProfileCode);
  });

  test('the config dials the tunnel port and carries the engine config', () {
    final String wrapped = withDnsTunnelConfig(
      jsonEncode(<String, Object>{
        'outbounds': <Object>[
          <String, Object>{
            'settings': <String, Object>{'address': '192.0.2.10', 'port': 8453},
          },
        ],
      }),
      _details,
      port: 40000,
      resolvers: '1.2.3.4\n',
    );
    final Map<String, dynamic> config =
        jsonDecode(wrapped) as Map<String, dynamic>;
    final Map<String, dynamic> next =
        // ignore: avoid_dynamic_calls
        config['outbounds'][0]['settings'] as Map<String, dynamic>;
    expect(next['address'], '127.0.0.1');
    expect(next['port'], 40000);
    final Map<String, dynamic> tunnel =
        config['nebulaDnsTunnel'] as Map<String, dynamic>;
    expect(tunnel['port'], 40000);
    expect(tunnel['config'], contains('LISTEN_PORT = 40000'));
  });

  test('the IPv4 resolvers, each once, ports and IPv6 left out', () {
    expect(
      dnsTunnelResolverIpv4s(
        '1.1.1.1:53\n2.144.2.44\n[2001:db8::1]:53\n1.1.1.1:5353 none\n# x',
      ),
      <String>['1.1.1.1', '2.144.2.44'],
    );
    final String many = <String>[
      for (int i = 0; i < 100; i++) '10.0.${i ~/ 250}.${i % 250 + 1}',
    ].join('\n');
    expect(dnsTunnelResolverIpv4s(many), hasLength(64));
  });

  test('a desktop full tunnel keeps only resolvers it can route around', () {
    expect(
      dnsTunnelRoutableResolvers(
        '1.1.1.1:53\n[2001:db8::1]:53\n2001:db8::2\n2.144.2.44\nbogus',
      ),
      '1.1.1.1:53\n2.144.2.44',
    );
    // Only as many as get a route: the rest would loop into the tunnel.
    final String many = <String>[for (int i = 1; i <= 100; i++) '10.0.0.$i:53']
        .join('\n');
    expect(dnsTunnelRoutableResolvers(many).split('\n'), hasLength(64));
  });

  test('each engine its own profile, only where the build carries it', () {
    const DnsTunnelDetails storm = DnsTunnelDetails(
      domains: <String>['s.example.test'],
      key: '0123456789abcdef0123456789abcdef',
      encryptionMethod: 5,
      serverCode: 'server-1',
      engine: 'stormdns',
    );
    const DnsTunnelDetails soar = DnsTunnelDetails(
      domains: <String>['r.example.test'],
      key: 'cHVibGljLWtleS1mb3ItdGVzdGluZy0wMDAwMDAwMDA=',
      encryptionMethod: 0,
      serverCode: 'server-1',
      engine: 'soar',
    );
    List<String> codes(Set<String> engines) => withDnsTunnelProfile(
      <AvailableServer>[
        AvailableServer(
          code: 'server-1',
          displayName: 'germany',
          publicHost: 'h',
          profiles: <AvailableProfile>[profile('vless-enc')],
        ),
      ],
      <DnsTunnelDetails>[soar, _details, storm],
      engines: engines,
    ).single.profiles.map((AvailableProfile p) => p.code).toList();

    expect(codes(kDnsTunnelProfileByEngine.keys.toSet()), <String>[
      'vless-enc',
      kDnsTunnelProfileCode,
      'vless-enc-dns-storm',
      'vless-enc-dns-soar',
    ]);
    expect(codes(<String>{'cottendns'}), <String>[
      'vless-enc',
      kDnsTunnelProfileCode,
    ]);
    for (final String code in kDnsTunnelProfileByEngine.values) {
      expect(isDnsTunnelProfile(code), isTrue);
      expect(credentialProfileCode(code), 'vless-enc');
    }
    expect(isDnsTunnelProfile('vless-enc'), isFalse);
    expect(dnsTunnelEngineOf('vless-enc-dns-soar'), 'soar');

    final Map<String, Object> stormLaunch = dnsTunnelLaunch(storm, 41000);
    expect(stormLaunch['binary'], 'libstormdns_client.so');
    expect(stormLaunch['args'], <String>[
      '-config',
      '{config}',
      '-resolvers',
      '{resolvers}',
    ]);
    expect(stormLaunch['config'], contains('LISTEN_PORT = 41000'));
    expect(stormLaunch['config'], contains('DOMAINS = ["s.example.test"]'));
    expect(stormLaunch['config'], contains('LOG_TO_FILE = false'));
    // Otherwise it prompts, and every connect waits 10 seconds for nobody.
    expect(stormLaunch['config'], contains('STARTUP_MODE = "resolvers"'));

    final Map<String, Object> soarLaunch = dnsTunnelLaunch(soar, 41001);
    expect(soarLaunch['binary'], 'libnebula_soar.so');
    expect(
      soarLaunch['args'],
      containsAllInOrder(<String>[
        '-zone',
        'r.example.test',
        '-pubkey',
        soar.key,
        '-listen',
        '127.0.0.1:41001',
      ]),
    );
  });

  test('desktop launch fills the placeholders the way Android does', () {
    final Map<String, Object> soar = dnsTunnelLaunch(
      const DnsTunnelDetails(
        domains: <String>['r.example.test'],
        key: 'pub',
        encryptionMethod: 0,
        serverCode: 's',
        engine: 'soar',
      ),
      41001,
    );
    expect(
      dnsTunnelLaunchArgs(soar, config: 'c.toml', resolvers: 'r.txt'),
      containsAllInOrder(<String>['-resolvers', 'r.txt', '-listen']),
    );
    expect(
      dnsTunnelLaunchArgs(
        dnsTunnelLaunch(_details, 41001),
        config: 'c.toml',
        resolvers: 'r.txt',
      ),
      <String>['-config', 'c.toml', '-resolvers', 'r.txt'],
    );
  });

  test('desktop offers only the engines it carries', () {
    if (Platform.isAndroid) {
      return;
    }
    final Directory folder = Directory.systemTemp.createTempSync('runtime-');
    addTearDown(() => folder.deleteSync(recursive: true));
    expect(supportedDnsTunnelEngines(runtimeDirectory: folder.path), <String>{
      'cottendns',
    });
    File(
      '${folder.path}${Platform.pathSeparator}${dnsTunnelDesktopBinary('soar')}',
    ).writeAsStringSync('');
    expect(supportedDnsTunnelEngines(runtimeDirectory: folder.path), <String>{
      'cottendns',
      'soar',
    });
  });
}
