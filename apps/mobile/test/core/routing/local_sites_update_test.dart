import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/routing/local_site_list.dart';
import 'package:nebula_mobile/core/routing/local_sites_update.dart';
import 'package:nebula_mobile/core/settings/advanced_settings_controller.dart';
import 'package:nebula_mobile/core/storage/storage_providers.dart';
import 'package:nebula_mobile/features/devices/devices_controller.dart';
import 'package:nebula_mobile/features/devices/devices_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'local_site_list_test.dart' show siteFile;

class _Devices extends DevicesController {
  _Devices({required this.up});

  final bool up;

  @override
  DevicesState build() => DevicesState.initial.copyWith(tunnelEstablished: up);
}

void main() {
  late Directory folder;
  late int asked;
  Future<LocalSites?> Function(String have) answer = (_) async => null;

  setUp(() {
    folder = Directory.systemTemp.createTempSync('nebula-lists-test-');
    asked = 0;
    answer = (_) async =>
        (release: '202701011200', file: localSitesFrom(siteFile()));
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    folder.deleteSync(recursive: true);
  });

  Future<ProviderContainer> start({
    bool up = true,
    Map<String, Object> kept = const <String, Object>{},
  }) async {
    SharedPreferences.setMockInitialValues(kept);
    final ProviderContainer container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(
          await SharedPreferences.getInstance(),
        ),
        devicesControllerProvider.overrideWith(() => _Devices(up: up)),
        localSitesFolderProvider.overrideWithValue(() async => folder),
        localSitesFetchProvider.overrideWithValue(({
          required String have,
          required String? proxy,
        }) {
          asked++;
          return answer(have);
        }),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  File file() => File('${folder.path}/geosite.dat');
  const String config =
      '{"dns":{"servers":[{"domains":["geosite:category-ir"]}]},'
      '"routing":{"rules":[{"domain":["domain:ir","geosite:category-ir"]}]}}';
  List<dynamic> sitesIn(String made) =>
      ((((jsonDecode(made) as Map<String, dynamic>)['routing']
                          as Map<String, dynamic>)['rules']
                      as List<dynamic>)
                  .single
              as Map<String, dynamic>)['domain']
          as List<dynamic>;

  test('a newer list is kept and used from the next connect', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    final ProviderContainer c = await start();
    final LocalSitesController sites = c.read(localSitesProvider.notifier);
    expect(await sites.applyTo(config), config);
    await sites.update();
    expect(c.read(localSitesProvider), (
      release: '202701011200',
      update: LocalSitesUpdate.newest,
    ));
    final String made = await sites.applyTo(config);
    // The DNS block keeps the short name.
    expect(made, contains('{"domains":["geosite:category-ir"]}'));
    final List<dynamic> used = sitesIn(made);
    expect(used, contains('domain:shop.example'));
    expect(used, isNot(contains('geosite:category-ir')));

    // Android's plugin reads the file itself.
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(await sites.applyTo(config), config);
    expect(file().existsSync(), isTrue);
  });

  test('a failed update keeps the list in use', () async {
    final ProviderContainer c = await start();
    answer = (_) async => throw const FormatException('holds google.com');
    await c.read(localSitesProvider.notifier).update();
    expect(c.read(localSitesProvider), (
      release: builtInLocalSites,
      update: LocalSitesUpdate.failed,
    ));
    expect(file().existsSync(), isFalse);
  });

  test('nothing is asked for without the VPN', () async {
    final ProviderContainer c = await start(up: false);
    await c.read(localSitesProvider.notifier).update();
    expect(asked, 0);
  });

  test('once a week, and only where the list is used', () async {
    final ProviderContainer c = await start();
    final LocalSitesController sites = c.read(localSitesProvider.notifier);
    await sites.updateIfOld();
    expect(asked, 0);
    await c
        .read(advancedSettingsControllerProvider.notifier)
        .setIranDirect(enabled: true);
    await sites.updateIfOld();
    await sites.updateIfOld();
    expect(asked, 1);
  });

  test('a refused list is not downloaded again on every connect', () async {
    final ProviderContainer c = await start();
    await c
        .read(advancedSettingsControllerProvider.notifier)
        .setIranDirect(enabled: true);
    final LocalSitesController sites = c.read(localSitesProvider.notifier);
    answer = (_) async => throw const SocketException('no answer');
    await sites.updateIfOld();
    answer = (_) async => throw const FormatException('few sites');
    await sites.updateIfOld();
    await sites.updateIfOld();
    expect(asked, 2);
  });

  test('a newer list built into the app beats a downloaded one', () async {
    file().writeAsBytesSync(<int>[1]);
    final ProviderContainer c = await start(
      kept: <String, Object>{'nebula.local_sites_release': '202601011200'},
    );
    expect(c.read(localSitesProvider).release, builtInLocalSites);
    await c.read(localSitesProvider.notifier).applyTo(config);
    expect(file().existsSync(), isFalse);
  });

  test('a damaged file is not used', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    file().writeAsBytesSync(ascii.encode('broken'));
    final ProviderContainer c = await start(
      kept: <String, Object>{'nebula.local_sites_release': '202701011200'},
    );
    expect(await c.read(localSitesProvider.notifier).applyTo(config), config);
  });
}
