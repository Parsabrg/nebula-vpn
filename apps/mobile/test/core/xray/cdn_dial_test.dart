import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/xray/local_proxy.dart';
import 'package:nebula_mobile/core/xray/xray_config.dart';

const LocalProxy _proxy = LocalProxy(port: 10902, username: 'u', password: 'p');

XrayClientResult _client({
  String transport = 'websocket',
  String host = 'cdn.example.org',
  String? ech = 'cloudflare-ech.com+https://dns.example/dns-query',
  DirectRoute? direct,
}) => XrayClientResult(
  clientId: 'c',
  uuid: '6f1c2a7e-3b9d-4c55-9a0e-2d1f00e2e2e2',
  serverAddress: host,
  port: 443,
  sni: host,
  transport: transport,
  transportSecurity: 'tls',
  adBlock: false,
  path: '/ws',
  echConfigList: ech,
  direct: direct,
);

Map<String, dynamic> _render(XrayClientResult r, CdnDial dial) =>
    jsonDecode(renderXrayClientConfigJson(r, localProxy: _proxy, cdnDial: dial))
        as Map<String, dynamic>;

Map<String, dynamic> _proxyStream(Map<String, dynamic> c) =>
    ((c['outbounds'] as List<dynamic>).first
            as Map<String, dynamic>)['streamSettings']
        as Map<String, dynamic>;

Map<String, dynamic> _tls(Map<String, dynamic> c) =>
    _proxyStream(c)['tlsSettings'] as Map<String, dynamic>;

Map<String, dynamic> _hosts(Map<String, dynamic> c) =>
    ((c['dns'] as Map<String, dynamic>)['hosts'] as Map<String, dynamic>?) ??
    <String, dynamic>{};

