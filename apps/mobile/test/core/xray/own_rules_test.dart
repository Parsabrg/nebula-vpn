import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/routing/rule_services.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/storage/advanced_settings_store.dart';
import 'package:nebula_mobile/core/xray/local_proxy.dart';
import 'package:nebula_mobile/core/xray/windows_tunnel_config.dart';
import 'package:nebula_mobile/core/xray/xray_config.dart';

Map<String, dynamic> _render(
  List<String> rules, {
  String transport = 'xhttp',
  RoutingMode mode = RoutingMode.everything,
}) => jsonDecode(
  renderXrayClientConfigJson(
    XrayClientResult(
      clientId: 'c',
      uuid: '6f1c2a7e-3b9d-4c55-9a0e-2d1f00e2e2e2',
      serverAddress: 'vpn.example.org',
      port: 443,
      sni: 'vpn.example.org',
      transport: transport,
      transportSecurity: 'tls',
      adBlock: false,
      path: '/x',
      clientDns: const <String>['10.0.0.1'],
    ),
    localProxy: const LocalProxy(port: 10902, username: 'u', password: 'p'),
    apiHosts: const <String>['api.example.org'],
    settings: AdvancedSettings.defaults.copyWith(
      bypassDomains: rules,
      routingMode: mode,
    ),
  ),
) as Map<String, dynamic>;

List<Map<String, dynamic>> _rules(Map<String, dynamic> config) =>
    ((config['routing'] as Map<String, dynamic>)['rules'] as List<dynamic>)
        .cast<Map<String, dynamic>>();

Set<Object?> _tags(Map<String, dynamic> config) => <Object?>{
  for (final dynamic o in config['outbounds'] as List<dynamic>)
    (o as Map<String, dynamic>)['tag'],
};

const List<String> _every = <String>[
  'block:ads.shop.example',
  'vpn:shop.example',
  'example.com',
  '203.0.113.0/24',
  'block:2001:db8::/32',
  'port:6881-6889',
  'block:port:25',
  'block:bittorrent',
  'block:quic',
  'service:telegram',
  'block:service:youtube',
  'block:.org',
];

