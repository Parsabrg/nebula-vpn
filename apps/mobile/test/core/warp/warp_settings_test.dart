import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/free/free_mode.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/storage/advanced_settings_store.dart';
import 'package:nebula_mobile/core/warp/warp_settings.dart';
import 'package:nebula_mobile/core/xray/local_proxy.dart';
import 'package:nebula_mobile/core/xray/windows_tunnel_config.dart';
import 'package:nebula_mobile/core/xray/xray_config.dart';

const LocalProxy _localProxy = LocalProxy(
  port: 20443,
  username: 'n0011223344556677',
  password: '00112233445566778899aabbccddeeff',
);

const XrayClientResult _reality = XrayClientResult(
  clientId: 'c1',
  uuid: 'a1b2c3d4-0000-0000-0000-000000000000',
  serverAddress: '203.0.113.7',
  port: 443,
  sni: 'www.speedtest.net',
  transport: 'raw',
  transportSecurity: 'reality',
  adBlock: false,
  flow: 'xtls-rprx-vision',
  realityPublicKey: 'key',
  realityShortId: '0d14',
);

Map<String, dynamic> _render(XrayClientResult result, WarpSettings warp) =>
    jsonDecode(
      renderXrayClientConfigJson(
        result,
        localProxy: _localProxy,
        settings: AdvancedSettings.defaults.copyWith(warp: warp),
      ),
    ) as Map<String, dynamic>;

