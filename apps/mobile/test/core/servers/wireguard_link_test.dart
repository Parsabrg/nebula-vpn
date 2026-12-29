import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/free/free_mode.dart';
import 'package:nebula_mobile/core/servers/profile_link.dart';
import 'package:nebula_mobile/core/servers/wireguard_link.dart';
import 'package:nebula_mobile/core/servers/xray_json.dart';
import 'package:nebula_mobile/core/storage/advanced_settings_store.dart';
import 'package:nebula_mobile/core/xray/local_proxy.dart';
import 'package:nebula_mobile/core/xray/xray_config.dart';

// Made up for these tests: 32 bytes of one value each.
final String _secret = base64.encode(List<int>.filled(32, 0xfb));
final String _public = base64.encode(List<int>.filled(32, 7));
final String _shared = base64.encode(List<int>.filled(32, 9));

String _file({
  String interface = '',
  String peer = '',
  String allowed = '0.0.0.0/0, ::/0',
  String endpoint = 'vpn.example.org:51820',
}) =>
    '''
[Interface]
PrivateKey = $_secret
Address = 10.7.0.2/24, fd00::2/64
DNS = 10.7.0.1, search.example.org
$interface

[Peer] # the server
PublicKey = $_public
PresharedKey = $_shared
AllowedIPs = $allowed
Endpoint = $endpoint
$peer
''';

Map<String, dynamic> _render(
  String link, {
  AdvancedSettings settings = AdvancedSettings.defaults,
}) => jsonDecode(
  renderXrayClientConfigJson(
    parseLink(link)!.client,
    localProxy: const LocalProxy(port: 1080, username: 'u', password: 'p'),
    settings: settings,
  ),
) as Map<String, dynamic>;

