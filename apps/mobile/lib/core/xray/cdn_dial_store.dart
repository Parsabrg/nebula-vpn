import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../servers/server_repository.dart';
import '../storage/storage_providers.dart';
import '../warp/warp_settings.dart';
import 'xray_config.dart';

/// What the app found to work by itself, by network: one filtered on mobile
/// data can be fine at home, and one answer for both was looked for again at
/// every move between them.
class FoundOnNetwork {
  FoundOnNetwork(this._preferences);

  final SharedPreferences _preferences;

  static const String decoySite = 'decoy_site';
  static const String masqueSni = 'masque_sni';

  static String _key(String network, String what) =>
      'nebula.found.$what.$network';

  String? read(String network, String what) =>
      network.isEmpty ? null : _preferences.getString(_key(network, what));

  Future<void> write(String network, String what, String value) async {
    if (network.isNotEmpty) {
      await _preferences.setString(_key(network, what), value);
    }
  }
}

final foundOnNetworkProvider = Provider<FoundOnNetwork>(
  (Ref ref) => FoundOnNetwork(ref.watch(sharedPreferencesProvider)),
);

/// The Cloudflare dial that last carried traffic on a network, tried first
/// there next time; on one not met before, the last that worked anywhere.
class LastCdnDial {
  LastCdnDial(this._preferences);

  final SharedPreferences _preferences;

  static const String _key = 'nebula.cdn_dial';

  /// How long the backup route is started with after it carried a connection
  /// the first one did not: blocks are lifted, and one bad moment is no
  /// reason to leave the first route for good.
  static const Duration keepBackupFor = Duration(days: 1);

  /// With [direct], a server that can also be dialled by itself, what works
  /// is kept for that server alone, as a network that blocks one address lets
  /// another through; a network not met before starts with the route the
  /// administrator put first, and so does every one after that changes.
  CdnDial? read(String network, {DirectRoute? direct}) {
    if (direct == null) {
      return _named(
        _preferences.getString('$_key.$network') ??
            _preferences.getString(_key),
      );
    }
    final List<String> kept =
        (_preferences.getString('$_key.$network.${direct.address}') ?? '')
            .split(' ');
    if (kept.length != 3 || kept[1] != _order(direct)) {
      return null;
    }
    final CdnDial? dial = _named(kept[0]);
    final bool backup = (dial == CdnDial.direct) != direct.first;
    final int age =
        DateTime.now().millisecondsSinceEpoch - (int.tryParse(kept[2]) ?? 0);
    return backup && age > keepBackupFor.inMilliseconds ? null : dial;
  }

  Future<void> write(
    String network,
    CdnDial dial, {
    DirectRoute? direct,
  }) async {
    if (direct != null) {
      // Not when it is kept already: the time is when it was found.
      if (read(network, direct: direct) != dial) {
        await _preferences.setString(
          '$_key.$network.${direct.address}',
          '${dial.name} ${_order(direct)} '
              '${DateTime.now().millisecondsSinceEpoch}',
        );
      }
      return;
    }
    await _preferences.setString(_key, dial.name);
    await _preferences.setString('$_key.$network', dial.name);
  }

  static String _order(DirectRoute direct) =>
      direct.first ? 'direct-first' : 'cdn-first';

  static CdnDial? _named(String? name) =>
      CdnDial.values.where((CdnDial d) => d.name == name).firstOrNull;
}

final lastCdnDialProvider = Provider<LastCdnDial>(
  (Ref ref) => LastCdnDial(ref.watch(sharedPreferencesProvider)),
);

/// Whether this device has a global IPv6 address (2000::/3) outside a VPN's
/// own interface, so an IPv6 dial can go anywhere at all.
final deviceHasIpv6Provider = Provider<Future<bool> Function()>(
  (Ref ref) => () async {
    try {
      final List<NetworkInterface> interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv6,
      );
      return interfaces.any(
        (NetworkInterface i) =>
            !i.name.startsWith('tun') &&
            i.name != 'Nebula' &&
            i.addresses.any(
              (InternetAddress a) => (a.rawAddress[0] & 0xE0) == 0x20,
            ),
      );
    } on Object {
      return false;
    }
  },
);

/// The IPv6 address of a name, or null when it has none.
final ipv6LookupProvider = Provider<Future<String?> Function(String host)>(
  (Ref ref) => (String host) async {
    try {
      final List<InternetAddress> found = await InternetAddress.lookup(
        host,
        type: InternetAddressType.IPv6,
      ).timeout(const Duration(seconds: 2));
      return found.firstOrNull?.address;
    } on Exception {
      return null;
    }
  },
);

/// The WARP route that last carried data, by network, tried first there
/// when WARP is automatic.
class LastWarpRoute {
  LastWarpRoute(this._preferences);

  final SharedPreferences _preferences;

  static String _key(String network) => 'nebula.warp_route.$network';

  WarpRoute? read(String network) {
    final String? name = _preferences.getString(_key(network));
    return WarpRoute.values.where((WarpRoute r) => r.name == name).firstOrNull;
  }

  /// Whether Xray carried nothing on [network] since Aether over HTTP/2
  /// last won there, so it is not put first again (warpRouteOrder).
  bool xrayFailedAfter(String network) =>
      _preferences.getBool('${_key(network)}.xray_failed') ?? false;

  Future<void> write(
    String network,
    WarpRoute route, {
    bool xrayFailed = false,
  }) async {
    await _preferences.setString(_key(network), route.name);
    await _preferences.setBool('${_key(network)}.xray_failed', xrayFailed);
  }
}

final lastWarpRouteProvider = Provider<LastWarpRoute>(
  (Ref ref) => LastWarpRoute(ref.watch(sharedPreferencesProvider)),
);