void main() {
  group('Aether arguments', () {
    test('default to MASQUE over HTTP/2 with Chrome, the shape that works', () {
      final List<String> args = aetherArguments(WarpSettings.defaults, 20444);
      expect(args.sublist(0, 4), <String>[
        '--bind',
        '127.0.0.1:20444',
        '--protocol',
        'masque',
      ]);
      expect(
        args,
        containsAllInOrder(<String>[
          '--masque-sni',
          'www.cloudflare.com',
          '--h2',
        ]),
      );
      expect(args, contains('--enable-ech-grease'));
      expect(args, isNot(contains('--noize')));
      expect(
        args,
        containsAllInOrder(<String>['--masque-config', 'warp-0-masque.toml']),
      );
    });

    test('carry each choice, and new keys move the identity files', () {
      final List<String> args = aetherArguments(
        const WarpSettings(
          protocol: WarpProtocol.warpInWarp,
          scan: WarpScan.ironclad,
          obfuscation: WarpObfuscation.gfw,
          fingerprint: WarpFingerprint.firefox,
          ipVersion: WarpIpVersion.both,
          endpoint: '162.159.192.1:2408',
          quickReconnect: false,
          identity: 3,
        ),
        20444,
      );
      expect(
        args,
        containsAllInOrder(<String>['--protocol', 'gool', '--gool-classic']),
      );
      expect(args, containsAllInOrder(<String>['--noize', 'gfw']));
      expect(
        args,
        containsAllInOrder(<String>['--peer', '162.159.192.1:2408']),
      );
      expect(args, containsAllInOrder(<String>['--ip', 'both']));
      // WireGuard in WireGuard: no MASQUE options.
      expect(args, isNot(contains('--masque-sni')));
      expect(args, isNot(contains('--startup-secs')));
      expect(
        aetherArguments(const WarpSettings(), 20444),
        containsAllInOrder(<String>['--startup-secs', '12']),
      );
      expect(args, contains('--disable-extension-permutation'));
      expect(args, contains('--no-quick-reconnect'));
      expect(args, containsAllInOrder(<String>['--config', 'warp-3.toml']));
    });
  });

  test('every fingerprint keeps the server name in the first packet', () {
    for (final WarpFingerprint fingerprint in WarpFingerprint.values) {
      final List<String> args = fingerprint.arguments;
      expect(args, contains('--disable-extension-permutation'));
      expect(args, isNot(contains('--tls-server-padding')));
    }
  });

  group('WARP settings', () {
    test('round-trip, and fall back field by field on bad values', () {
      const WarpSettings custom = WarpSettings(
        transport: WarpTransport.http3,
        fingerprint: WarpFingerprint.go,
        masqueSni: 'consumer-masque.cloudflareclient.com',
        throughWarp: true,
      );
      expect(WarpSettings.fromJsonString(jsonEncode(custom.toJson())), custom);
      final WarpSettings bad = WarpSettings.fromJsonString(
        jsonEncode(<String, Object?>{
          'protocol': 'nonsense',
          'masqueSni': '1.2.3.4',
          'endpoint': '1.2.3.4',
          'throughWarp': true,
        }),
      );
      expect(bad.protocol, WarpProtocol.masque);
      expect(bad.masqueSni, defaultMasqueSni);
      expect(bad.endpoint, isNull);
      expect(bad.throughWarp, isTrue);
      expect(WarpSettings.fromJsonString('{not json'), WarpSettings.defaults);
    });

    test('validate an endpoint and a server name', () {
      expect(isValidWarpEndpoint('162.159.192.1:443'), isTrue);
      expect(isValidWarpEndpoint('[2606:4700:d0::a29f:c001]:2408'), isTrue);
      expect(isValidWarpEndpoint('162.159.192.1'), isFalse);
      expect(isValidWarpEndpoint('example.com:443'), isFalse);
      expect(isValidMasqueSni('www.cloudflare.com'), isTrue);
      expect(isValidMasqueSni('1.1.1.1'), isFalse);
      expect(isValidMasqueSni('localhost'), isFalse);
    });
  });

  group('the tunnel config', () {
    test('WARP mode dials Aether and carries its run', () {
      final Map<String, dynamic> config = _render(
        warpClient,
        WarpSettings.defaults,
      );
      final Map<String, dynamic> proxy =
          (config['outbounds'] as List<dynamic>).first as Map<String, dynamic>;
      expect(proxy['tag'], 'proxy');
      expect(proxy['protocol'], 'socks');
      expect((proxy['settings'] as Map<String, dynamic>)['port'], 20444);
      final Map<String, dynamic> aether =
          config['nebulaAether'] as Map<String, dynamic>;
      expect(aether['port'], 20444);
      expect(aether['args'], contains('--h2'));
    });

    test('through WARP, the server is dialled via Aether', () {
      final Map<String, dynamic> config = _render(
        _reality,
        const WarpSettings(throughWarp: true),
      );
      final List<dynamic> outbounds = config['outbounds'] as List<dynamic>;
      final Map<String, dynamic> proxy =
          outbounds.first as Map<String, dynamic>;
      expect(proxy['protocol'], 'vless');
      expect(
        ((proxy['streamSettings'] as Map<String, dynamic>)['sockopt']
            as Map<String, dynamic>)['dialerProxy'],
        'warp-entry',
      );
      expect(
        outbounds.any(
          (dynamic o) =>
              (o as Map<String, dynamic>)['tag'] == 'warp-entry' &&
              o['protocol'] == 'socks',
        ),
        isTrue,
      );
      expect(config.containsKey('nebulaAether'), isTrue);
    });

    test('a relay in Iran is not dialled through WARP', () {
      const XrayClientResult relayed = XrayClientResult(
        clientId: 'c1',
        uuid: 'a1b2c3d4-0000-0000-0000-000000000000',
        serverAddress: '198.51.100.7',
        port: 443,
        sni: 'www.speedtest.net',
        transport: 'raw',
        transportSecurity: 'reality',
        adBlock: false,
        relayed: true,
      );
      final Map<String, dynamic> config = _render(
        relayed,
        const WarpSettings(throughWarp: true),
      );
      expect(jsonEncode(config), isNot(contains('warp-entry')));
      expect(
        reachesServerThroughWarp(
          relayed,
          AdvancedSettings.defaults.copyWith(
            warp: const WarpSettings(throughWarp: true),
          ),
        ),
        isFalse,
      );
    });

    test('off, the server config is as before, without Aether', () {
      final Map<String, dynamic> config = _render(
        _reality,
        WarpSettings.defaults,
      );
      expect(config.containsKey('nebulaAether'), isFalse);
      expect(jsonEncode(config), isNot(contains('warp-entry')));
    });
  });

  test('Aether is waited for as long as its scan mode may take', () {
    // Thorough sweeps for up to 300 s: a flat 150 s never let it finish
    // from scratch.
    Duration within(WarpScan scan) => aetherReadyWithin(
      aetherArguments(
        WarpSettings.defaults.copyWith(scan: scan, auto: false),
        20443,
      ),
    );
    expect(within(WarpScan.thorough), const Duration(seconds: 330));
    expect(within(WarpScan.ironclad), const Duration(seconds: 210));
    expect(within(WarpScan.balanced), const Duration(seconds: 150));
    expect(within(WarpScan.turbo), const Duration(seconds: 150));
  });

  test('WARP is listed first and needs no link', () async {
    final LocalServerRepository repository = LocalServerRepository(
      store: InMemoryFreeLinkStore(),
      importedName: () => 'Imported',
      offersWarp: () => 'Cloudflare WARP',
    );
    final List<AvailableServer> servers = await repository
        .listAvailableServers();
    expect(servers.first.code, kWarpServerCode);
    expect(isOwnLinkCode(kWarpServerCode), isTrue);
    final XrayClientResult client = await repository.requestXrayClient(
      deviceId: freeDeviceId,
      serverCode: kWarpServerCode,
      protocolProfileCode: kWarpTransport,
    );
    expect(client.transport, kWarpTransport);
  });

  group('Leave outside Iran', () {
    const WarpSettings outside = WarpSettings(leaveOutsideIran: true);

    test('WARP mode leaves through Psiphon, and waits for it', () {
      final Map<String, dynamic> config = _render(warpClient, outside);
      final int aether = _localProxy.port + 1;
      final Map<String, dynamic> proxy =
          (config['outbounds'] as List<dynamic>).first as Map<String, dynamic>;
      expect(jsonEncode(proxy), contains('"port":${aether + 2}'));
      final Map<String, dynamic> run =
          config['nebulaAether'] as Map<String, dynamic>;
      final List<dynamic> args = run['args'] as List<dynamic>;
      expect(
        args,
        containsAllInOrder(<String>[
          '--psiphon',
          '--psiphon-bind',
          '127.0.0.1:${aether + 2}',
        ]),
      );
      expect(run['ready'], 'psiphon is ready; 127.0.0.1:${aether + 2}');
    });

    test('answers IPv4 only, as Psiphon reaches no IPv6 address', () {
      final Map<String, dynamic> config = _render(warpClient, outside);
      expect(
        (config['dns'] as Map<String, dynamic>)['queryStrategy'],
        'UseIPv4',
      );
      // Kept by the Windows tunnel, which writes its own DNS block.
      expect(
        (windowsXrayTunConfig(config)['dns']
            as Map<String, dynamic>)['queryStrategy'],
        'UseIPv4',
      );
      expect(
        (_render(warpClient, WarpSettings.defaults)['dns']
                as Map<String, dynamic>)
            .containsKey('queryStrategy'),
        isFalse,
      );
    });

    test('a server through WARP leaves from the server, not Psiphon', () {
      final Map<String, dynamic> config = _render(
        _reality,
        outside.copyWith(throughWarp: true),
      );
      final Map<String, dynamic> run =
          config['nebulaAether'] as Map<String, dynamic>;
      expect(run['args'], isNot(contains('--psiphon')));
      expect(
        run['ready'],
        'socks5 server listening on 127.0.0.1:${_localProxy.port + 1}',
      );
    });

    test('off by default, and kept across a save', () {
      expect(WarpSettings.defaults.leaveOutsideIran, isFalse);
      expect(
        WarpSettings.fromJsonString(jsonEncode(outside.toJson())),
        outside,
      );
      final Map<String, dynamic> config = _render(
        warpClient,
        WarpSettings.defaults,
      );
      expect(
        (config['nebulaAether'] as Map<String, dynamic>)['args'],
        isNot(contains('--psiphon')),
      );
    });
  });

  group('Psiphon exit country', () {
    test('Automatic passes no region; a chosen one is passed on', () {
      const WarpSettings auto = WarpSettings(leaveOutsideIran: true);
      expect(
        aetherArguments(auto, 20444, psiphon: true),
        isNot(contains('--psiphon-region')),
      );
      final List<String> args = aetherArguments(
        auto.copyWith(psiphonRegion: () => 'DE'),
        20444,
        psiphon: true,
      );
      expect(args.sublist(args.indexOf('--psiphon-region')), contains('DE'));
      // Not without Psiphon.
      expect(
        aetherArguments(auto.copyWith(psiphonRegion: () => 'DE'), 20444),
        isNot(contains('--psiphon-region')),
      );
    });

    test('kept across a restart; an unknown code falls back to Automatic', () {
      final WarpSettings de = const WarpSettings(leaveOutsideIran: true)
          .copyWith(psiphonRegion: () => 'DE');
      expect(
        WarpSettings.fromJsonString(jsonEncode(de.toJson())).psiphonRegion,
        'DE',
      );
      expect(
        WarpSettings.fromJsonString(
          jsonEncode(<String, Object?>{...de.toJson(), 'psiphonRegion': 'XX'}),
        ).psiphonRegion,
        isNull,
      );
    });
  });

  group('automatic WARP', () {
    test('is the default; old settings load as automatic unless tuned', () {
      expect(WarpSettings.defaults.auto, isTrue);
      // What the app changes by itself, and the exit, are not tuning.
      expect(
        WarpSettings.fromJsonString(
          '{"masqueSni":"chatgpt.com","masqueSniAuto":true,'
          '"leaveOutsideIran":true,"identity":2}',
        ).auto,
        isTrue,
      );
      // A choice about how WARP connects stays in Manual.
      for (final String tuned in <String>[
        '{"engine":"xray"}',
        '{"endpoint":"162.159.192.1:443"}',
        '{"fragment":true}',
        '{"transport":"http3"}',
        '{"masqueSni":"my.front.example"}',
      ]) {
        expect(WarpSettings.fromJsonString(tuned).auto, isFalse, reason: tuned);
      }
      expect(WarpSettings.fromJsonString('{"auto":false}').auto, isFalse);
      final WarpSettings manual = WarpSettings.defaults.copyWith(auto: false);
      expect(WarpSettings.fromJsonString(jsonEncode(manual.toJson())), manual);
    });

    test('tries Xray only with keys, the last winner first', () {
      const WarpSettings s = WarpSettings.defaults;
      expect(warpRouteOrder(s, hasKeys: false), <WarpRoute>[
        WarpRoute.aetherHttp3,
        WarpRoute.aetherHttp2,
        WarpRoute.aetherWireguard,
      ]);
      expect(warpRouteOrder(s, hasKeys: true), WarpRoute.values);
      expect(
        warpRouteOrder(s, hasKeys: true, lastWorked: WarpRoute.aetherHttp3),
        <WarpRoute>[
          WarpRoute.aetherHttp3,
          WarpRoute.xrayHttp2,
          WarpRoute.aetherHttp2,
          WarpRoute.aetherWireguard,
        ],
      );
      // Psiphon runs in Aether: a remembered Xray win does not apply.
      expect(
        warpRouteOrder(
          s.copyWith(leaveOutsideIran: true),
          hasKeys: true,
          lastWorked: WarpRoute.xrayHttp2,
        ),
        <WarpRoute>[
          WarpRoute.aetherHttp3,
          WarpRoute.aetherHttp2,
          WarpRoute.aetherWireguard,
        ],
      );
    });

    test('the WireGuard route runs Aether over WireGuard, the rest MASQUE', () {
      const WarpSettings s = WarpSettings.defaults;
      expect(
        warpRouteSettings(s, WarpRoute.aetherWireguard).protocol,
        WarpProtocol.wireguard,
      );
      expect(
        warpRouteSettings(s, WarpRoute.aetherHttp3).protocol,
        WarpProtocol.masque,
      );
      expect(masqueSniCandidates, contains('www.chess.com'));
    });

    test('after an Aether HTTP/2 win, Xray goes first until it fails', () {
      const WarpSettings s = WarpSettings.defaults;
      expect(
        warpRouteOrder(s, hasKeys: true, lastWorked: WarpRoute.aetherHttp2),
        <WarpRoute>[
          WarpRoute.xrayHttp2,
          WarpRoute.aetherHttp2,
          WarpRoute.aetherHttp3,
          WarpRoute.aetherWireguard,
        ],
      );
      expect(
        warpRouteOrder(
          s,
          hasKeys: true,
          lastWorked: WarpRoute.aetherHttp2,
          xrayFailedAfter: true,
        ),
        <WarpRoute>[
          WarpRoute.aetherHttp2,
          WarpRoute.xrayHttp2,
          WarpRoute.aetherHttp3,
          WarpRoute.aetherWireguard,
        ],
      );
    });

    test('an Automatic route waits for the whole scan, as Manual does', () {
      // Aether's MASQUE deadline counts only after the scan; a shorter wait
      // here ended a slow first scan that would have connected.
      final List<String> auto = aetherArguments(WarpSettings.defaults, 1080);
      expect(aetherReadyWithin(auto), const Duration(seconds: 150));
      expect(
        aetherReadyWithin(auto),
        aetherReadyWithin(
          aetherArguments(WarpSettings.defaults.copyWith(auto: false), 1080),
        ),
      );
    });

    test("a route keeps the person's exit and keys, not manual choices", () {
      final WarpSettings manual = WarpSettings.defaults.copyWith(
        transport: WarpTransport.http2,
        fingerprint: WarpFingerprint.firefox,
        scan: WarpScan.ironclad,
        leaveOutsideIran: true,
        psiphonRegion: () => 'DE',
        identity: 3,
        masqueSni: 'claude.ai',
      );
      final WarpSettings h3 = warpRouteSettings(manual, WarpRoute.aetherHttp3);
      expect(h3.engine, WarpEngine.aether);
      expect(h3.transport, WarpTransport.http3);
      expect(h3.ipVersion, WarpIpVersion.both);
      expect(h3.fingerprint, WarpSettings.defaults.fingerprint);
      expect(h3.scan, WarpSettings.defaults.scan);
      expect(h3.leaveOutsideIran, isTrue);
      expect(h3.psiphonRegion, 'DE');
      expect(h3.identity, 3);
      expect(h3.masqueSni, 'claude.ai');
      expect(h3.masqueSniAuto, isTrue);
      // A name typed in is used as it is, never replaced by a found one.
      expect(
        warpRouteSettings(
          manual.copyWith(masqueSniAuto: false),
          WarpRoute.aetherHttp3,
        ).masqueSniAuto,
        isFalse,
      );
      expect(aetherArguments(h3, 1080), containsAllInOrder(<String>['--h3']));
      final WarpSettings x = warpRouteSettings(manual, WarpRoute.xrayHttp2);
      expect(x.engine, WarpEngine.xray);
      expect(x.transport, WarpTransport.http2);
    });
  });
}
