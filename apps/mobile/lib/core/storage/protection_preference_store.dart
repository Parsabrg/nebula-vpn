import 'package:shared_preferences/shared_preferences.dart';

/// The protection settings, as one value.
///
/// Together rather than as two independent flags because the settings screen
/// reads and writes them as a pair, and a single immutable value means a
/// widget cannot observe one of them mid-write and render a half-applied
/// state.
class ProtectionPreferences {
  const ProtectionPreferences({
    required this.connectOnLaunch,
    required this.notificationSpeed,
    required this.bypassLocalNetwork,
    this.reconnectAfterRestart = false,
    this.otherApps = false,
    this.blockWhenVpnDrops = false,
    this.hideFromScreenshots = false,
    this.appLock = false,
  });

  /// Reconnect to the last used server when the app starts.
  final bool connectOnLaunch;

  /// Show the live download and upload speed in the tunnel's notification.
  ///
  /// Not whether there is a notification at all: Android requires one for
  /// as long as a VPN runs, so a switch that claimed to hide it could never
  /// have worked -- and the one that sat here did nothing. The stored key is
  /// the old one, so a person who turned that off keeps a quiet notification.
  final bool notificationSpeed;

  /// Leave the local network reachable while the tunnel is up -- a printer, a
  /// NAS, a router's admin page.
  ///
  /// Off by default, and deliberately. On means the tunnel does not claim the
  /// private ranges, and anything that can be reached at one of those
  /// addresses is then reached directly. That is almost always a machine in
  /// the same room, but "almost always" is not the default this app should
  /// pick for somebody whose threat model is their network operator.
  final bool bypassLocalNetwork;

  /// Bring a tunnel that was up back after the phone restarts or the app is
  /// updated. Read by the Android side as well as here (RestartReceiver), so
  /// the stored key is part of that contract.
  ///
  /// Off by default: the restored tunnel starts before the app does, with
  /// the config it had, and nothing checks it carries traffic -- on a route
  /// that had stopped working it read connected and carried nothing
  ///. On only as somebody's choice.
  final bool reconnectAfterRestart;

  /// Android: other apps (automation) may connect and disconnect.
  final bool otherApps;

  /// Windows and Linux: while connected, nothing leaves except through the
  /// tunnel, to the VPN server or on the local network -- and if the tunnel
  /// dies, that holds until it reconnects or the person disconnects. Android
  /// has the system's own (Always-on VPN), which the app links to instead.
  ///
  /// Off by default: with it on, a VPN that cannot connect means no internet
  /// at all, Iranian sites included, and that has to be a choice.
  final bool blockWhenVpnDrops;

  /// Android: the whole app stays out of screenshots, screen recordings and
  /// the recent-apps preview. Off by default: a screenshot is how most people
  /// report a problem.
  final bool hideFromScreenshots;

  /// Android: opening the app asks for the phone's own unlock. Not in the
  /// settings backup: it belongs to this phone.
  final bool appLock;

  /// Both on. The design draws both toggles on, and both are the safer
  /// default: a VPN that reconnects itself and says so in the shade is
  /// harder to be wrong about than one that quietly does neither.
  static const ProtectionPreferences defaults = ProtectionPreferences(
    connectOnLaunch: true,
    notificationSpeed: true,
    bypassLocalNetwork: false,
  );

