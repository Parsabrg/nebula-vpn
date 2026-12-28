import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../features/devices/devices_controller.dart';
import '../diagnostics/debug_log.dart';
import '../settings/advanced_settings_controller.dart';
import '../storage/storage_providers.dart';
import '../xray/local_proxy.dart';
import 'local_site_list.dart';

enum LocalSitesUpdate { idle, running, newest, failed }

/// The list of local sites in use, by its release, and how its last update
/// went.
typedef LocalSitesState = ({String release, LocalSitesUpdate update});

/// Where a newer list is kept: this app's own files, which no other app may
/// write. On Android the plugin takes it from there when the engine starts
/// (Utilities.copyAssets). Null in tests, which must not touch real files.
final localSitesFolderProvider = Provider<Future<Directory?> Function()>(
  (Ref ref) => () async {
    final Map<String, String> env = Platform.environment;
    if (env.containsKey('FLUTTER_TEST')) return null;
    final String? base = Platform.isAndroid
        ? await const MethodChannel('org.nebulavpn/wireguard_tunnel')
              .invokeMethod<String>('listsDirectory')
        : Platform.isWindows
        ? switch (env['LOCALAPPDATA']) {
            final String home => '$home\\NebulaVPN\\lists',
            null => null,
          }
        : switch (env['XDG_DATA_HOME'] ??
              (env['HOME'] == null ? null : '${env['HOME']}/.local/share')) {
            final String home => '$home/nebula-vpn/lists',
            null => null,
          };
    return base == null ? null : Directory(base);
  },
);

final localSitesFetchProvider =
    Provider<
      Future<LocalSites?> Function({
        required String have,
        required String? proxy,
      })
    >((Ref ref) => fetchLocalSites);

final localSitesProvider =
    NotifierProvider<LocalSitesController, LocalSitesState>(
      LocalSitesController.new,
    );

class LocalSitesController extends Notifier<LocalSitesState> {
  static const String _releaseKey = 'nebula.local_sites_release';
  static const String _checkedKey = 'nebula.local_sites_checked';
  static const Duration _every = Duration(days: 7);

  SharedPreferences get _preferences => ref.read(sharedPreferencesProvider);

  @override
  LocalSitesState build() {
    final String? kept = _preferences.getString(_releaseKey);
    return (
      // An app update can bring a newer list than the downloaded one.
      release: kept != null && kept.compareTo(builtInLocalSites) > 0
          ? kept
          : builtInLocalSites,
      update: LocalSitesUpdate.idle,
    );
  }

  /// Once a week, after a connect, and only where the list is used.
  Future<void> updateIfOld() async {
    final int last = _preferences.getInt(_checkedKey) ?? 0;
    final int now = DateTime.now().millisecondsSinceEpoch;
    if (ref.read(advancedSettingsControllerProvider).iranDirect &&
        // A clock that was ahead must not stop it for good.
        (now - last).abs() > _every.inMilliseconds) {
      await update();
    }
  }

  /// Takes a newer list if there is one, through the VPN; used from the next
  /// connect on. Whatever goes wrong, the list in use stays.
  Future<void> update() async {
    if (state.update == LocalSitesUpdate.running) return;
    final DevicesController devices = ref.read(
      devicesControllerProvider.notifier,
    );
    if (!ref.read(devicesControllerProvider).tunnelEstablished) return;
    final Directory? folder = await ref.read(localSitesFolderProvider)();
    if (folder == null || !ref.mounted) return;
    final String have = state.release;
    state = (release: have, update: LocalSitesUpdate.running);
    try {
      final LocalProxy? proxy = devices.measurementRoute?.proxy;
      final LocalSites? newer = await ref.read(localSitesFetchProvider)(
        have: have,
        proxy: proxy == null ? null : httpProxyDirective(proxy),
      );
      if (newer != null) {
        await folder.create(recursive: true);
        final File fresh = File('${folder.path}/geosite.new');
        await fresh.writeAsBytes(newer.file, flush: true);
        await fresh.rename(_file(folder).path);
        await _preferences.setString(_releaseKey, newer.release);
      }
      await _checkedNow();
      if (!ref.mounted) return;
      state = (
        release: newer?.release ?? have,
        update: LocalSitesUpdate.newest,
      );
    } on Object catch (error) {
      appLog('local sites not updated: ${error.runtimeType}');
      // The same list would be refused after every connect, and downloaded
      // whole each time. One that did not arrive is tried again at the next.
      if (error is FormatException) await _checkedNow();
      if (!ref.mounted) return;
      state = (release: have, update: LocalSitesUpdate.failed);
    }
  }

  Future<void> _checkedNow() =>
      _preferences.setInt(_checkedKey, DateTime.now().millisecondsSinceEpoch);

  /// [config] with the downloaded list, before the engine starts with it.
  ///
  /// On Windows and Linux the sites go into the configuration itself, which
  /// the elevated helper already checks; a list file beside the engine would
  /// need a check of its own. Android's plugin takes the file, as a
  /// configuration this long does not fit in what starts a service.
  Future<String> applyTo(String config) async {
    const String name = 'geosite:category-ir';
    if (!config.contains(name)) return config;
    try {
      final Directory? folder = await ref.read(localSitesFolderProvider)();
      if (folder == null) return config;
      final File file = _file(folder);
      if (state.release == builtInLocalSites) {
        if (file.existsSync()) await file.delete();
        return config;
      }
      if (defaultTargetPlatform == TargetPlatform.android) return config;
      final List<String> sites = siteRules(await file.readAsBytes());
      final Map<String, dynamic> made =
          jsonDecode(config) as Map<String, dynamic>;
      final Object? routing = made['routing'];
      final Object? rules = routing is Map ? routing['rules'] : null;
      // In the routing rules only. The DNS block names the list as well, and
      // keeps the built-in one: twice this long, the engine took 1.3 s to
      // start instead of 0.6.
      for (final Object? rule in rules is List ? rules : const <Object?>[]) {
        if (rule is! Map) continue;
        final Object? domains = rule['domain'];
        if (domains is List && domains.contains(name)) {
          rule['domain'] = <Object?>[
            ...domains.where((Object? d) => d != name),
            ...sites,
          ];
        }
      }
      return jsonEncode(made);
    } on Object catch (error) {
      appLog('local sites not used: ${error.runtimeType}');
      return config;
    }
  }

  File _file(Directory folder) => File('${folder.path}/geosite.dat');
}
