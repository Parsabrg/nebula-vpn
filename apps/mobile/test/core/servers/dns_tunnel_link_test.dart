import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/free/free_mode.dart';
import 'package:nebula_mobile/core/network/dns_tunnel_engine.dart';
import 'package:nebula_mobile/core/network/dns_tunnel_sync.dart';
import 'package:nebula_mobile/core/servers/profile_link.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/storage/advanced_settings_store.dart';
import 'package:nebula_mobile/core/xray/local_proxy.dart';
import 'package:nebula_mobile/core/xray/windows_tunnel_config.dart';
import 'package:nebula_mobile/core/xray/xray_config.dart';

String link(
  String scheme, {
  String domain = 't.example.org',
  Object? key = 'abc123',
  Object? method = 5,
  Object? resolvers,
  String schema = 'whitedns.profile',
  Map<String, Object?> more = const <String, Object?>{},
}) {
  final String body = jsonEncode(<String, Object?>{
    'schema': schema,
    'version': 1,
    'profile': <String, Object?>{
      'name': 'Mine · چ',
      'server': <String, Object?>{
        'domain': domain,
        'encryption_key': key,
        'encryption_method': method,
        ...more,
      },
      'resolvers': ?resolvers,
    },
  });
  return '$scheme://${base64Url.encode(utf8.encode(body)).replaceAll('=', '')}';
}

