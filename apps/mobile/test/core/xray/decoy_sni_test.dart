/// The decoy hello (an allowed site's name ahead of the real handshake):
/// where it reaches the config, where it must not, and its settings.
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/settings/advanced_settings_controller.dart';
import 'package:nebula_mobile/core/storage/advanced_settings_store.dart';
import 'package:nebula_mobile/core/storage/storage_providers.dart';
import 'package:nebula_mobile/core/warp/warp_settings.dart';
import 'package:nebula_mobile/core/xray/local_proxy.dart';
import 'package:nebula_mobile/core/xray/xray_config.dart';
import 'package:shared_preferences/shared_preferences.dart';

XrayClientResult _client({
  String transport = 'xhttp',
  String security = 'tls',
  bool relayed = false,
  String? finalMask,
}) => XrayClientResult(
  clientId: 'c1',
  uuid: 'a1b2c3d4-0000-0000-0000-000000000000',
  serverAddress: '203.0.113.7',
  port: 443,
  sni: 'vpn.example.org',
  transport: transport,
  transportSecurity: security,
  adBlock: false,
  relayed: relayed,
  finalMask: finalMask,
);

const LocalProxy _proxy = LocalProxy(port: 20443, username: 'u', password: 'p');

final AdvancedSettings _on = AdvancedSettings.defaults.copyWith(
  decoySni: DecoySniSettings.defaults.copyWith(enabled: true),
);

