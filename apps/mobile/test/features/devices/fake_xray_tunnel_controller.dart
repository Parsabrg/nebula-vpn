import 'dart:async';

import 'package:nebula_mobile/core/tunnel/kill_switch_block.dart';
import 'package:nebula_mobile/core/tunnel/tunnel_traffic.dart';
import 'package:nebula_mobile/core/wireguard/tunnel_controller.dart';
import 'package:nebula_mobile/core/xray/xray_tunnel_controller.dart';

import 'fake_tunnel_controller.dart';

class FakeXrayTunnelController implements XrayTunnelController {
  bool permissionGranted = true;
  Object? connectError;

  int requestPermissionCalls = 0;

  /// Called as each connect starts, to see what had happened by then.
  void Function()? onConnect;
  int connectCalls = 0;
  int disconnectCalls = 0;
  int abandonCalls = 0;
  String? lastConnectConfig;

  /// Broadcast, like the real one: the screen subscribes and
  /// unsubscribes as it is shown and hidden.
  final StreamController<TunnelTraffic> trafficController =
      StreamController<TunnelTraffic>.broadcast();

  List<String> lastExcludedPackages = const <String>[];

  bool? lastKillSwitch;
  List<String>? lastRoutes;
  String? lastSessionName;
  bool? lastNotificationShowsSpeed;
  String? lastDisconnectLabel;
  bool? lastProxyOnly;

  @override
  Future<bool> requestPermission() async {
    requestPermissionCalls++;
    return permissionGranted;
  }

  @override
  Future<void> connect(
    String xrayConfigJson, {
    List<String> excludedPackages = const <String>[],
    List<String>? routes,
    String sessionName = 'Nebula',
    bool notificationShowsSpeed = true,
    String disconnectLabel = 'Disconnect',
    bool proxyOnly = false,
    bool killSwitch = false,
  }) async {
    connectCalls++;
    onConnect?.call();
    lastConnectConfig = xrayConfigJson;
    lastExcludedPackages = excludedPackages;
    lastKillSwitch = killSwitch;
    lastRoutes = routes;
    lastSessionName = sessionName;
    lastNotificationShowsSpeed = notificationShowsSpeed;
    lastDisconnectLabel = disconnectLabel;
    lastProxyOnly = proxyOnly;
    final Object? error = connectError;
    if (error != null) {
      throw error;
    }
    if (engineAliveAfterConnect case final bool alive) {
      engineAlive = alive;
    }
    sharedVpn?.vpnOwner = VpnOwner.own;
    if (block case final KillSwitchBlock block) {
      blocking = killSwitch;
      await block.release();
    }
  }

  /// Set, this engine's sessions hand their block over as the desktop ones
  /// do, and [heldEnded] counts the ones given up since.
  KillSwitchBlock? block;
  int heldEnded = 0;

  /// What the held block lets out now.
  List<String> allowed = const <String>[];

  /// The WireGuard fake whose VPN this engine's connect raises, when a test
  /// needs the two to agree -- on a device both run in the same VpnService.
  FakeTunnelController? sharedVpn;

  /// What [engineAlive] becomes each time a connect succeeds: an engine
  /// that comes back when it is restarted.
  bool? engineAliveAfterConnect;

  /// Holds [disconnect] until completed: an engine slow to stop.
  Completer<void>? disconnectGate;

  /// Whether this engine takes another config while it runs.
  bool swaps = false;
  int swapCalls = 0;

  @override
  Future<bool> swapConfig(String xrayConfigJson) async {
    swapCalls++;
    if (swaps) {
      lastConnectConfig = xrayConfigJson;
    }
    return swaps;
  }

  @override
  void abandonStart() => abandonCalls++;

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
    await disconnectGate?.future;
    if (blocking && (block?.keep ?? false)) {
      await block!.hand(_FakeHeldSession(this));
    }
    blocking = false;
  }

  /// The desktop kill switch's block outliving its tunnel; [disconnect]
  /// lifts it, as the helper does.
  bool blocking = false;

  @override
  Future<bool> stillBlocking() async => blocking;

  int attachCalls = 0;

  @override
  Future<void> attach() async {
    attachCalls++;
  }

  List<String> logLines = const <String>[];
  int clearLogCalls = 0;
  Object? logsError;

  @override
  Future<List<String>> logs() async {
    final Object? error = logsError;
    if (error != null) {
      throw error;
    }
    return logLines;
  }

  @override
  Future<int?> measureDelay(String config, {required String url}) async {
    measuredConfigs.add(config);
    await measureGate?.future;
    await holdFor?.call(config);
    return delayFor(config);
  }

  /// Null: no download measured unless a test sets this.
  double? Function(String config) downloadFor = (String _) => null;
  final List<String> downloadConfigs = <String>[];

  @override
  Future<double?> measureDownload(String config, {required String url}) async {
    if (url.endsWith('bytes=1000')) {
      // Fastest asking which ones answer: 1 KB in [delayFor] milliseconds.
      final int? ms = await measureDelay(config, url: url);
      return ms == null || ms < 0 ? -1 : 8 / ms;
    }
    if (url.contains('youtube.com')) {
      await holdSiteFor?.call(config);
      return opensSitesFor(config) ? 1 : -1;
    }
    downloadConfigs.add(config);
    await holdDownloadFor?.call(config);
    return downloadFor(config);
  }

  /// Holds every delay test open until completed.
  Completer<void>? measureGate;

  /// Whether a site blocked in many places opens through it.
  bool Function(String config) opensSitesFor = (String _) => true;

  /// Holds that site's answer through one config for as long as this takes.
  Future<void>? Function(String config)? holdSiteFor;

  /// Holds the download of one config open for as long as this takes.
  Future<void>? Function(String config)? holdDownloadFor;

  /// Holds the delay test of one config open for as long as this takes.
  Future<void>? Function(String config)? holdFor;

  /// Every config the delay test was run on, in order.
  final List<String> measuredConfigs = <String>[];

  /// What a delay test answers for a config: milliseconds, negative for a
  /// failure, null where the platform cannot measure.
  int? Function(String config) delayFor = (String _) => 120;

  @override
  Future<bool> clearLogs() async {
    clearLogCalls++;
    logLines = const <String>[];
    return true;
  }

  @override
  Stream<TunnelTraffic> get traffic => trafficController.stream;

  /// Whether the engine process is running. Null by default: unknown, which
  /// the tunnel watch never acts on.
  bool? engineAlive;

  @override
  Future<bool?> engineRunning() async => engineAlive;

  /// Whether the helper is starting a dead engine again.
  bool restarting = false;
  int forbidRestartCalls = 0;

  @override
  Future<bool> engineRestarting() async => restarting;

  @override
  Future<void> forbidRestart() async => forbidRestartCalls++;
}

class _FakeHeldSession implements HeldSession {
  _FakeHeldSession(this._of);

  final FakeXrayTunnelController _of;

  @override
  Future<void> allow(List<String> addresses, {bool dns = false}) async =>
      _of.allowed = addresses;

  @override
  Future<bool> end() async {
    _of.heldEnded++;
    return true;
  }
}