void main() {
  test('reads each kind of link, with the engine that speaks it', () {
    for (final (String scheme, String engine) in <(String, String)>[
      ('cottendns', 'cottendns'),
      ('stormdns', 'stormdns'),
      ('masterdns', 'stormdns'),
    ]) {
      final ImportedProfile profile = parseLink(
        link(
          scheme,
          resolvers: <Object>['192.0.2.1', '192.0.2.2:5353', 'x', 7],
        ),
      )!;
      expect(profile.name, 'Mine · چ');
      final Map<String, dynamic> own =
          jsonDecode(profile.client.dnsTunnel!) as Map<String, dynamic>;
      expect(own['resolvers'], <String>['192.0.2.1', '192.0.2.2:5353']);
      final DnsTunnelDetails details = DnsTunnelDetails.fromJson(own)!;
      expect(details.engine, engine);
      expect(details.domains, <String>['t.example.org']);
      expect(details.key, 'abc123');
      expect(details.encryptionMethod, 5);
    }
  });

  test(
    'a soar link: its public key, and an account the engine is told apart',
    () {
      String soar(Object? key) => link(
        'soar',
        key: null,
        method: null,
        more: <String, Object?>{'public_key': key},
      );
      final String key = base64.encode(List<int>.filled(32, 7));
      final DnsTunnelDetails details = DnsTunnelDetails.fromJson(
        jsonDecode(parseLink(soar(key))!.client.dnsTunnel!)
            as Map<String, dynamic>,
      )!;
      expect(details.engine, 'soar');
      expect(details.key, key);
      for (final Object? bad in <Object?>[
        null,
        '',
        'abc123',
        '-$key',
        key.substring(4),
      ]) {
        expect(parseLink(soar(bad)), isNull, reason: '$bad');
      }

      final Map<String, Object> launch = dnsTunnelLaunch(
        details,
        4001,
        socks: const LocalProxy(port: 4001, username: 'eu', password: 'ep'),
      );
      expect(launch['args'], contains('-socks'));
      expect('${launch['args']}${launch['config']}', isNot(contains('ep:')));
      expect(launch['environment'], <String, String>{'NEBULA_SOCKS': 'eu:ep'});
      expect(
        dnsTunnelEnvironment(
          jsonDecode(jsonEncode(launch)) as Map<String, dynamic>,
        ),
        <String, String>{'NEBULA_SOCKS': 'eu:ep'},
      );
      // A Nebula server's own Soar tunnel is no proxy.
      expect(dnsTunnelLaunch(details, 4001)['environment'], isNull);
      expect(dnsTunnelLaunch(details, 4001)['args'], isNot(contains('-socks')));
    },
  );

  test('refuses what an engine config could not hold', () {
    expect(parseLink(link('stormdns', key: 'a\nLOG_LEVEL = "X"')), isNull);
    expect(parseLink(link('stormdns', key: '')), isNull);
    expect(parseLink(link('stormdns', domain: 'a"]\nX = ["b.org')), isNull);
    expect(parseLink(link('stormdns', domain: 'nodots')), isNull);
    expect(parseLink(link('stormdns', method: 9)), isNull);
    expect(parseLink(link('stormdns', method: '5')), isNull);
    expect(parseLink(link('stormdns', schema: 'other')), isNull);
    expect(parseLink('stormdns://'), isNull);
    expect(parseLink('stormdns://!!!'), isNull);
    expect(parseLink('soar://e30'), isNull);
  });

  group('as a connection', () {
    const LocalProxy proxy = LocalProxy(port: 1, username: 'u', password: 'p');
    const LocalProxy engine = LocalProxy(
      port: 4001,
      username: 'eu',
      password: 'ep',
    );
    final XrayClientResult client = parseLink(link('masterdns'))!.client;

    Map<String, dynamic> rendered({
      bool android = false,
      AdvancedSettings settings = AdvancedSettings.defaults,
    }) => jsonDecode(
      withDnsTunnelConfig(
        renderXrayClientConfigJson(
          client,
          settings: settings,
          localProxy: proxy,
        ),
        DnsTunnelDetails.fromJson(jsonDecode(client.dnsTunnel!))!,
        port: engine.port,
        resolvers: '192.0.2.1\n',
        socks: engine,
        android: android,
      ),
    ) as Map<String, dynamic>;

    test('goes into the engine\'s SOCKS port, with its account', () {
      final Map<String, dynamic> config = rendered(
        settings: AdvancedSettings.defaults.copyWith(muxEnabled: true),
      );
      expect((config['outbounds'] as List<dynamic>).first, <String, dynamic>{
        'tag': 'proxy',
        'protocol': 'socks',
        'settings': <String, dynamic>{
          'address': '127.0.0.1',
          'port': 4001,
          'user': 'eu',
          'pass': 'ep',
        },
      });
      final String toml =
          (config['nebulaDnsTunnel'] as Map<String, dynamic>)['config']
              as String;
      expect(toml, contains('PROTOCOL_TYPE = "SOCKS5"'));
      expect(toml, contains('SOCKS5_AUTH = true'));
      expect(toml, contains('SOCKS5_USER = "eu"'));
      expect(toml, contains('SOCKS5_PASS = "ep"'));
      expect(toml, isNot(contains('"TCP"')));
    });

    test('drops UDP, after the rule that answers DNS', () {
      final List<dynamic> rules =
          (rendered()['routing'] as Map<String, dynamic>)['rules']
              as List<dynamic>;
      final int dns = rules.indexWhere(
        (dynamic r) => (r as Map<String, dynamic>)['outboundTag'] == 'dns-out',
      );
      final int udp = rules.indexWhere(
        (dynamic r) => (r as Map<String, dynamic>)['outboundTag'] == 'no-udp',
      );
      expect(dns, greaterThanOrEqualTo(0));
      expect(udp, greaterThan(dns));
      expect((rules[udp] as Map<String, dynamic>)['network'], 'udp');
    });

    test('asks names over TCP, and Android still finds its resolver', () {
      final List<dynamic> servers =
          (rendered(android: true)['dns'] as Map<String, dynamic>)['servers']
              as List<dynamic>;
      expect(servers.first, startsWith('tcp://'));
      final Map<String, dynamic> plain = servers[1] as Map<String, dynamic>;
      expect('tcp://${plain['address']}', servers.first);
      expect(plain['skipFallback'], isTrue);
      expect(plain.containsKey('expectIPs'), isFalse);
      // The desktops ask over TCP already, and take plain addresses only.
      expect(windowsTunnelDnsServers(rendered()), isNotEmpty);
    });

    test('is a DNS tunnel that nothing chooses by itself', () async {
      final List<FreeProfile> profiles = freeProfilesFrom(
        added: <String>[link('masterdns')],
      );
      expect(isDnsTunnelProfile(profiles.single.code), isTrue);
      expect(isOwnDnsTunnel(profiles.single.code), isTrue);
      expect(isOwnLinkCode(profiles.single.code), isTrue);
      final List<AvailableServer> servers = await LocalServerRepository(
        store: InMemoryFreeLinkStore(<String>[link('masterdns')]),
        importedName: () => 'Imported',
      ).listAvailableServers();
      expect(servers.single.profiles.single.manualOnly, isTrue);
    });
  });
}