void main() {
  test('reads a website, an address and a port, and refuses the rest', () {
    expect(normalizeRuleTarget('https://www.Shop.example/x'), 'shop.example');
    expect(normalizeRuleTarget('203.0.113.7'), '203.0.113.7');
    expect(normalizeRuleTarget(' 25 '), 'port:25');
    expect(normalizeRuleTarget('6881 - 6889'), 'port:6881-6889');
    expect(normalizeRuleTarget(' .ORG '), '.org');
    expect(normalizeRuleTarget('*.org'), '.org');
    expect(normalizeRuleTarget('.xn--p1ai'), '.xn--p1ai');
    expect(
      jsonEncode(_rules(_render(<String>['block:.org']))),
      contains('"domain:org"'),
    );
    for (final String bad in <String>[
      '.',
      '.o',
      '.a b',
      '.25',
      '0',
      '70000',
      '90-80',
      '1-',
      'word',
    ]) {
      expect(normalizeRuleTarget(bad), isNull, reason: bad);
    }
  });

  test('a service is matched by name, and by address where it has some', () {
    expect(normalizeRuleTarget('service:telegram'), 'service:telegram');
    expect(normalizeRuleTarget('service:nothing'), isNull);
    final List<Map<String, dynamic>> rules = _rules(
      _render(<String>['block:service:telegram', 'service:youtube']),
    );
    final List<Map<String, dynamic>> telegram = <Map<String, dynamic>>[
      for (final Map<String, dynamic> r in rules)
        if (r['outboundTag'] == 'blocked') r,
    ];
    expect(telegram, hasLength(2));
    // Never both in one rule: Xray would then ask for both at once.
    expect(telegram[0]['domain'], contains('domain:t.me'));
    expect(telegram[0].containsKey('ip'), isFalse);
    expect(telegram[1]['ip'], contains('149.154.160.0/20'));
    expect(telegram[1].containsKey('domain'), isFalse);
    expect(
      rules.where(
        (Map<String, dynamic> r) =>
            r['outboundTag'] == 'direct' &&
            '${r['domain']}'.contains('domain:youtube.com'),
      ),
      hasLength(1),
    );
  });

  test('no service claims an address of another', () {
    final List<String> all = <String>[
      for (final RuleService s in ruleServices.values) ...s.domains,
    ];
    expect(all.toSet(), hasLength(all.length));
    for (final String d in all) {
      expect(normalizeBypassDomain(d), d);
    }
    for (final RuleService s in ruleServices.values) {
      for (final String a in s.addresses) {
        expect(normalizeBypassAddress(a), a);
      }
    }
  });

  test('an entry from before rules still skips the VPN', () {
    final TrafficRule rule = TrafficRule.parse('bank.example')!;
    expect(rule.action, RuleAction.direct);
    expect(rule.entry, 'bank.example');
    for (final String entry in _every) {
      expect(TrafficRule.parse(entry)!.entry, entry);
    }
  });

  test('one rule each, in the order of the list', () {
    final List<Map<String, dynamic>> own = _rules(_render(_every))
        .where(
          (Map<String, dynamic> r) =>
              r['port'] != '53' &&
              r['port'] != '853' &&
              !jsonEncode(r).contains('by-name') &&
              !jsonEncode(r).contains('full:'),
        )
        .toList();
    expect(own.map((Map<String, dynamic> r) => r['outboundTag']), <String>[
      'blocked',
      'proxy',
      'direct',
      'direct',
      'blocked',
      'direct',
      'blocked',
      'blocked',
      'blocked',
      // One service known by name and by address, one by name.
      'direct',
      'direct',
      'blocked',
      'blocked',
    ]);
    expect(own.last['domain'], <String>['domain:org']);
    expect(own.first['domain'], <String>['domain:ads.shop.example']);
    expect(own[4]['ip'], <String>['2001:db8::/32']);
    expect(own[6]['port'], '25');
    expect(own[7]['protocol'], <String>['bittorrent']);
    expect(own[8], containsPair('network', 'udp'));
    expect(own[8], containsPair('port', '443'));
  });

  for (final String transport in <String>['xhttp', 'hysteria']) {
    test('a list that only blocks still works over $transport', () {
      final Map<String, dynamic> config = _render(<String>[
        'block:example.com',
      ], transport: transport);
      expect(_tags(config), contains('blocked'));
      expect(_tags(config), isNot(contains('direct')));
      expect(
        (((config['inbounds'] as List<dynamic>).first
                as Map<String, dynamic>)['sniffing']
            as Map<String, dynamic>)['enabled'],
        isTrue,
      );
    });
  }

  test("the API, the app's own check and name lookups stay in the VPN", () {
    final List<Map<String, dynamic>> rules = _rules(
      _render(<String>['port:1-65535', 'block:gstatic.com']),
    );
    final int own = rules.indexWhere(
      (Map<String, dynamic> r) => r['port'] == '1-65535',
    );
    final List<Map<String, dynamic>> before = rules.sublist(0, own);
    expect(
      before.any(
        (Map<String, dynamic> r) =>
            r['outboundTag'] == 'proxy' &&
            jsonEncode(r['domain']) ==
                jsonEncode(<String>[
                  'full:api.example.org',
                  'full:$trafficCheckHost',
                ]),
      ),
      isTrue,
    );
    expect(before.any((Map<String, dynamic> r) => r['port'] == '53'), isTrue);
  });

  test('a site that leaves directly gets no IPv6 address', () {
    Object? strategy(List<String> rules) =>
        (_render(rules)['dns'] as Map<String, dynamic>)['queryStrategy'];
    expect(strategy(<String>['example.com']), 'UseIPv4');
    expect(strategy(<String>['block:example.com']), isNull);
  });

  test('a "use the VPN" rule comes before sanctions-only sends it out', () {
    final List<Object?> tags = _rules(
      _render(<String>['vpn:example.com'], mode: RoutingMode.sanctionedOnly),
    ).map((Map<String, dynamic> r) => r['outboundTag']).toList();
    expect(tags.last, 'direct');
    expect(tags.indexOf('proxy'), lessThan(tags.indexOf('direct')));
  });

  test('with rules on, IPv6 connections still go to the server by name', () {
    // Reading names for the rules keeps the address, and a server without
    // IPv6 cannot reach one: the step that names it has to stay.
    final Map<String, dynamic> config = _render(<String>[
      'vpn:shop.example',
      'example.com',
      'vpn:203.0.113.0/24',
    ]);
    expect(_tags(config), contains('by-name'));
    final List<Map<String, dynamic>> rules = _rules(config);
    // Coming back from it, straight to the server: never round again.
    expect(rules.first['inboundTag'], <String>['by-name']);
    expect(rules.first['outboundTag'], 'proxy');
    int at(String tag, String target) => rules.indexWhere(
      (Map<String, dynamic> r) =>
          r['outboundTag'] == tag && jsonEncode(r).contains(target),
    );
    expect(at('by-name', 'shop.example'), at('proxy', 'shop.example') - 1);
    expect(at('by-name', '203.0.113.0'), -1);
    // A site that skips the VPN is decided before the rest is named.
    expect(at('direct', 'example.com'), lessThan(rules.length - 1));
    expect(rules.last['outboundTag'], 'by-name');
    expect(rules.last['ip'], <String>['::/0']);
  });

  test('any rules are only rules to a running Windows session', () {
    final Map<String, dynamic> running = windowsXrayTunConfig(
      _render(const <String>[]),
    );
    for (final Map<String, dynamic> next in <Map<String, dynamic>>[
      _render(_every),
      _render(const <String>['example.com'], mode: RoutingMode.sanctionedOnly),
    ]) {
      final Map<String, dynamic> config = windowsXrayTunConfig(next);
      expect(windowsOnlyRulesDiffer(running, config), isTrue);
      expect(windowsOnlyRulesDiffer(config, running), isTrue);
    }
    // Hysteria2's client and Cloudflare WARP's go on as they are.
    for (final String transport in <String>['hysteria', 'warp']) {
      final Map<String, dynamic> one = _render(
        const <String>[],
        transport: transport,
      );
      final Map<String, dynamic> other = _render(_every, transport: transport);
      expect(besideXray(one), contains('127.0.0.1'), reason: transport);
      expect(besideXray(other), besideXray(one), reason: transport);
      for (final Map<String, dynamic> config in <Map<String, dynamic>>[
        one,
        other,
      ]) {
        kBesideXray.forEach(config.remove);
      }
      expect(
        windowsOnlyRulesDiffer(
          windowsXrayTunConfig(one),
          windowsXrayTunConfig(other),
        ),
        isTrue,
        reason: transport,
      );
    }
    // Another way to the server is not.
    expect(
      windowsOnlyRulesDiffer(
        running,
        windowsXrayTunConfig(_render(const <String>[], transport: 'grpc')),
      ),
      isFalse,
    );
  });

  // Set NEBULA_XRAY to an Xray binary: a rule it cannot read stops the whole
  // connection, which no look at the JSON shows.
  final String? xray = Platform.environment['NEBULA_XRAY'];
  test('Xray takes every kind of rule', () async {
    final Directory dir = Directory.systemTemp.createTempSync('nebula-rules');
    addTearDown(() => dir.deleteSync(recursive: true));
    for (final Map<String, dynamic> config in <Map<String, dynamic>>[
      _render(_every),
      _render(_every, transport: 'hysteria'),
      windowsXrayTunConfig(_render(_every)),
    ]) {
      final File file = File('${dir.path}/c.json')
        ..writeAsStringSync(
          jsonEncode(<String, dynamic>{
            for (final MapEntry<String, dynamic> e in config.entries)
              if (!e.key.startsWith('nebula')) e.key: e.value,
          }),
        );
      final ProcessResult run = await Process.run(xray!, <String>[
        'run',
        '-test',
        '-c',
        file.path,
      ]);
      expect(run.exitCode, 0, reason: '${run.stdout}${run.stderr}');
    }
  }, skip: xray == null ? 'NEBULA_XRAY is not set' : false);
}