void main() {
  test('a config file becomes a link that keeps all of it', () {
    final String text = _file(interface: 'MTU = 1380');
    expect(looksLikeWireGuardConfig(text), isTrue);
    final String link = linkFromWireGuardConfig(text)!;
    final ImportedProfile profile = parseLink(link)!;
    expect(profile.name, 'vpn.example.org');
    expect(profile.client.password, _secret);
    expect(profile.client.port, 51820);
    expect(profile.client.clientDns, <String>['10.7.0.1']);
    expect(jsonDecode(profile.client.wireGuard!), <String, Object>{
      'address': <String>['10.7.0.2/32', 'fd00::2/128'],
      'publicKey': _public,
      'preSharedKey': _shared,
      'mtu': 1380,
    });
  });

  test('what it cannot do is refused, not dropped', () {
    for (final String text in <String>[
      _file(interface: 'Jc = 4'),
      _file(interface: 'H1 = 12345'),
      _file(allowed: '10.0.0.0/8'),
      _file(peer: '[Peer]\nPublicKey = $_public'),
      _file(endpoint: ''),
      '[Interface]\nPrivateKey = $_secret',
    ]) {
      expect(linkFromWireGuardConfig(text), isNull, reason: text);
    }
    const String rest = '@192.0.2.1:51820';
    final String secret = Uri.encodeComponent(_secret);
    final String public = Uri.encodeComponent(_public);
    for (final String link in <String>[
      'wireguard://$secret$rest?publickey=$public',
      'wireguard://$secret$rest?publickey=short&address=10.0.0.2/32',
      'wireguard://short$rest?publickey=$public&address=10.0.0.2/32',
      'wireguard://$secret$rest?publickey=$public&address=nonsense',
      'wireguard://$secret$rest?publickey=$public&address=10.0.0.2&reserved=1,2',
      'wireguard://$secret$rest?publickey=$public&address=10.0.0.2&wnoise=quic',
      'wireguard://%zz$rest?publickey=$public&address=10.0.0.2',
    ]) {
      expect(parseLink(link), isNull, reason: link);
    }
  });

  test('keepalive is 25 seconds unless the connection says otherwise', () {
    const String link =
        'wireguard://AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=@'
        'vpn.example:51820?publickey=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA='
        '&address=10.0.0.2';
    Object? every(String extra) {
      final String? own = parseWireGuardLink('$link$extra')?.client.wireGuard;
      return own == null
          ? 'refused'
          : (jsonDecode(own) as Map<String, dynamic>)['keepAlive'] ?? 25;
    }

    expect(every(''), 25);
    expect(every('&keepalive=15'), 15);
    expect(every('&keepalive=off'), 0);
    expect(every('&keepalive=-1'), 'refused');
  });

  test('a plus sign in a key survives, escaped or not', () {
    expect(_secret, contains('+'));
    for (final String key in <String>[_secret, Uri.encodeComponent(_secret)]) {
      final ImportedProfile? profile = parseLink(
        'wg://${key.replaceAll('/', '%2F')}@192.0.2.1:51820'
        '?publickey=$_secret&address=10.0.0.2/32&reserved=1,2,3#My%20WARP',
      );
      expect(profile?.name, 'My WARP');
      expect(profile?.client.password, _secret);
      expect(
        (jsonDecode(profile!.client.wireGuard!) as Map)['publicKey'],
        _secret,
      );
    }
  });

  test('the engine gets its own WireGuard client, and nothing for TLS', () {
    final Map<String, dynamic> config = _render(
      linkFromWireGuardConfig(_file())!,
      settings: AdvancedSettings.defaults.copyWith(
        fragment: const FragmentSettings(
          enabled: true,
          packets: 'tlshello',
          length: '100-200',
          interval: '10-20',
        ),
        muxEnabled: true,
      ),
    );
    final Map<String, dynamic> out =
        (config['outbounds'] as List<dynamic>).first as Map<String, dynamic>;
    expect(out['protocol'], 'wireguard');
    expect(out['tag'], 'proxy');
    expect(out.containsKey('mux'), isFalse);
    expect(out.containsKey('streamSettings'), isFalse);
    final Map<String, dynamic> settings =
        out['settings'] as Map<String, dynamic>;
    expect((settings['peers'] as List).single, <String, Object>{
      'publicKey': _public,
      'preSharedKey': _shared,
      'endpoint': 'vpn.example.org:51820',
      'keepAlive': 25,
    });
    expect(settings['noKernelTun'], isTrue);
    expect('${config['outbounds']}', isNot(contains('fragment')));
    // Its name is asked of the system, not through the tunnel it is for.
    final Map<String, dynamic> own =
        ((config['dns'] as Map)['servers'] as List).first
            as Map<String, dynamic>;
    expect(own['address'], 'localhost');
    expect(own['domains'], <String>['full:vpn.example.org']);
  });

  test('extra help sends two random packets ahead of WireGuard', () {
    Map<String, dynamic> outbound(AdvancedSettings settings) =>
        (_render(
                      linkFromWireGuardConfig(_file())!,
                      settings: settings,
                    )['outbounds']
                    as List<dynamic>)
                .first
            as Map<String, dynamic>;
    final Map<String, dynamic> plain = outbound(AdvancedSettings.defaults);
    final Map<String, dynamic> helped = outbound(
      AdvancedSettings.defaults.copyWith(extraHelp: true),
    );
    final Map<String, dynamic> mask =
        (((helped.remove('streamSettings') as Map)['finalmask'] as Map)['udp']
                    as List)
                .single
            as Map<String, dynamic>;
    expect(mask['type'], 'noise');
    final Map<String, dynamic> noise = mask['settings'] as Map<String, dynamic>;
    expect(noise['noise'], hasLength(2));
    final Map<String, dynamic> peer =
        ((plain['settings'] as Map)['peers'] as List).single
            as Map<String, dynamic>;
    expect(noise['reset'], greaterThan(peer['keepAlive'] as int));
    // Nothing else about the connection changes.
    expect(helped, plain);
  });

  test('an address needs no name looked up', () {
    final Map<String, dynamic> config = _render(
      linkFromWireGuardConfig(_file(endpoint: '192.0.2.1:51820'))!,
    );
    expect((config['dns'] as Map)['servers'], <String>['10.7.0.1']);
  });

  test('an Xray config with a WireGuard outbound reads the same', () {
    final String link = linksFromXrayJson(
      jsonEncode(<String, Object>{
        'remarks': 'Home',
        'outbounds': <Object>[
          <String, Object>{
            'protocol': 'wireguard',
            'settings': <String, Object>{
              'secretKey': _secret,
              'address': <String>['10.0.0.2/32'],
              'reserved': <int>[1, 2, 3],
              'peers': <Object>[
                <String, Object>{
                  'publicKey': _public,
                  'endpoint': '[2001:db8::1]:2408',
                },
              ],
            },
          },
        ],
      }),
    ).single;
    final ImportedProfile profile = parseLink(link)!;
    expect(profile.name, 'Home');
    expect(profile.client.serverAddress, '2001:db8::1');
    expect(profile.client.port, 2408);
  });

  test('two keys on one server are two connections', () {
    String link(String key) =>
        'wireguard://${Uri.encodeComponent(key)}@192.0.2.1:51820'
        '?publickey=${Uri.encodeComponent(_public)}&address=10.0.0.2/32';
    final List<FreeProfile> profiles = freeProfilesFrom(
      added: <String>[link(_secret), link(_shared), link(_secret)],
    );
    expect(profiles, hasLength(2));
    expect(
      LocalServerRepository.displayNameOf(profiles.first.client),
      'WireGuard',
    );
  });
}