  ProtectionPreferences copyWith({
    bool? connectOnLaunch,
    bool? notificationSpeed,
    bool? bypassLocalNetwork,
    bool? reconnectAfterRestart,
    bool? otherApps,
    bool? blockWhenVpnDrops,
    bool? hideFromScreenshots,
    bool? appLock,
  }) {
    return ProtectionPreferences(
      connectOnLaunch: connectOnLaunch ?? this.connectOnLaunch,
      notificationSpeed: notificationSpeed ?? this.notificationSpeed,
      bypassLocalNetwork: bypassLocalNetwork ?? this.bypassLocalNetwork,
      reconnectAfterRestart:
          reconnectAfterRestart ?? this.reconnectAfterRestart,
      otherApps: otherApps ?? this.otherApps,
      blockWhenVpnDrops: blockWhenVpnDrops ?? this.blockWhenVpnDrops,
      hideFromScreenshots: hideFromScreenshots ?? this.hideFromScreenshots,
      appLock: appLock ?? this.appLock,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is ProtectionPreferences &&
        other.connectOnLaunch == connectOnLaunch &&
        other.notificationSpeed == notificationSpeed &&
        other.bypassLocalNetwork == bypassLocalNetwork &&
        other.reconnectAfterRestart == reconnectAfterRestart &&
        other.otherApps == otherApps &&
        other.blockWhenVpnDrops == blockWhenVpnDrops &&
        other.hideFromScreenshots == hideFromScreenshots &&
        other.appLock == appLock;
  }

  @override
  int get hashCode => Object.hash(
    connectOnLaunch,
    notificationSpeed,
    bypassLocalNetwork,
    reconnectAfterRestart,
    otherApps,
    blockWhenVpnDrops,
    hideFromScreenshots,
    appLock,
  );
}

abstract interface class ProtectionPreferenceStore {
  ProtectionPreferences read();
  Future<void> write(ProtectionPreferences preferences);
}

class SharedPreferencesProtectionStore implements ProtectionPreferenceStore {
  SharedPreferencesProtectionStore(this._preferences);

  static const String _connectKey = 'nebula.connect_on_launch';
  // Named for the switch this replaced; kept so its setting carries over.
  static const String _notificationKey = 'nebula.tunnel_notification';
  static const String _bypassLocalKey = 'nebula.bypass_local_network';
  // Also read natively by RestartReceiver as `flutter.` + this key.
  static const String _reconnectKey = 'nebula.reconnect_after_restart';
  // Also read natively by MainActivity, the same way.
  static const String _otherAppsKey = 'nebula.other_apps';
  static const String _blockWhenVpnDropsKey = 'nebula.block_when_vpn_drops';
  static const String _hideKey = 'nebula.hide_from_screenshots';
  static const String _lockKey = 'nebula.app_lock';

  final SharedPreferences _preferences;

  @override
  ProtectionPreferences read() {
    // A missing key means never set, which must read as the default rather
    // than as false -- `getBool` returning null is not the user turning
    // something off.
    return ProtectionPreferences(
      connectOnLaunch:
          _preferences.getBool(_connectKey) ??
          ProtectionPreferences.defaults.connectOnLaunch,
      notificationSpeed:
          _preferences.getBool(_notificationKey) ??
          ProtectionPreferences.defaults.notificationSpeed,
      bypassLocalNetwork:
          _preferences.getBool(_bypassLocalKey) ??
          ProtectionPreferences.defaults.bypassLocalNetwork,
      reconnectAfterRestart:
          _preferences.getBool(_reconnectKey) ??
          ProtectionPreferences.defaults.reconnectAfterRestart,
      otherApps: _preferences.getBool(_otherAppsKey) ?? false,
      blockWhenVpnDrops: _preferences.getBool(_blockWhenVpnDropsKey) ?? false,
      hideFromScreenshots: _preferences.getBool(_hideKey) ?? false,
      appLock: _preferences.getBool(_lockKey) ?? false,
    );
  }

  @override
  Future<void> write(ProtectionPreferences preferences) async {
    await _preferences.setBool(_connectKey, preferences.connectOnLaunch);
    await _preferences.setBool(_notificationKey, preferences.notificationSpeed);
    await _preferences.setBool(_bypassLocalKey, preferences.bypassLocalNetwork);
    await _preferences.setBool(
      _reconnectKey,
      preferences.reconnectAfterRestart,
    );
    await _preferences.setBool(
      _blockWhenVpnDropsKey,
      preferences.blockWhenVpnDrops,
    );
    await _preferences.setBool(_otherAppsKey, preferences.otherApps);
    await _preferences.setBool(_hideKey, preferences.hideFromScreenshots);
    await _preferences.setBool(_lockKey, preferences.appLock);
  }
}

/// In-memory fake for tests.
class InMemoryProtectionStore implements ProtectionPreferenceStore {
  ProtectionPreferences _preferences = ProtectionPreferences.defaults;

  @override
  ProtectionPreferences read() => _preferences;

  @override
  Future<void> write(ProtectionPreferences preferences) async {
    _preferences = preferences;
  }
}
