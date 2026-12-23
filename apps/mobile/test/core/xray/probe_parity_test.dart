/// The protocol test must dial what a connect dials: every setting that
/// changes the dial, in both configs alike.
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/storage/advanced_settings_store.dart';
import 'package:nebula_mobile/core/xray/local_proxy.dart';
import 'package:nebula_mobile/core/xray/xray_config.dart';

const String _host = 'cdn.example.org';

XrayClientResult _client(String transport, {String? ech}) => XrayClientResult(
  clientId: 'c',
  uuid: '6f1c2a7e-3b9d-4c55-9a0e-2d1f00e2e2e2',
  serverAddress: _host,
  port: 443,
  sni: _host,
  transport: transport,
  transportSecurity: 'tls',
  adBlock: false,
  path: '/x',
  serviceName: 's',
  echConfigList: ech,
);

/// What decides how the server is dialled: the server's outbound, the one it
/// dials through, and the addresses pinned for it.
Object? _dial(String json) {
  final Map<String, dynamic> config = jsonDecode(json) as Map<String, dynamic>;
  return <String, dynamic>{
    'outbounds': <dynamic>[
      for (final dynamic o in config['outbounds'] as List<dynamic>)
        if (<String>{'proxy', 'fragment'}.contains((o as Map)['tag'])) o,
    ],
    'hosts': (config['dns'] as Map<String, dynamic>?)?['hosts'],
  };
}

void main() {
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.android);
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  const AdvancedSettings base = AdvancedSettings.defaults;
  final Map<String, AdvancedSettings> settings = <String, AdvancedSettings>{
    'defaults': base,
    'mux': base.copyWith(muxEnabled: true, muxConcurrency: 4),
    'fragment': base.copyWith(fragment: base.fragment.copyWith(enabled: true)),
    'SNI spoofing': base.copyWith(
      decoySni: base.decoySni.copyWith(enabled: true),
    ),
    'clean IP': base.copyWith(
      cleanIp: () => '104.16.0.3',
      cleanIpHost: () => _host,
    ),
  };

  for (final MapEntry<String, AdvancedSettings> s in settings.entries) {
    test('${s.key}: the test dials as a connect does', () {
      final Set<String> dials = <String>{};
      for (final String transport in <String>[
        'raw',
        'xhttp',
        'websocket',
        'grpc',
      ]) {
        for (final String? ech in <String?>[null, kCloudflareEch]) {
          for (final CdnDial cdnDial in CdnDial.values) {
            final XrayClientResult client = _client(transport, ech: ech);
            final Object? connect = _dial(
              renderXrayClientConfigJson(
                client,
                localProxy: const LocalProxy(
                  port: 1,
                  username: 'u',
                  password: 'p',
                ),
                settings: s.value,
                cdnDial: cdnDial,
              ),
            );
            expect(
              _dial(
                renderXrayDelayProbeConfigJson(
                  client,
                  settings: s.value,
                  cdnDial: cdnDial,
                ),
              ),
              connect,
              reason: '$transport, ech $ech, $cdnDial',
            );
            dials.add(jsonEncode(connect));
          }
        }
      }
      // Four transports with and without ECH, and three more Cloudflare
      // dials for each of the three CDN transports: the cases do differ.
      expect(dials, hasLength(17));
    });
  }

  test('each of these settings does change the dial', () {
    final Set<String> dials = <String>{
      for (final AdvancedSettings s in settings.values)
        jsonEncode(
          _dial(renderXrayDelayProbeConfigJson(_client('xhttp'), settings: s)),
        ),
    };
    expect(dials, hasLength(settings.length));
  });
}
