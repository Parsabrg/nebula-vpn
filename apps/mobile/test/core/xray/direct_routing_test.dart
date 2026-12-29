import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/network/own_resolver.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/storage/advanced_settings_store.dart';
import 'package:nebula_mobile/core/xray/linux_tunnel_config.dart';
import 'package:nebula_mobile/core/xray/local_proxy.dart';
import 'package:nebula_mobile/core/xray/windows_tunnel_config.dart';
import 'package:nebula_mobile/core/xray/xray_config.dart';

const LocalProxy _proxy = LocalProxy(port: 10902, username: 'u', password: 'p');

XrayClientResult _client({String transport = 'xhttp'}) => XrayClientResult(
  clientId: 'c',
  uuid: '6f1c2a7e-3b9d-4c55-9a0e-2d1f00e2e2e2',
  serverAddress: 'vpn.example.org',
  port: 443,
  sni: 'vpn.example.org',
  transport: transport,
  transportSecurity: 'tls',
  adBlock: true,
  path: '/x',
);

Map<String, dynamic> _render(
  AdvancedSettings settings, {
  String transport = 'xhttp',
}) => jsonDecode(
  renderXrayClientConfigJson(
    _client(transport: transport),
    localProxy: _proxy,
    settings: settings,
  ),
) as Map<String, dynamic>;

/// Without the step that names IPv6 connections and the rule for the app's own
/// connection check (own_rules_test.dart), and the refusal of DNS over TLS
/// (block_ads_switch_test.dart).
List<Map<String, dynamic>> _rules(Map<String, dynamic> config) =>
    ((config['routing'] as Map<String, dynamic>)['rules'] as List<dynamic>)
        .cast<Map<String, dynamic>>()
        .where(
          (Map<String, dynamic> r) =>
              r['port'] != '853' &&
              !jsonEncode(r).contains('by-name') &&
              '${r['domain']}' != '[full:$trafficCheckHost]',
        )
        .toList();

Iterable<Object?> _tags(Map<String, dynamic> config) =>
    (config['outbounds'] as List<dynamic>).cast<Map<String, dynamic>>().map(
      (Map<String, dynamic> o) => o['tag'],
    );

bool? _sniffingEnabled(Map<String, dynamic> config) =>
    ((config['inbounds'] as List<dynamic>).first
            as Map<String, dynamic>)['sniffing']
        is Map<String, dynamic>
    ? (((config['inbounds'] as List<dynamic>).first
                  as Map<String, dynamic>)['sniffing']
              as Map<String, dynamic>)['enabled']
          as bool?
    : null;

