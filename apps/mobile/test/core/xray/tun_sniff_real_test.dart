import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/servers/profile_link.dart';
import 'package:nebula_mobile/core/storage/advanced_settings_store.dart';
import 'package:nebula_mobile/core/xray/linux_tunnel_config.dart';
import 'package:nebula_mobile/core/xray/local_proxy.dart';
import 'package:nebula_mobile/core/xray/windows_tunnel_config.dart';
import 'package:nebula_mobile/core/xray/xray_config.dart';

/// The desktop TUN reads hostnames from the config the app really renders,
/// not from a hand-made one: with the website bypass set, a domain rule is
/// present, and the TUN inbound sniffs so that rule can match.
void main() {
  test('a rendered config gives the desktop TUN its sniffing', () {
    final Map<String, dynamic> rendered =
        jsonDecode(
              renderXrayClientConfigJson(
                parseLink(
                  'vless://11111111-2222-3333-4444-555555555555@1.2.3.4:443'
                  '?type=ws&security=tls&sni=a.example&path=%2Fw',
                )!.client,
                localProxy: const LocalProxy(port: 1, username: 'u', password: 'p'),
                settings: AdvancedSettings.defaults.copyWith(
                  bypassDomains: <String>['example.ir'],
                ),
              ),
            )
            as Map<String, dynamic>;
    expect(jsonEncode(rendered['routing']), contains('example.ir'));
    for (final Map<String, dynamic> tun in <Map<String, dynamic>>[
      windowsXrayTunConfig(rendered),
      linuxXrayTunConfig(rendered, <String>['9.9.9.9']),
    ]) {
      final Map<String, dynamic> inbound =
          (tun['inbounds'] as List<dynamic>).single as Map<String, dynamic>;
      expect(
        (inbound['sniffing'] as Map<String, dynamic>?)?['enabled'],
        isTrue,
      );
    }
  });
}
