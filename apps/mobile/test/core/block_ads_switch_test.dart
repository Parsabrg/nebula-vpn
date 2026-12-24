import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/storage/advanced_settings_store.dart';
import 'package:nebula_mobile/core/wireguard/wireguard_config.dart';
import 'package:nebula_mobile/core/xray/linux_tunnel_config.dart';
import 'package:nebula_mobile/core/xray/local_proxy.dart';
import 'package:nebula_mobile/core/xray/windows_tunnel_config.dart';
import 'package:nebula_mobile/core/xray/xray_config.dart';

const LocalProxy _localProxy = LocalProxy(
  port: 20443,
  username: 'n0011223344556677',
  password: '00112233445566778899aabbccddeeff',
);

const XrayClientResult _plain = XrayClientResult(
  clientId: 'client-1',
  uuid: 'a1b2c3d4-0000-0000-0000-000000000000',
  serverAddress: 'ams-1.example.test',
  port: 8443,
  sni: 'ams-1.example.test',
  adBlock: false,
  transport: 'xhttp',
  transportSecurity: 'tls',
);

const WireGuardPeerResult _peer = WireGuardPeerResult(
  peerId: 'peer-1',
  assignedAddress: '10.77.0.2',
  serverPublicKey: 'server-key',
  listenPort: 51820,
  publicEndpoint: 'vpn.example.org:51820',
  clientDns: '10.77.0.1',
  clientAllowedIps: '0.0.0.0/0',
  persistentKeepaliveSeconds: 25,
);

Map<String, dynamic> _xray(AdvancedSettings settings) => jsonDecode(
  renderXrayClientConfigJson(
    _plain,
    localProxy: _localProxy,
    settings: settings,
  ),
) as Map<String, dynamic>;

void main() {
  test('Block ads turns a plain Xray profile into a blocking one', () {
    final Map<String, dynamic> off = _xray(AdvancedSettings.defaults);
    final Map<String, dynamic> on = _xray(
      AdvancedSettings.defaults.copyWith(blockAds: true),
    );

    expect(jsonEncode(off['outbounds']), isNot(contains('ad-block')));
    expect(jsonEncode(on['outbounds']), contains('ad-block'));
    expect((on['dns'] as Map<String, dynamic>)['servers'], <String>[
      adBlockResolver,
    ]);
  });

  test('a resolver that is not the server\'s own gives IPv4 answers only', () {
    bool answersDns(Map<String, dynamic> config) =>
        jsonEncode(config['routing'] ?? '').contains('"dns-out"') &&
        jsonEncode(config['outbounds']).contains('"dns-out"');
    const XrayClientResult withOwnDns = XrayClientResult(
      clientId: 'client-1',
      uuid: 'a1b2c3d4-0000-0000-0000-000000000000',
      serverAddress: 'ams-1.example.test',
      port: 8443,
      sni: 'ams-1.example.test',
      adBlock: false,
      transport: 'xhttp',
      transportSecurity: 'tls',
      clientDns: <String>['198.18.0.53'],
    );
    Map<String, dynamic> render(AdvancedSettings settings) => jsonDecode(
      renderXrayClientConfigJson(
        withOwnDns,
        localProxy: _localProxy,
        settings: settings,
      ),
    ) as Map<String, dynamic>;

    for (final Map<String, dynamic> config in <Map<String, dynamic>>[
      render(AdvancedSettings.defaults.copyWith(blockAds: true)),
      render(
        AdvancedSettings.defaults.copyWith(dnsServers: <String>['9.9.9.9']),
      ),
      _xray(AdvancedSettings.defaults),
    ]) {
      expect(
        (config['dns'] as Map<String, dynamic>)['queryStrategy'],
        'UseIPv4',
      );
      expect(answersDns(config), isTrue);
      // Android would ask the same resolver over TLS, past that rule.
      final Map<String, dynamic> overTls =
          ((config['routing'] as Map<String, dynamic>)['rules']
                  as List<dynamic>)
              .cast<Map<String, dynamic>>()
              .singleWhere((Map<String, dynamic> r) => r['port'] == '853');
      expect(overTls['ip'], (config['dns'] as Map<String, dynamic>)['servers']);
      expect(
        (config['outbounds'] as List<dynamic>)
            .cast<Map<String, dynamic>>()
            .where(
              (Map<String, dynamic> o) =>
                  o['tag'] == overTls['outboundTag'] &&
                  o['protocol'] == 'blackhole',
            ),
        hasLength(1),
      );
      for (final Map<String, dynamic> tun in <Map<String, dynamic>>[
        windowsXrayTunConfig(config),
        linuxXrayTunConfig(config, windowsTunnelDnsServers(config)),
      ]) {
        expect(
          (tun['dns'] as Map<String, dynamic>)['queryStrategy'],
          'UseIPv4',
        );
      }
    }

    // The server's own resolver already knows what the server reaches.
    final Map<String, dynamic> own = render(AdvancedSettings.defaults);
    expect(own['dns'], <String, dynamic>{
      'servers': <String>['198.18.0.53'],
    });
    expect(answersDns(own), isFalse);
  });

  test('Block ads gives WireGuard the filtering resolver', () {
    String dns(bool blockAds) => renderWireGuardConfig(
      privateKeyBase64: 'private-key',
      peer: _peer,
      blockAds: blockAds,
    ).split('\n').firstWhere((String l) => l.startsWith('DNS = '));

    expect(dns(false), 'DNS = 10.77.0.1');
    expect(dns(true), 'DNS = $adBlockResolver');
  });

  test('flipping Block ads reconnects, like the routing switches', () {
    expect(
      routingChanged(
        AdvancedSettings.defaults,
        AdvancedSettings.defaults.copyWith(blockAds: true),
      ),
      isTrue,
    );
  });
}