void main() {
  test('the dial that worked last is tried first; IPv6 only with IPv6', () {
    expect(cdnDialOrder(hasIpv6: false), <CdnDial>[
      CdnDial.asGiven,
      CdnDial.plain,
      CdnDial.ff,
    ]);
    expect(cdnDialOrder(lastWorked: CdnDial.ff, hasIpv6: true), <CdnDial>[
      CdnDial.ff,
      CdnDial.asGiven,
      CdnDial.plain,
      CdnDial.ipv6,
    ]);
  });

  test('the direct route comes first, and only where there is one', () {
    expect(cdnDialOrder(hasIpv6: false, hasDirect: true).first, CdnDial.direct);
    expect(
      cdnDialOrder(
        lastWorked: CdnDial.asGiven,
        hasIpv6: false,
        hasDirect: true,
      ).take(2),
      <CdnDial>[CdnDial.asGiven, CdnDial.direct],
    );
    // Another CDN: none of the shapes made for Cloudflare's edge.
    expect(
      cdnDialOrder(hasIpv6: true, hasDirect: true, cloudflare: false),
      <CdnDial>[CdnDial.direct, CdnDial.asGiven],
    );
    expect(
      cdnDialOrder(lastWorked: CdnDial.direct, hasIpv6: false),
      isNot(contains(CdnDial.direct)),
    );
  });

  test('with the CDN first, the direct route is the next one tried', () {
    List<CdnDial> order([CdnDial? last]) => cdnDialOrder(
      lastWorked: last,
      hasIpv6: true,
      hasDirect: true,
      directFirst: false,
    );
    expect(order(), <CdnDial>[
      CdnDial.asGiven,
      CdnDial.direct,
      CdnDial.plain,
      CdnDial.ff,
      CdnDial.ipv6,
    ]);
    expect(order(CdnDial.direct).take(2), <CdnDial>[
      CdnDial.direct,
      CdnDial.asGiven,
    ]);
    expect(order(CdnDial.asGiven), order());
  });

  test('a credential kept from before the choice existed is direct first', () {
    final Map<String, Object> kept = <String, Object>{
      'server_address': 'de.example.org',
      'port': 8445,
      'sni': 'de.example.org',
    };
    expect(directRouteFrom(kept)?.first, isTrue);
    expect(
      directRouteFrom(<String, Object>{...kept, 'first': false})?.first,
      isFalse,
    );
  });

  test('a joined server: its CDN route with its own address beside it', () {
    final Map<String, dynamic> sent = <String, dynamic>{
      'server_address': 'nl.example.org',
      'port': 8445,
      'sni': 'nl.example.org',
      'path': '/x',
      'cdn': <String, dynamic>{
        'server_address': 'cdn-nl.example.org',
        'port': 443,
        'sni': 'cdn-nl.example.org',
        'ech_config_list': 'ech',
        'first': false,
      },
    };
    final Map<String, dynamic> read = withCdnRoute(sent);
    expect(read['server_address'], 'cdn-nl.example.org');
    expect(read['ech_config_list'], 'ech');
    expect(read['path'], '/x');
    expect(directRouteFrom(read['direct']), (
      address: 'nl.example.org',
      port: 8445,
      sni: 'nl.example.org',
      first: true,
    ));
    // Without one, or from an older server: as it came.
    expect(withCdnRoute(<String, dynamic>{...sent, 'cdn': null})['port'], 8445);
  });

  test('direct: the server itself, its own name and port, no ECH', () {
    final Map<String, dynamic> c = _render(
      _client(
        transport: 'xhttp',
        direct: (
          address: 'de.example.org',
          port: 8445,
          sni: 'tls.example.org',
          first: true,
        ),
      ),
      CdnDial.direct,
    );
    expect(jsonEncode(c), isNot(contains('cdn.example.org')));
    expect(jsonEncode(c), contains('de.example.org'));
    expect(jsonEncode(c), contains('8445'));
    expect(_tls(c)['serverName'], 'tls.example.org');
    expect(_tls(c).containsKey('echConfigList'), isFalse);
  });

  test('as given keeps ECH and the route as it is', () {
    final Map<String, dynamic> c = _render(_client(), CdnDial.asGiven);
    expect(_tls(c)['echConfigList'], isNotNull);
    expect(_hosts(c), isEmpty);
  });

  test('F&F: no ECH, split hello, unsafe + semi-python, WebSocket ALPN, clean address', () {
    final Map<String, dynamic> c = _render(_client(), CdnDial.ff);
    final Map<String, dynamic> tls = _tls(c);
    expect(tls.containsKey('echConfigList'), isFalse);
    expect(tls['fingerprint'], 'unsafe');
    expect(tls['cipherSuites'], kSemiPythonCipherSuites);
    expect(tls['alpn'], <String>['http/1.1']);
    expect(tls['serverName'], 'cdn.example.org');
    final List<dynamic> tcp =
        (_proxyStream(c)['finalmask'] as Map<String, dynamic>)['tcp']
            as List<dynamic>;
    expect(
      ((tcp.first as Map<String, dynamic>)['settings']
          as Map<String, dynamic>)['lengths'],
      <String>['0', '104', '1'],
    );
    expect(_hosts(c)['cdn.example.org'], kFfCleanIp);
    expect(
      _proxyStream(c)['sockopt'],
      containsPair('domainStrategy', 'UseIPv4'),
    );
  });

  test('plain: Chrome, the transport ALPN, no ECH, no split', () {
    final Map<String, dynamic> c = _render(
      _client(transport: 'xhttp'),
      CdnDial.plain,
    );
    expect(_tls(c)['fingerprint'], 'chrome');
    expect(_tls(c)['alpn'], <String>['h2', 'http/1.1']);
    expect(_tls(c).containsKey('echConfigList'), isFalse);
    expect(_proxyStream(c).containsKey('finalmask'), isFalse);
  });

  test('IPv6: Cloudflare IPv6 edge, dialled as IPv6, gRPC ALPN', () {
    final Map<String, dynamic> c = _render(
      _client(transport: 'grpc'),
      CdnDial.ipv6,
    );
    expect(
      jsonEncode(c['outbounds']),
      contains('"address":"$kCloudflareIpv6"'),
    );
    expect(_tls(c)['serverName'], 'cdn.example.org');
    expect(_tls(c)['alpn'], <String>['h2']);
  });

  test("a server's own IPv6 address: only the address changes", () {
    final XrayClientResult client = _client();
    serverIpv6Addresses['cdn.example.org'] = '2001:db8::7';
    addTearDown(serverIpv6Addresses.clear);
    expect(
      jsonEncode(_render(client, CdnDial.serverIpv6)),
      jsonEncode(
        _render(client, CdnDial.asGiven),
      ).replaceFirst('"address":"cdn.example.org"', '"address":"2001:db8::7"'),
    );
    expect(cdnDialOrder(hasIpv6: true), isNot(contains(CdnDial.serverIpv6)));
  });

  test('another CDN (no ECH key) is never redialled', () {
    final XrayClientResult front = _client(
      transport: 'xhttp',
      host: 'front.example.app',
      ech: null,
    );
    expect(isCloudflareRoute(front), isFalse);
    final Map<String, dynamic> c = _render(front, CdnDial.ff);
    expect(_tls(c)['fingerprint'], 'chrome');
    expect(_hosts(c), isEmpty);
  });
}
