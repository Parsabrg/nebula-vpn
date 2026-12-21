import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/free/free_mode.dart';
import 'package:nebula_mobile/core/network/dns_tunnel_engine.dart';
import 'package:nebula_mobile/core/network/dns_tunnel_sync.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/storage/advanced_settings_store.dart';
import 'package:nebula_mobile/core/warp/warp_settings.dart';
import 'package:nebula_mobile/core/xray/local_proxy.dart';
import 'package:nebula_mobile/core/xray/xray_config.dart';

// Xray-core after 26.11.9 refuses the nested `vnext` / `servers` form of a
// proxy outbound (XTLS/Xray-core#7505, #7599): the server goes flat on
// `settings`. 26.11.9 already takes the flat form, so writing it now keeps
// the next engine update from failing every connection.

const LocalProxy _localProxy = LocalProxy(
  port: 20443,
  username: 'n0011223344556677',
  password: '00112233445566778899aabbccddeeff',
);

XrayClientResult _client({
  String protocol = 'vless',
  String transport = 'xhttp',
  bool adBlock = false,
  String? password,
  String? method,
  String? encryption,
}) => XrayClientResult(
  clientId: 'c1',
  uuid: 'a1b2c3d4-0000-0000-0000-000000000000',
  serverAddress: 'ams-1.example.test',
  port: 8443,
  sni: 'ams-1.example.test',
  transport: transport,
  transportSecurity: 'tls',
  adBlock: adBlock,
  path: '/p',
  protocol: protocol,
  password: password,
  method: method,
  encryption: encryption,
);

const Set<String> _proxyProtocols = <String>{
  'vless',
  'vmess',
  'trojan',
  'shadowsocks',
  'socks',
  'http',
  'hysteria',
};

List<Map<String, dynamic>> _proxyOutbounds(String json) =>
    ((jsonDecode(json) as Map<String, dynamic>)['outbounds'] as List<dynamic>)
        .cast<Map<String, dynamic>>()
        .where(
          (Map<String, dynamic> o) => _proxyProtocols.contains(o['protocol']),
        )
        .toList();

void _expectFlat(String json, String reason) {
  final List<Map<String, dynamic>> outbounds = _proxyOutbounds(json);
  expect(outbounds, isNotEmpty, reason: reason);
  for (final Map<String, dynamic> outbound in outbounds) {
    final Map<String, dynamic> settings =
        outbound['settings'] as Map<String, dynamic>;
    expect(settings.containsKey('vnext'), isFalse, reason: reason);
    expect(settings.containsKey('servers'), isFalse, reason: reason);
    expect(settings.containsKey('users'), isFalse, reason: reason);
    expect(settings['address'], isA<String>(), reason: reason);
    expect(settings['port'], isA<int>(), reason: reason);
  }
}

void main() {
  test('every protocol the app dials is written flat', () {
    final Map<String, XrayClientResult> clients = <String, XrayClientResult>{
      'vless': _client(),
      'vless encryption': _client(
        encryption: 'mlkem768x25519plus.native.0rtt.x',
      ),
      'vmess': _client(protocol: 'vmess'),
      'trojan': _client(protocol: 'trojan', password: 'p'),
      'shadowsocks': _client(
        protocol: 'shadowsocks',
        password: 'p',
        method: '2022-blake3-aes-128-gcm',
      ),
      // Ad block puts Xray in front of the Hysteria2 client, over SOCKS.
      'hysteria routed': _client(transport: 'hysteria', adBlock: true),
      'hysteria bare': _client(transport: 'hysteria'),
    };
    for (final MapEntry<String, XrayClientResult> c in clients.entries) {
      _expectFlat(
        renderXrayClientConfigJson(c.value, localProxy: _localProxy),
        c.key,
      );
    }
    _expectFlat(renderXrayDelayProbeConfigJson(_client()), 'delay probe');
    _expectFlat(
      renderHysteriaDelayProbeConfigJson(
        _client(transport: 'hysteria'),
        localProxy: _localProxy,
      ),
      'hysteria delay probe',
    );
    for (final bool psiphon in <bool>[false, true]) {
      _expectFlat(
        renderXrayClientConfigJson(
          warpClient,
          localProxy: _localProxy,
          settings: AdvancedSettings.defaults.copyWith(
            warp: WarpSettings(
              engine: WarpEngine.xray,
              leaveOutsideIran: psiphon,
            ),
          ),
        ),
        'warp, psiphon: $psiphon',
      );
    }
  });

  test('the server, account and options sit on the settings', () {
    final Map<String, dynamic> vless = _proxyOutbounds(
      renderXrayClientConfigJson(_client(), localProxy: _localProxy),
    ).first;
    expect(vless['settings'], <String, dynamic>{
      'address': 'ams-1.example.test',
      'port': 8443,
      'id': 'a1b2c3d4-0000-0000-0000-000000000000',
      'encryption': 'none',
    });

    final Map<String, dynamic> socks = _proxyOutbounds(
      renderXrayClientConfigJson(
        _client(transport: 'hysteria', adBlock: true),
        localProxy: _localProxy,
      ),
    ).first;
    expect(socks['protocol'], 'socks');
    expect(
      (socks['settings'] as Map<String, dynamic>)['user'],
      _localProxy.username,
    );
    expect(
      (socks['settings'] as Map<String, dynamic>)['pass'],
      _localProxy.password,
    );
  });

  test('VLESS Encryption still keeps mux off when written flat', () {
    final AdvancedSettings mux = AdvancedSettings.defaults.copyWith(
      muxEnabled: true,
    );
    Map<String, dynamic> proxyOf(XrayClientResult result) => _proxyOutbounds(
      renderXrayClientConfigJson(
        result,
        localProxy: _localProxy,
        settings: mux,
      ),
    ).first;

    expect(proxyOf(_client())['mux'], isNotNull);
    expect(
      proxyOf(_client(encryption: 'mlkem768x25519plus.native.0rtt.x'))['mux'],
      isNull,
    );
  });

  test('the DNS tunnel points the flat outbound at its local port', () {
    final String json = withDnsTunnelConfig(
      renderXrayClientConfigJson(_client(), localProxy: _localProxy),
      const DnsTunnelDetails(
        domains: <String>['nt.example.test'],
        key: '0123456789abcdef0123456789abcdef',
        encryptionMethod: 5,
        serverCode: 'study-lab-1',
      ),
      port: 5300,
      resolvers: '1.1.1.1',
    );
    final Map<String, dynamic> settings =
        _proxyOutbounds(json).first['settings'] as Map<String, dynamic>;
    expect(settings['address'], '127.0.0.1');
    expect(settings['port'], 5300);
  });
}