/// The proxy outbound's dialMode in the connection's config and in the
/// protocol test's, which must agree.
(Object?, Object?) _dialModes(XrayClientResult client, AdvancedSettings s) {
  Object? dialMode(String json) {
    final Map<String, dynamic> outbound =
        ((jsonDecode(json) as Map<String, dynamic>)['outbounds'] as List).first
            as Map<String, dynamic>;
    final Map<String, dynamic>? stream =
        outbound['streamSettings'] as Map<String, dynamic>?;
    return (stream?['sockopt'] as Map<String, dynamic>?)?['dialMode'];
  }

  return (
    dialMode(
      renderXrayClientConfigJson(client, localProxy: _proxy, settings: s),
    ),
    dialMode(renderXrayDelayProbeConfigJson(client, settings: s)),
  );
}

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  group('on Android', () {
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.android);

    test('off: the config is as before', () {
      expect(
        renderXrayClientConfigJson(
          _client(),
          localProxy: _proxy,
          settings: AdvancedSettings.defaults.copyWith(
            decoySni: DecoySniSettings.defaults.copyWith(site: 'a.example'),
          ),
        ),
        renderXrayClientConfigJson(_client(), localProxy: _proxy),
      );
    });

    test('on: the connection and the protocol test send the same decoy', () {
      expect(_dialModes(_client(), _on), (
        'Decoy222.auto.www.google.com',
        'Decoy222.auto.www.google.com',
      ));
      final AdvancedSettings fixed = _on.copyWith(
        decoySni: _on.decoySni.copyWith(site: 'www.example.ir', hops: 8),
      );
      expect(_dialModes(_client(), fixed).$1, 'Decoy222.8.www.example.ir');
      expect(
        connectionTraits(_client(), _on),
        contains(ConnectionTrait.decoySni),
      );
    });

    test('every TCP transport over TLS gets it', () {
      for (final String transport in <String>['grpc', 'websocket', 'raw']) {
        expect(
          _dialModes(_client(transport: transport), _on).$1,
          isNotNull,
          reason: transport,
        );
      }
    });

    test('only where the dial is its own, over TLS', () {
      final Map<String, XrayClientResult> skipped = <String, XrayClientResult>{
        // its name is an allowed site's already
        'reality': _client(transport: 'raw', security: 'reality'),
        // no hello to precede
        'no encryption': _client(security: 'none'),
        // the decoy would die before the relay, inside the filtered network
        'through a relay': _client(relayed: true),
        // the mask rewrites the first write
        'own TCP mask': _client(
          finalMask: '{"tcp":[{"type":"fragment","settings":{}}]}',
        ),
      };
      for (final MapEntry<String, XrayClientResult> e in skipped.entries) {
        expect(_dialModes(e.value, _on), (null, null), reason: e.key);
        expect(
          connectionTraits(e.value, _on),
          isNot(contains(ConnectionTrait.decoySni)),
          reason: e.key,
        );
      }
      // a UDP mask leaves the TCP hello alone
      expect(
        _dialModes(_client(finalMask: '{"udp":[{"type":"noise"}]}'), _on).$1,
        isNotNull,
      );
      // the dial is WARP's entry's
      expect(
        _dialModes(
          _client(),
          _on.copyWith(warp: const WarpSettings(throughWarp: true)),
        ).$1,
        isNull,
      );
      // the hello is split: the decoy needs it whole
      expect(
        _dialModes(
          _client(),
          _on.copyWith(
            fragment: FragmentSettings.defaults.copyWith(enabled: true),
          ),
        ).$1,
        isNull,
      );
    });
  });

  test('Linux, Android and Windows send it; macOS and iOS never do', () {
    for (final TargetPlatform platform in <TargetPlatform>[
      TargetPlatform.linux,
      TargetPlatform.android,
      TargetPlatform.windows,
    ]) {
      debugDefaultTargetPlatformOverride = platform;
      expect(_dialModes(_client(), _on).$1, isNotNull, reason: '$platform');
    }
    for (final TargetPlatform platform in <TargetPlatform>[
      TargetPlatform.macOS,
      TargetPlatform.iOS,
    ]) {
      debugDefaultTargetPlatformOverride = platform;
      expect(_dialModes(_client(), _on), (null, null), reason: '$platform');
      expect(decoySniPlatform, isFalse);
    }
  });

  test('a site is kept as written, an address or junk is refused', () {
    expect(normalizeDecoySite(' WWW.Example.com '), 'www.example.com');
    expect(
      normalizeDecoySite('https://www.example.com/a?b'),
      'www.example.com',
    );
    expect(normalizeDecoySite('example.com:443'), 'example.com');
    for (final String bad in <String>['', 'localhost', '1.2.3.4', 'a b.com']) {
      expect(normalizeDecoySite(bad), isNull, reason: bad);
    }
  });

  test('a kernel older than 4.19 is named, a newer one is not', () {
    expect(
      kernelTooOldForDecoy('Linux 4.14.190-perf+ #1 SMP PREEMPT'),
      '4.14.190-perf+',
    );
    expect(kernelTooOldForDecoy('Linux 3.18.71 #1'), '3.18.71');
    expect(kernelTooOldForDecoy('Linux 4.19.157-perf #1 SMP'), isNull);
    expect(
      kernelTooOldForDecoy('Linux 6.12.69-android16-6-g5fd39602326e #1'),
      isNull,
    );
    expect(kernelTooOldForDecoy('unknown'), isNull);
  });

  test('hops: auto, 1..255, in any digits', () {
    expect(parseDecoyHops('auto'), DecoySniSettings.autoHops);
    expect(parseDecoyHops(' '), DecoySniSettings.autoHops);
    expect(parseDecoyHops('8'), 8);
    expect(parseDecoyHops('۸'), 8);
    expect(parseDecoyHops('٢٥٥'), 255);
    for (final String bad in <String>['0', '256', '-1', 'x']) {
      expect(parseDecoyHops(bad), isNull, reason: bad);
    }
  });

  test('turning it on turns splitting the handshake off, and back', () async {
    final ProviderContainer container = ProviderContainer(
      overrides: <Override>[
        advancedSettingsStoreProvider.overrideWithValue(
          InMemoryAdvancedSettingsStore(),
        ),
      ],
    );
    addTearDown(container.dispose);
    final AdvancedSettingsController controller = container.read(
      advancedSettingsControllerProvider.notifier,
    );
    AdvancedSettings read() =>
        container.read(advancedSettingsControllerProvider);

    await controller.setFragmentEnabled(enabled: true);
    await controller.setDecoySniEnabled(enabled: true);
    expect((read().decoySni.enabled, read().fragment.enabled), (true, false));
    await controller.setFragmentEnabled(enabled: true);
    expect((read().decoySni.enabled, read().fragment.enabled), (false, true));

    expect(await controller.setDecoySite('1.2.3.4'), isFalse);
    expect(await controller.setDecoySite('Www.Example.org'), isTrue);
    expect(await controller.setDecoyHops('300'), isFalse);
    expect(await controller.setDecoyHops('12'), isTrue);
    expect(read().decoySni.site, 'www.example.org');
    expect(read().decoySni.hops, 12);
    // Typed in, the site stops being automatic.
    expect(read().decoySni.auto, isFalse);
    await controller.setDecoySiteAuto(auto: true);
    await controller.setFoundDecoySite('www.bing.com');
    expect(
      (read().decoySni.site, read().decoySni.auto),
      ('www.bing.com', true),
    );
    // Its own menu: Tunnel options' reset and "customised" leave it alone.
    await controller.restoreDefaults();
    expect(read().isDefault, isTrue);
    await controller.setDecoySniEnabled(enabled: true);
    expect(read().isDefault, isTrue);
    await controller.restoreDefaults();
    expect(read().decoySni.enabled, isTrue);
  });

  test('the dial key moves with the decoy, not with an automatic site', () {
    const AdvancedSettings off = AdvancedSettings.defaults;
    final AdvancedSettings on = off.copyWith(
      decoySni: off.decoySni.copyWith(enabled: true),
    );
    expect(dialSettingsKey(off), dialSettingsKey(AdvancedSettings.defaults));
    expect(dialSettingsKey(on), isNot(dialSettingsKey(off)));
    expect(
      dialSettingsKey(off.copyWith(extraHelp: true)),
      isNot(dialSettingsKey(off)),
    );
    final AdvancedSettings found = on.copyWith(
      decoySni: on.decoySni.copyWith(site: 'www.bing.com'),
    );
    expect(dialSettingsKey(found), dialSettingsKey(on));
    final AdvancedSettings typed = found.copyWith(
      decoySni: found.decoySni.copyWith(auto: false),
    );
    expect(
      dialSettingsKey(
        typed.copyWith(
          decoySni: typed.decoySni.copyWith(site: 'www.apple.com'),
        ),
      ),
      isNot(dialSettingsKey(typed)),
    );
    expect(
      dialSettingsKey(off.copyWith(muxEnabled: !off.muxEnabled)),
      isNot(dialSettingsKey(off)),
    );
  });

  test('survives a restart; a value edited by hand falls back', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final SharedPreferences preferences = await SharedPreferences.getInstance();
    final SharedPreferencesAdvancedSettingsStore store =
        SharedPreferencesAdvancedSettingsStore(preferences);
    expect(store.read().decoySni, DecoySniSettings.defaults);

    const DecoySniSettings chosen = DecoySniSettings(
      enabled: true,
      site: 'www.example.org',
      hops: 9,
      auto: false,
    );
    await store.write(AdvancedSettings.defaults.copyWith(decoySni: chosen));
    expect(store.read().decoySni, chosen);

    await preferences.setString('nebula.decoy_sni_site', '1.2.3.4');
    await preferences.setInt('nebula.decoy_sni_hops', 999);
    expect(store.read().decoySni.site, DecoySniSettings.defaults.site);
    expect(store.read().decoySni.hops, DecoySniSettings.autoHops);
  });
}