void main() {
  group('a website as a bypass rule names it', () {
    test('keeps the host, lower-case, without www, scheme or path', () {
      expect(normalizeBypassDomain('Bank.Example'), 'bank.example');
      expect(
        normalizeBypassDomain('https://www.Bank.example:8443/login?x=1'),
        'bank.example',
      );
      expect(normalizeBypassDomain('*.shop.example.'), 'shop.example');
      expect(
        normalizeBypassDomain('  mail.service.co.uk '),
        'mail.service.co.uk',
      );
    });

    test('refuses what is not a host name', () {
      for (final String bad in <String>[
        '',
        'localhost',
        'not a site',
        '1.2.3.4',
        'bad_name.example',
        '-x.example',
      ]) {
        expect(normalizeBypassDomain(bad), isNull, reason: bad);
      }
    });
  });

  test('by default nothing leaves directly', () {
    final Map<String, dynamic> config = _render(AdvancedSettings.defaults);
    expect(_tags(config), isNot(contains('direct')));
  });

  test('Shadowsocks asks DNS over TCP, on every platform', () {
    const XrayClientResult client = XrayClientResult(
      clientId: 'c',
      uuid: '',
      serverAddress: 'vpn.example.org',
      port: 8388,
      sni: '',
      transport: 'raw',
      transportSecurity: 'none',
      adBlock: false,
      protocol: 'shadowsocks',
      method: 'aes-128-gcm',
      password: 'p',
      clientDns: <String>['10.77.0.1'],
    );
    final Map<String, dynamic> config = jsonDecode(
      renderXrayClientConfigJson(
        client,
        localProxy: _proxy,
        settings: AdvancedSettings.defaults,
      ),
    ) as Map<String, dynamic>;
    // TCP first. The plain address stays: Android gives it to the device,
    // which would ask the network's own resolver without one.
    expect((config['dns'] as Map<String, dynamic>)['servers'], <Object>[
      <String, dynamic>{'address': 'tcp://10.77.0.1'},
      '10.77.0.1',
    ]);
    expect(_rules(config).first['outboundTag'], 'dns-out');
    // The desktop tunnels take only the address, and ask it over TCP anyway.
    expect(windowsTunnelDnsServers(config), <String>['10.77.0.1']);
    expect(
      (windowsXrayTunConfig(config)['dns'] as Map<String, dynamic>)['servers'],
      <String>['tcp://10.77.0.1'],
    );
  });

  test('Iranian sites: .ir, category-ir and geoip:ir go direct', () {
    final Map<String, dynamic> config = _render(
      AdvancedSettings.defaults.copyWith(iranDirect: true),
    );
    final Map<String, dynamic> routing =
        config['routing'] as Map<String, dynamic>;
    // No lookup of every new name before routing it: it slowed every new
    // site down on a slow route.
    expect(routing.containsKey('domainStrategy'), isFalse);
    final List<Map<String, dynamic>> rules = _rules(config);
    // The DNS hand-off first (see the test below), then the ad block.
    expect(rules[0]['outboundTag'], 'dns-out');
    expect(rules[1]['ip'], <String>[ownResolver, ...iranFallbackResolvers]);
    expect(rules[2]['outboundTag'], 'ad-block');
    expect(rules[3], <String, dynamic>{
      'type': 'field',
      'outboundTag': 'direct',
      'domain': <String>['domain:ir', 'geosite:category-ir'],
    });
    expect(rules[4], <String, dynamic>{
      'type': 'field',
      'outboundTag': 'direct',
      'ip': <String>['geoip:ir'],
    });
    expect(_tags(config), contains('direct'));
    expect(_sniffingEnabled(config), isTrue);
  });

  group('a name that exists only in Iran', () {
    // www.varzesh3.com is NXDOMAIN abroad: through the tunnel it never
    // resolved, so "Iranian sites skip the VPN" could not send it direct.
    final Map<String, dynamic> config = _render(
      AdvancedSettings.defaults.copyWith(iranDirect: true),
    );

    test('is asked of an Iranian resolver after the usual one', () {
      final List<dynamic> servers =
          (config['dns'] as Map<String, dynamic>)['servers'] as List<dynamic>;
      expect(servers.first, isA<String>());
      expect(
        servers.whereType<Map<String, dynamic>>().map((m) => m['address']),
        <String>[ownResolver, ...iranFallbackResolvers],
      );
      expect(iranDnsFallbacks(config), hasLength(3));
      for (final Map<String, dynamic> f in iranDnsFallbacks(config)) {
        // Iranian answers only, and no AAAA questions over the open network.
        expect(f['expectIPs'], <String>['geoip:ir']);
        expect(f['queryStrategy'], 'UseIPv4');
      }
      // Off: no fallback, and nothing asked of those resolvers directly.
      final Map<String, dynamic> off = _render(AdvancedSettings.defaults);
      expect(iranDnsFallbacks(off), isEmpty);
      expect(
        _rules(off).map((Map<String, dynamic> r) => r['ip']),
        isNot(contains(iranFallbackResolvers)),
      );
    });

    test('only a listed name is asked of the network\'s own resolver', () {
      final Map<String, dynamic> own = iranDnsFallbacks(config)
          .singleWhere((Map<String, dynamic> f) => f['address'] == ownResolver);
      expect(own['domains'], <String>['domain:ir', 'geosite:category-ir']);
      // Without it every foreign name would go there too, in the clear.
      expect(own['skipFallback'], isTrue);
      expect(own['timeoutMs'], 1000);
    });

    test('the network\'s own resolver takes its place at the start', () async {
      final String json = jsonEncode(config);
      final String used = await withOwnResolver(
        json,
        find: () async => '192.168.7.1',
      );
      expect(used, isNot(contains(ownResolver)));
      expect('192.168.7.1'.allMatches(used), hasLength(2));
      expect(
        await withOwnResolver(json, find: () async => null),
        isNot(contains(ownResolver)),
      );
      // Not looked for where nothing asks for it.
      expect(await withOwnResolver('{}', find: () => fail('asked')), '{}');
    });

    test('Windows names the resolver of its network', () async {
      final String used = await withOwnResolver('"$ownResolver"');
      expect(InternetAddress.tryParse(used.replaceAll('"', '')), isNotNull);
      // Not one of those asked where the network names none.
      expect(iranFallbackResolvers, isNot(contains(used.replaceAll('"', ''))));
    }, skip: Platform.isWindows ? false : 'Windows only');

    test('the first resolver that is not this computer', () {
      expect(
        firstResolver(
          '# nameserver 9.9.9.9\nnameserver 127.0.0.53\n'
          'nameserver fe80::1\r\nnameserver 10.0.0.1\r\n',
        ),
        '10.0.0.1',
      );
      expect(firstResolver('nameserver 127.0.0.53\n'), isNull);
    });

    test('Android: the device\'s lookups go to Xray, Iranian ones direct', () {
      final List<Map<String, dynamic>> rules = _rules(config);
      expect(rules[0], <String, dynamic>{
        'type': 'field',
        'inboundTag': <String>['socks-in'],
        'port': '53',
        'outboundTag': 'dns-out',
      });
      expect(rules[1]['outboundTag'], 'direct');
      expect(_tags(config), contains('dns-out'));
    });

    test('Windows and Linux: the fallback leaves directly, not by proxy', () {
      // Not the tunnel's own resolvers: those the system asks.
      expect(
        windowsTunnelDnsServers(config),
        isNot(
          anyElement(isIn(<String>[ownResolver, ...iranFallbackResolvers])),
        ),
      );
      for (final Map<String, dynamic> tun in <Map<String, dynamic>>[
        windowsXrayTunConfig(config),
        linuxXrayTunConfig(config, windowsTunnelDnsServers(config)),
      ]) {
        final List<dynamic> servers =
            (tun['dns'] as Map<String, dynamic>)['servers'] as List<dynamic>;
        expect(servers.whereType<String>(), everyElement(startsWith('tcp://')));
        expect(servers.whereType<Map<String, dynamic>>(), hasLength(3));
        final List<Map<String, dynamic>> rules = _rules(tun);
        final int direct = rules.indexWhere(
          (r) =>
              (r['inboundTag'] as List?)?.contains('nebula-dns') == true &&
              r['outboundTag'] == 'direct',
        );
        final int proxied = rules.indexWhere(
          (r) =>
              (r['inboundTag'] as List?)?.contains('nebula-dns') == true &&
              r['outboundTag'] == 'proxy',
        );
        expect(direct, greaterThanOrEqualTo(0));
        expect(direct, lessThan(proxied));
        expect(rules[direct]['ip'], <String>[
          ownResolver,
          ...iranFallbackResolvers,
        ]);
        expect(_tags(tun).where((Object? t) => t == 'dns-out'), hasLength(1));
      }
    });
  });

  test('websites that skip the VPN go direct, after the ad block', () {
    final List<Map<String, dynamic>> rules = _rules(
      _render(
        AdvancedSettings.defaults.copyWith(
          bypassDomains: <String>['bank.example', 'shop.example'],
        ),
      ),
    );
    expect(rules[0]['outboundTag'], 'dns-out');
    expect(rules[1]['outboundTag'], 'ad-block');
    expect(
      <Object?>[rules[2]['domain'], rules[3]['domain']],
      <Object>[
        <String>['domain:bank.example'],
        <String>['domain:shop.example'],
      ],
    );
    expect(rules[2]['outboundTag'], 'direct');
  });

  test('addresses and ranges skip the VPN by an ip rule beside the names', () {
    // Routing by IP/CIDR as well as by domain.
    final List<Map<String, dynamic>> rules = _rules(
      _render(
        AdvancedSettings.defaults.copyWith(
          bypassDomains: <String>[
            'bank.example',
            '203.0.113.7',
            '198.51.100.0/24',
            '2001:db8::/32',
          ],
        ),
      ),
    );
    expect(rules[2], <String, dynamic>{
      'type': 'field',
      'outboundTag': 'direct',
      'domain': <String>['domain:bank.example'],
    });
    expect(
      rules.sublist(3, 6).map((Map<String, dynamic> r) => r['ip']),
      <Object>[
        <String>['203.0.113.7'],
        <String>['198.51.100.0/24'],
        <String>['2001:db8::/32'],
      ],
    );
  });

  test('an entry is a website or an address or range, nothing else', () {
    expect(normalizeBypassEntry(' 203.0.113.7 '), '203.0.113.7');
    expect(normalizeBypassEntry('198.51.100.0/24'), '198.51.100.0/24');
    expect(normalizeBypassEntry('2001:DB8::/32'), '2001:db8::/32');
    expect(normalizeBypassEntry('https://www.Bank.example/x'), 'bank.example');
    for (final String bad in <String>[
      '0.0.0.0/0',
      '::/0',
      '203.0.113.0/33',
      '203.0.113.0/x',
      '1.2.3.4/8/9',
      'not a site',
    ]) {
      expect(normalizeBypassEntry(bad), isNull, reason: bad);
    }
  });

  test('Hysteria2 routes through Xray in front of its client', () {
    // Its reference client has no routing: sites that skip the VPN and
    // Iranian sites did nothing on Hysteria2.
    final AdvancedSettings settings = AdvancedSettings.defaults.copyWith(
      iranDirect: true,
      bypassDomains: <String>['bank.example'],
    );
    final Map<String, dynamic> config = jsonDecode(
      renderXrayClientConfigJson(
        _client(transport: 'hysteria'),
        localProxy: _proxy,
        settings: settings,
      ),
    ) as Map<String, dynamic>;
    final int front = _proxy.port + 4;
    expect(config['nebulaHysteriaFront'], front);
    expect(
      config['nebulaHysteriaConfig'],
      contains('listen: 127.0.0.1:$front'),
    );
    final Map<String, dynamic> proxy =
        (config['outbounds'] as List<dynamic>).first as Map<String, dynamic>;
    expect(proxy['tag'], 'proxy');
    expect(proxy['protocol'], 'socks');
    expect(jsonEncode(proxy), contains('"port":$front'));
    final List<Map<String, dynamic>> rules = _rules(config);
    expect(jsonEncode(rules), contains('geosite:category-ir'));
    expect(jsonEncode(rules), contains('domain:bank.example'));
    // The tunnel's own inbound stays where tun2socks dials.
    expect(jsonEncode(config['inbounds']), contains('"port":${_proxy.port}'));

    // Nothing to route: Xray stays in front to send a site asked for by IPv6
    // by its name, which a server without IPv6 can still open. IPv4
    // connections are left alone.
    const XrayClientResult plainClient = XrayClientResult(
      clientId: 'c',
      uuid: '6f1c2a7e-3b9d-4c55-9a0e-2d1f00e2e2e2',
      serverAddress: 'vpn.example.org',
      port: 443,
      sni: 'vpn.example.org',
      transport: 'hysteria',
      transportSecurity: 'tls',
      adBlock: false,
    );
    final Map<String, dynamic> named = jsonDecode(
      renderXrayClientConfigJson(plainClient, localProxy: _proxy),
    ) as Map<String, dynamic>;
    expect(named['nebulaHysteriaFront'], front);
    final Map<String, dynamic> inbound =
        (named['inbounds'] as List<dynamic>).single as Map<String, dynamic>;
    expect(inbound['sniffing'], containsPair('routeOnly', false));
    expect(
      inbound['sniffing'],
      containsPair('ipsExcluded', <String>['0.0.0.0/0']),
    );

    // Reading site names turned off: the client alone.
    final Map<String, dynamic> plain = jsonDecode(
      renderXrayClientConfigJson(
        plainClient,
        localProxy: _proxy,
        settings: AdvancedSettings.defaults.copyWith(
          sniffing: SniffingMode.never,
        ),
      ),
    ) as Map<String, dynamic>;
    expect(plain.containsKey('nebulaHysteriaFront'), isFalse);
    expect(
      plain['nebulaHysteriaConfig'],
      contains('listen: 127.0.0.1:${_proxy.port}'),
    );
  });

  group("the app's own API goes through the server", () {
    Map<String, dynamic> render(AdvancedSettings settings) => jsonDecode(
      renderXrayClientConfigJson(
        _client(),
        localProxy: _proxy,
        settings: settings,
        apiHosts: const <String>['cdn.example.org', 'front.example.app'],
      ),
    ) as Map<String, dynamic>;

    test('ahead of every direct rule, in sanctions-only mode', () {
      final List<Map<String, dynamic>> rules = _rules(
        render(
          AdvancedSettings.defaults.copyWith(
            routingMode: RoutingMode.sanctionedOnly,
            bypassDomains: const <String>['example.org'],
          ),
        ),
      );
      expect(rules[0]['outboundTag'], 'dns-out');
      expect(rules[1]['outboundTag'], 'proxy');
      expect(rules[1]['domain'], <String>[
        'full:cdn.example.org',
        'full:front.example.app',
        'full:$trafficCheckHost',
      ]);
    });

    test('no rule when nothing leaves directly', () {
      final List<Map<String, dynamic>> rules = _rules(
        render(AdvancedSettings.defaults),
      );
      expect(
        rules.where((Map<String, dynamic> r) => r['outboundTag'] == 'proxy'),
        isEmpty,
      );
    });
  });
}
