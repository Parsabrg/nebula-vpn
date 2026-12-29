import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/account/account_repository.dart';
import '../../core/auth/auth_notifier.dart';
import '../../core/auth/auth_state.dart';
import '../../core/diagnostics/debug_log.dart';
import '../../core/diagnostics/server_reach.dart';
import '../../core/free/free_mode.dart';
import '../../core/network/api_client.dart';
import '../../core/network/api_exception.dart';
import '../../core/network/api_route_sync.dart';
import '../../core/network/dns_tunnel_engine.dart';
import '../../core/network/dns_tunnel_resolvers.dart';
import '../../core/network/dns_tunnel_sync.dart';
import '../../core/network/error_copy.dart';
import '../../core/network/network_guard.dart';
import '../../core/routing/local_sites_update.dart';
import '../../core/routing/tunnel_routes.dart';
import '../../core/servers/server_latency.dart';
import '../../core/servers/server_repository.dart';
import '../../core/servers/wireguard_link.dart';
import '../../core/settings/advanced_settings_controller.dart';
import '../../core/settings/locale_controller.dart';
import '../../core/settings/protection_controller.dart';
import '../../core/split_tunnel/split_tunnel_controller.dart';
import '../../core/storage/advanced_settings_store.dart';
import '../../core/storage/connection_record_store.dart';
import '../../core/storage/protection_preference_store.dart';
import '../../core/storage/protocol_history_store.dart';
import '../../core/storage/selection_store.dart';
import '../../core/storage/storage_providers.dart';
import '../../core/storage/wireguard_key_store.dart';
import '../../core/storage/wireguard_peer_store.dart';
import '../../core/storage/xray_credential_store.dart';
import '../../core/tunnel/kill_switch_block.dart';
import '../../core/tunnel/tunnel_health.dart';
import '../../core/tunnel/tunnel_traffic.dart';
import '../../core/warp/warp_settings.dart';
import '../../core/warp/warp_xray.dart';
import '../../core/wireguard/native_tunnel_channel.dart';
import '../../core/wireguard/tunnel_controller.dart';
import '../../core/wireguard/wireguard_config.dart';
import '../../core/wireguard/wireguard_keys.dart';
import '../../core/xray/cdn_dial_store.dart';
import '../../core/xray/ech_source.dart';
import '../../core/xray/local_proxy.dart';
import '../../core/xray/windows_tunnel_config.dart'
    show kWarpGatewayIpv4, resolveServerAddress;
import '../../core/xray/xray_config.dart';
import '../../core/xray/xray_tunnel_controller.dart';
import '../../l10n/app_localizations.dart';
import 'devices_state.dart';
import 'fastest.dart';
import 'profile_order.dart';
import 'profile_quality.dart';

part 'devices_controller_connecting.dart';
part 'devices_controller_credentials.dart';
part 'devices_controller_health.dart';
part 'devices_controller_speed.dart';

/// This app's server-side WireGuard protocol code -- every other protocol
/// code (`"vless"`, `"hysteria2"`, ...) is Xray-engine per the server's own
/// `code_engine_pair` CHECK constraint, so anything that isn't this one
/// routes through the Xray path rather than needing a per-protocol branch
/// here for every new transport.
const String wireguardProtocolCode = 'wireguard';

/// How many settle steps a new WireGuard tunnel gets to complete a
/// handshake: 75 at the default 200 ms is 15 seconds, the first attempt and
/// two retries.
const int _handshakeWaitSteps = 75;

const WireGuardKeyGenerator _keyGenerator = WireGuardKeyGenerator();

String _inboundOf(String profileCode) => profileCode.endsWith('-adblock')
    ? profileCode.substring(0, profileCode.length - '-adblock'.length)
    : profileCode;

/// Once something moved data but failed the whole check, this many protocols
/// on a server are enough before settling for it. Two, where they show it is
/// the server's own line and not the way to it ([_Connecting._halfEverywhere]).
const int _triesWithFallback = 4;

/// How many names per server the closing message spells out.
const int _namedTries = 6;

/// How long Automatic waits for the protocol test it runs when nothing on
/// the server has been measured yet; the ranking uses what landed by then.
const Duration _preConnectTestBudget = Duration(seconds: 8);

/// How much longer it waits once one protocol has answered: long enough for
/// a quicker one started with it, without waiting for one that never will.
const Duration _firstAnswerGrace = Duration(milliseconds: 700);

/// How long a protocol test still says something about the network it was
/// taken on. Not longer: a line is another one in the evening. Before that,
/// the protocol it put first not getting through ends it.
const Duration _testHolds = Duration(hours: 6);

/// Fastest's comparison: how long an answer is waited for, and for more after
/// the first; how many kinds of protocol and downloads, and how long those get; and how many links of
/// one group of the device's own are asked.
const Duration _answerBudget = Duration(seconds: 6);
const Duration _answerGrace = Duration(milliseconds: 1000);
const int _comparedKinds = 4;
const int _comparedDownloads = 6;
const int _comparedOwn = 3;

/// What is downloaded to read the speed in use: more than for the comparison,
/// as after an idle minute the first half a megabyte is mostly setting up,
/// and read a good line as slow.
const int _inUseBytes = 2000000;
const Duration _downloadBudget = Duration(seconds: 8);
const int _comparedOfOneGroup = 24;

/// The test Automatic runs before it connects: ended once enough is known.
/// Ended, it asks for no more keys, starts no more tests and records nothing.
class _PreConnectTest {
  _PreConnectTest(this.url);

  /// What it asks for: [_protocolTestUrl], or next to nothing where that
  /// would be the person's mobile data.
  final String url;
  bool ended = false;
  void Function()? onAnswer;
}

/// The counters when this device last received anything over the tunnel.
typedef TrafficMark = ({int rx, int tx, DateTime at});

/// Whether apps are sending into the tunnel and getting nothing back: at
/// least 4 KB sent since anything was last received, 15 s ago or more. How a
/// route that throttles bigger transfers looks between the minute checks --
/// direct to Germany from Iran answered small requests and then stalled
/// pages and video.
bool trafficStalled(TunnelTraffic reading, TrafficMark? last, DateTime now) {
  if (last == null || reading.rxBytes > last.rx) {
    return false;
  }
  return reading.txBytes - last.tx >= 4096 &&
      now.difference(last.at) >= const Duration(seconds: 15);
}

/// A failed probe this slow timed out rather than being refused.
const Duration _probeGaveUp = Duration(seconds: 6);

/// How long the second, confirming request through a new tunnel may take.
const Duration _confirmWithin = Duration(milliseconds: 3500);

/// A probe's own deadline ([answersThroughSocks]); the DNS tunnel's
/// confirming request may take all of it.
const Duration _probeTimeout = Duration(seconds: 8);

/// Where the per-protocol test sends its request: v2ray's own default, a
/// tiny empty answer from a host that is reachable wherever the tunnel is.
const String _delayProbeUrl = 'https://$trafficCheckHost/generate_204';

/// What the per-protocol test fetches: 128 KB, read to the end. A delay to
/// the tiny URL above read as working on routes that answer small requests
/// and stall anything bigger; the delay shown is still
/// the time to the first answer.
const String _protocolTestUrl =
    'https://speed.cloudflare.com/__down?bytes=$dataProbeBytes';

/// What Fastest fetches through each protocol it compares: enough to tell a
/// slowed route from a quick one, little enough for several at once.
const int _compareBytes = 500000;
const String _compareUrl =
    'https://speed.cloudflare.com/__down?bytes=$_compareBytes';

/// What it asks first, 1 KB, to see which ones answer. Not the delay test,
/// which asks twice with two seconds between: a route that goes quiet after
/// the first request shows it in the download that follows here.
const String _answerUrl = 'https://speed.cloudflare.com/__down?bytes=1000';

/// A small file of a site that is blocked in many places, asked for through
/// each server compared: one inside such a place is near and quick, and does
/// not open it. Waited for this long once the downloads are done.
const String _siteUrl = 'https://www.youtube.com/robots.txt';
const Duration _siteGrace = Duration(milliseconds: 1500);

/// How long the quickest one remembered has to answer before a connect.
const Duration _stillAnswersWithin = Duration(milliseconds: 1500);

/// 10 MB, more than ten seconds of most lines in Iran: the speed test
/// reads what arrives in ten seconds.
const String _speedProbeUrl =
    'https://speed.cloudflare.com/__down?bytes=10000000';

/// Null is a platform with no way to measure; it reads as unreachable,
/// which is what the person can act on.
ProtocolDelay _delayFrom(int? milliseconds) =>
    milliseconds != null && milliseconds >= 0
    ? ProtocolDelay.measured(milliseconds)
    : const ProtocolDelay.failed();

/// Fields and the shared plumbing; the four concerns are mixins in the
/// part files, so each reads on its own.
abstract class _DevicesCore extends Notifier<DevicesState> {
  /// Time since Connect was pressed, for [_mark].
  final Stopwatch _connectClock = Stopwatch();

  /// One step of a connect in the system log, with the time since the
  /// tap: `adb logcat -s flutter` shows where a slow connect spends it.
  /// Names and timings only, never an address or a credential.
  void _mark(String step) {
    final String line =
        'nebula-connect +${_connectClock.elapsedMilliseconds} ms $step';
    debugPrint(line);
    appLogToFile(line);
  }

  /// Test builds: each change of what the connect screen shows.
  @override
  set state(DevicesState value) {
    if ((kDebugLogs || keepsAppLog) && stateOrNull != null) {
      final DevicesState was = state;
      final String now = _summary(value);
      if (_summary(was) != now) appLog('state $now');
    }
    super.state = value;
  }

  static String _summary(DevicesState s) =>
      'server=${s.selectedServerCode} profile=${s.selectedProfileCode} '
      'connected=${s.connectedServerCode}/${s.activeProfileCode} '
      'tunnel=${s.tunnelEstablished} submitting=${s.isSubmitting} '
      'load=${s.loadStatus.name}'
      '${s.actionErrorMessage == null ? '' : ' error="${s.actionErrorMessage}"'}'
      '${s.loadErrorMessage == null ? '' : ' loadError="${s.loadErrorMessage}"'}';

  late ServerRepository _repository;

  late WireGuardKeyStore _keyStore;

  late TunnelController _tunnel;

  late XrayTunnelController _xrayTunnel;

  late KillSwitchBlock _block;

  late SelectionStore _selections;

  late ConnectionRecordStore _records;

  /// Checks, while a tunnel is reported up, that Android still lists one.
  Timer? _tunnelWatch;

  Timer? _accessWatch;

  Timer? _trafficWatch;

  Timer? _trafficSoon;

  /// When the speed in use is next compared with the one measured, whether
  /// that is due, and what it was the first time when that was slow. See
  /// _checkSpeed.
  Timer? _speedSoon;
  bool _speedDue = false;
  double? _slowOnce;

  /// The tunnel's byte counters while connected. See _watchStall.
  StreamSubscription<TunnelTraffic>? _stallReadings;
  Timer? _stallPoll;

  /// The DNS tunnel client's loopback port, from the last connect over it.
  int? _dnsTunnelPort;
  TrafficMark? _lastReceived;
  DateTime _lastStallCheck = DateTime.fromMillisecondsSinceEpoch(0);

  bool _checkingTraffic = false;

  bool _checkingAccess = false;

  // Connect attempts, numbered so Cancel can tell the one in flight to stand
  // down. [_liveAttempt] is zero when none is in flight or it was cancelled;
  // [_attemptRun] completes when the latest attempt, undo included, is done.
  int _attemptCounter = 0;

  int _liveAttempt = 0;

  Future<void>? _attemptRun;

  // The record write in progress, so a baseline noted a moment after a
  // connect lands in the record rather than before it.
  Future<void>? _recordWriting;

  /// The device the running connection was made for, kept so a tunnel that
  /// ends on its own can be revoked without reaching back into storage.
  String? _connectedDeviceId;

  int _tunnelMissingReadings = 0;

  /// Consecutive watch readings in which the interface was up but the engine
  /// behind it was dead. See _checkEngine.
  int _engineDeadReadings = 0;

  /// Consecutive requests that did not come back through an Xray or
  /// Hysteria2 tunnel. See _checkTraffic.
  int _trafficFailedReadings = 0;

  /// When the tunnel stopped answering, with a network present. The screen
  /// says so plainly once this is [silentAfterProvider] old. See
  /// _checkTraffic.
  DateTime? _failingSince;

  /// When a traffic reading last went unanswered.
  DateTime? _lastFailedAt;

  /// While Automatic is choosing a protocol: only then does a connect wait
  /// for real data to move before it counts (see _tunnelCarriesTraffic).
  bool _choosingAutomatically = false;

  /// While Automatic is choosing: the first protocol that moved Cloudflare's
  /// data but not YouTube's page. A server whose own exit cannot reach
  /// YouTube (one inside Iran) fails the full check on every protocol; this
  /// is the one Automatic settles on then, instead of "nothing worked".
  String? _dataOnlyProfile;

  /// The protocols of each server that moved data but failed the whole check
  /// on this connect; [_dataOnlyProfile] is the first on the server tried.
  final Map<String, Set<String>> _halfPassed = <String, Set<String>>{};

  /// The network of this connect ([_networkName]); '' when unknown.
  String _network = '';

  /// Protocols the last test had no key for (the server out of reach, or
  /// "too many attempts"): shown as failed, and not tested at all.
  final Set<String> _withoutKey = <String>{};

  /// Where and when the results in [DevicesState.protocolDelays] were taken.
  ({String network, DateTime at})? _testTaken;

  /// When Fastest last compared speeds, and where.
  ({String network, DateTime at})? _comparedAt;

  /// Makes the last protocol test this much older.
  @visibleForTesting
  void ageProtocolTest(Duration by) {
    final ({String network, DateTime at})? taken = _testTaken;
    if (taken != null) {
      _testTaken = (network: taken.network, at: taken.at.subtract(by));
      unawaited(_keepTest());
    }
  }

  /// [serverCode] as the protocol record names it: one record for each
  /// network, as what gets through at home may be blocked on mobile data.
  String _onNetwork(String serverCode, [String? network]) {
    final String on = network ?? _network;
    return on.isEmpty ? serverCode : '$on|$serverCode';
  }

  /// Which network this device is on, for remembering what works there:
  /// Wi-Fi or a computer's line by its local range, mobile data by its
  /// operator. Never sent anywhere. '' when it cannot be told.
  Future<String> _networkName() async {
    final String key = await _networkKey();
    if (!DnsTunnelResolvers.unmetered(key)) {
      return key;
    }
    return '$key ${await localRange(wifiOnly: key == 'wifi')}'.trim();
  }

  /// Puts the sites and names the app found on this network back in use,
  /// where they are its own to choose.
  Future<void> _takeWhatWorkedHere() async {
    if (_testedWarp != null) {
      return;
    }
    try {
      final FoundOnNetwork found = ref.read(foundOnNetworkProvider);
      final AdvancedSettings settings = ref.read(
        advancedSettingsControllerProvider,
      );
      final AdvancedSettingsController controller = ref.read(
        advancedSettingsControllerProvider.notifier,
      );
      final String? site = found.read(_network, FoundOnNetwork.decoySite);
      if (settings.decoySni.auto &&
          site != null &&
          site != settings.decoySni.site) {
        await controller.setFoundDecoySite(site);
      }
      final String? sni = found.read(_network, FoundOnNetwork.masqueSni);
      if (settings.warp.masqueSniAuto &&
          sni != null &&
          sni != settings.warp.masqueSni) {
        await controller.setWarp(settings.warp.copyWith(masqueSni: sni));
      }
    } catch (_) {
      // The last found anywhere stays in use, and is tested as always.
    }
  }

  /// Remembers [value] as what worked on this network.
  Future<void> _found(String what, String value) async {
    if (_testedWarp != null) {
      return;
    }
    try {
      await ref.read(foundOnNetworkProvider).write(_network, what, value);
    } catch (_) {
      // Found again next time.
    }
  }

  /// Not this person's mobile data, as far as can be told.
  bool get _onUnmetered =>
      DnsTunnelResolvers.unmetered(_network.split(' ').first);

  Future<String> _networkKey();

  /// The ways automatic WARP tried in this connect, as warpRouteLabel names them.
  final Set<String> _warpTried = <String>{};

  /// The one WARP route being tested (see [tryWarpRoute]): the connect runs
  /// it alone, and nothing it finds or ends in is remembered.
  WarpRoute? _testedWarp;

  /// The server name that test is using, in place of the saved one.
  String? _testSni;

  /// The person, not the time limit, ended the test's connect.
  bool _testStopped = false;

  /// The last traffic check got answers and then failed on real data: the
  /// route gets through, something after the handshake is cut. For WARP
  /// the server name is the likelier cause than the carrier.
  bool _lastCheckAnsweredThenStalled = false;

  /// The local proxy of the tunnel this app last started, which the traffic
  /// check asks through. Null for one picked back up after a restart.
  LocalProxy? _tunnelProxy;

  /// Stops calling [_checkTrafficOnResume] when the app is opened again.
  void Function()? _stopResumeWatch;

  @override
  bool updateShouldNotify(DevicesState previous, DevicesState next) {
    assert(
      next.brokenInvariant == null,
      'DevicesState: ${next.brokenInvariant}',
    );
    return super.updateShouldNotify(previous, next);
  }

  @override
  DevicesState build() {
    _repository = ref.watch(serverRepositoryProvider);
    _keyStore = ref.watch(wireGuardKeyStoreProvider);
    _tunnel = ref.watch(tunnelControllerProvider);
    _xrayTunnel = ref.watch(xrayTunnelControllerProvider);
    _block = ref.watch(killSwitchBlockProvider);
    _selections = ref.watch(selectionStoreProvider);
    _records = ref.watch(connectionRecordStoreProvider);
    ref.onDispose(_stopWatchingTunnel);
    // Listened to, not watched: a rebuild would drop the live connection.
    ref.listen<AdvancedSettings>(advancedSettingsControllerProvider, (
      AdvancedSettings? previous,
      AdvancedSettings next,
    ) {
      if (previous != null && routingChanged(previous, next)) {
        _queueRoutingReconnect();
      }
      // Failed with another dial: shown as untested and not held back, so
      // turning on the SNI spoof (say) gives a blocked protocol a fresh
      // chance. What answered is kept: with no results at all, the next
      // Automatic connect tested every protocol first and took seconds.
      if (previous != null &&
          dialSettingsKey(previous) != dialSettingsKey(next)) {
        state = state.copyWith(
          protocolDelays: <String, ProtocolDelay>{
            for (final MapEntry<String, ProtocolDelay> e
                in state.protocolDelays.entries)
              if (e.value.outcome == DelayOutcome.measured &&
                  (e.value.megabits ?? 1) > 0)
                e.key: e.value,
          },
        );
        unawaited(
          ref.read(protocolHistoryStoreProvider).forgetRecentFailures(),
        );
      }
    });
    // "Allow local network" too: it lives with the protection settings, and
    // switched while connected it did nothing until the next connect.
    ref.listen<bool>(
      protectionControllerProvider.select(
        (ProtectionPreferences p) => p.bypassLocalNetwork,
      ),
      (bool? previous, bool next) {
        if (previous != null && previous != next) {
          _queueRoutingReconnect();
        }
      },
    );
    // The block is made with the connection: switched on over a running one,
    // the switch said "on" and nothing blocked until the next connect.
    ref.listen<bool>(
      protectionControllerProvider.select(
        (ProtectionPreferences p) => p.blockWhenVpnDrops,
      ),
      (bool? previous, bool next) {
        if (previous == false && next && _staysUp) {
          state = state.copyWith(settingsWait: true);
        }
      },
    );
    return DevicesState.initial;
  }

  Future<void>? _routingReconnect;

  /// A reconnect is waiting its turn. It reads the settings when it starts,
  /// so it covers every change made until then.
  bool _routingReconnectWaits = false;

  /// Queued, so flipping a switch twice ends on the last setting. One waits
  /// at most: five rules added in a row restarted the VPN five times.
  void _queueRoutingReconnect() {
    if (_routingReconnectWaits) {
      return;
    }
    _routingReconnectWaits = true;
    _routingReconnect = (_routingReconnect ?? Future<void>.value()).then((_) {
      _routingReconnectWaits = false;
      return _reconnectForRouting();
    });
  }

  /// Set by a reconnect of the running connection (a setting changed, the
  /// network came back): the next connect stays on the server already in
  /// use, even with Fastest chosen. Fastest picks when the person connects,
  /// never behind their back.
  bool _keepServer = false;

  /// Reconnects the running connection so a routing setting changed in
  /// Settings applies now rather than from the next connection, which
  /// looked like the switch doing nothing.
  ///
  /// Only when the selection still names the connected server: having
  /// picked another one since, reconnecting would quietly switch servers.
  ///
  /// With the kill switch on, only when [asked]: ending the connection lets
  /// everything out for several seconds.
  Future<void> _reconnectForRouting({bool asked = false}) async {
    final String? deviceId = _connectedDeviceId ?? _storedDeviceId();
    if (!ref.mounted ||
        deviceId == null ||
        !state.isConnected ||
        state.isSubmitting ||
        state.connectedServerCode != state.selectedServerCode) {
      return;
    }
    // Asked, it is always a new session: the kill switch comes with one only.
    if (!asked && (await _applyRouting?.call() ?? false)) {
      return;
    }
    if (!ref.mounted || !state.isConnected || state.isSubmitting) {
      return;
    }
    if (_staysUp && !asked) {
      state = state.copyWith(settingsWait: true);
      return;
    }
    await _makeWay(deviceId);
    if (ref.mounted) {
      _keepServer = true;
      await connect(deviceId);
    }
  }

  /// The person's answer to [DevicesState.settingsWait].
  Future<void> reconnectForSettings() => _reconnectForRouting(asked: true);

  /// The kill switch is on, on a computer: this app ends no connection by
  /// itself then, since its block goes with it. What would have ended one is
  /// said instead. (Android's own setting blocks whatever the app does.)
  bool get _staysUp =>
      defaultTargetPlatform != TargetPlatform.android &&
      state.tunnelEstablished &&
      state.localProxy == null &&
      ref.read(protectionControllerProvider).blockWhenVpnDrops;

  /// Ends the connection for another one. With the kill switch on its block
  /// stays, and nothing can be asked from behind that: what the next connect
  /// needs is fetched first, through the tunnel there is.
  Future<void> _makeWay(String deviceId) async {
    final bool keepBlock = _staysUp;
    final DateTime? since = state.tunnelEstablishedAt;
    if (keepBlock) {
      (String?, String?, bool) choice() => (
        state.selectedServerCode,
        state.selectedProfileCode,
        state.autoServer,
      );
      (String?, String?, bool)? fetched;
      // Another one may be picked meanwhile.
      while (ref.mounted && state.isConnected && fetched != choice()) {
        fetched = choice();
        await _fetchForNext(deviceId);
      }
    }
    // Disconnected by hand meanwhile, and perhaps connected again.
    if (!ref.mounted ||
        !state.isConnected ||
        state.tunnelEstablishedAt != since) {
      return;
    }
    await disconnect(deviceId, keepBlock: keepBlock);
  }

  /// A new server or protocol was picked: the connection made for the old
  /// choice stops, and nothing connects until the person taps Connect.
  /// It used to reconnect at once, and a connect already under way went on
  /// and showed "Protected" over the choice just replaced.
  void _stopForNewChoice() {
    if (state.isSubmitting && _liveAttempt != 0) {
      cancelConnect();
      return;
    }
    final String? deviceId = _connectedDeviceId ?? _storedDeviceId();
    if (state.isConnected && deviceId != null) {
      _routingReconnect = (_routingReconnect ?? Future<void>.value()).then(
        (_) => _makeWay(deviceId),
      );
    }
  }

  /// Read at connect time rather than captured in [build].
  ///
  /// Changing which apps bypass the tunnel has to take effect on the next
  /// connection, and watching this here would rebuild the controller -- and
  /// so drop the live connection -- every time somebody ticked a box in the
  /// picker while connected.
  List<String> get _excludedPackages =>
      excludedPackagesFor(ref.read(splitTunnelControllerProvider));

  /// Read at connect time for the same reason as the exclusions above: the
  /// route list is fixed when the VpnService is established, so watching it
  /// would drop a live tunnel the moment somebody flipped the switch.
  List<String> get _routes => tunnelRoutes(
    bypassLocalNetwork: ref
        .read(protectionControllerProvider)
        .bypassLocalNetwork,
  );

  /// Whether this run has already considered connecting on its own.
  ///
  /// "On launch" means once. Retrying the server list after an error, or
  /// coming back to the tab, is not a launch, and must not start a tunnel
  /// somebody may have just turned off.
  bool _launchConnectConsidered = false;

  /// Connects to the last used server, if the setting asks for it.
  ///
  /// Only with a server and profile restored from an earlier run, so a
  /// first launch never connects to something nobody chose. Only while VPN
  /// consent is still held: another VPN app takes it away, and a system
  /// dialog appearing the moment the app opens would be a surprise. And
  /// never over a VPN that is already up -- this app's tunnel can outlive
  /// the app, and starting it again would drop a working connection.
  ///
  /// Called after [load], never from it: the restored selection is what it
  /// reads, and it waits on the device rather than on the server list.
  Future<void> connectOnLaunchIfWanted(String? deviceId) async {
    if (_launchConnectConsidered) {
      return;
    }
    _launchConnectConsidered = true;
    if (deviceId == null ||
        !ref.read(protectionControllerProvider).connectOnLaunch ||
        state.loadStatus != DevicesLoadStatus.loaded ||
        state.selectedServerCode == null ||
        state.selectedProfileCode == null ||
        state.tunnelEstablished ||
        state.isSubmitting) {
      return;
    }
    // A protocol picked by hand that failed last time is not tried again
    // unasked: a dead server held every launch at Connecting for over a
    // minute. Automatic still runs; it moves on by itself.
    final String serverCode = state.selectedServerCode!;
    final String profileCode = state.selectedProfileCode!;
    if (profileCode != automaticProfileCode) {
      ProtocolHistory? last;
      try {
        last = ref
            .read(protocolHistoryStoreProvider)
            .forServer(
              _onNetwork(serverCode, await _networkName()),
            )[profileCode];
      } catch (_) {
        // No history is the same as none.
      }
      final DateTime? failedAt = last?.lastFailureAt;
      final DateTime? workedAt = last?.lastSuccessAt;
      if (failedAt != null &&
          (workedAt == null || failedAt.isAfter(workedAt))) {
        return;
      }
    }
    // Whose VPN first: a VPN of any kind is left alone on launch, and asking
    // about consent only makes sense once there is none. A local proxy needs
    // neither: it is not a VPN, and runs beside one.
    final bool proxyMode =
        ref.read(advancedSettingsControllerProvider).connectionMode ==
        ConnectionMode.localProxy;
    if (!proxyMode &&
        (await _tunnel.activeVpn() != VpnOwner.none ||
            !await _tunnel.hasPermission())) {
      return;
    }
    await connect(deviceId);
  }

  /// The Quick Settings tile, tapped while off: what Connect on screen does.
  ///
  /// Asked for by hand, so it does not wait for the "connect on launch"
  /// setting or stand back for another VPN. With nothing chosen to connect
  /// to, the Connect screen the tap opened says so.
  Future<void> connectFromTile(String? deviceId) async {
    _launchConnectConsidered = true;
    if (state.loadStatus != DevicesLoadStatus.loaded) {
      await load();
    }
    if (deviceId == null || state.loadStatus != DevicesLoadStatus.loaded) {
      return;
    }
    // The tile and the widget saw no VPN. One that ended a moment ago is
    // still "on" here until the watch notices: the tap was dropped, and only
    // a second one connected.
    if (state.tunnelEstablished &&
        !state.isSubmitting &&
        state.localProxy == null) {
      final VpnOwner? now = await _tunnel.activeVpn();
      if (now == VpnOwner.none || now == VpnOwner.other) {
        _stopWatchingTunnel();
        await disconnect(deviceId);
      }
    }
    if (!ref.mounted || state.tunnelEstablished || state.isSubmitting) {
      return;
    }
    await connect(deviceId);
  }

  /// The tunnel notification's Disconnect button, and the tile while on.
  ///
  /// The button opens the app instead of stopping the service itself, so
  /// this goes the same way as Disconnect on screen: the tunnel comes down
  /// and the server revokes the client, rather than leaving a credential
  /// live on a server nobody is connected to.
  ///
  /// Opening the app to disconnect must not also connect it on launch. And
  /// a tunnel this run knows nothing about -- still up from before the app
  /// was last closed -- is stopped all the same; there is just no client
  /// on record to revoke.
  Future<void> disconnectFromNotification(String? deviceId) async {
    _launchConnectConsidered = true;
    // A connect still in flight stands down: the notification is there from
    // the moment its engine starts, and its result, or Automatic's next
    // protocol, landing after the disconnect would put back what the tap
    // took away.
    cancelConnect();
    await _attemptRun;
    final Duration step = ref.read(tunnelSettleStepProvider);
    for (int waited = 0; waited < 100 && state.isSubmitting; waited++) {
      await Future<void>.delayed(step);
    }
    // A tunnel still up from an earlier run is picked back up first, so it
    // can be revoked like any other rather than only stopped.
    await _adoptRunningTunnel();
    if (deviceId != null && state.connectedServerCode != null) {
      await disconnect(deviceId);
      return;
    }
    await _stopLeftoverTunnel();
  }

  /// Takes this app's tunnel down without asking the server anything.
  ///
  /// For when the server cannot be reached -- which a tunnel that is up but
  /// carrying nothing causes by itself, because the app's own requests go
  /// into it. There is nothing to revoke from here; the server prunes a
  /// client it stops hearing from.
  Future<void> stopTunnelWithoutServer() async {
    _launchConnectConsidered = true;
    await _stopLeftoverTunnel();
  }

  /// Shows the tunnel that is actually up, when this run did not start it.
  ///
  /// Reopening the app while connected used to show "Off" over a working
  /// VPN, and offer to connect again. Now the connection recorded when the
  /// tunnel came up is restored -- only while Android reports the VPN that
  /// is up as this app's own.
  ///
  /// The session clock stays unknown rather than starting at zero: nothing
  /// in this run saw the tunnel come up.
  Future<void> _adoptRunningTunnel() async {
    if (state.isConnected || state.isSubmitting) {
      return;
    }
    try {
      // Cheap and local first. Storage is read only when something of this
      // app's could be running: a VPN of its own, or local proxy mode. Reading
      // it on every load put a secure-storage call on the path of every
      // screen that loads servers, and in widget tests that call never
      // returns -- the suite hung for ten minutes on the servers screen.
      final bool proxyMode =
          ref.read(advancedSettingsControllerProvider).connectionMode ==
          ConnectionMode.localProxy;
      final bool ownVpn = await _tunnel.activeVpn() == VpnOwner.own;
      if (!ownVpn && !proxyMode) {
        return;
      }
      final ConnectionRecord? record = await _records.read();
      if (record == null && ownVpn) {
        // A connect the app was closed in the middle of: Android brought
        // the tunnel up after the app was gone, before anything recorded
        // what it runs on. Nothing can be shown or revoked for it, so it is
        // stopped rather than left carrying traffic under "Off".
        if (ref.mounted && !state.isConnected && !state.isSubmitting) {
          await _stopLeftoverTunnel();
        }
        return;
      }
      final int? proxyPort = record?.localProxyPort;
      final bool up = proxyPort != null
          ? await ref.read(loopbackPortProbeProvider)(proxyPort)
          : ownVpn;
      if (!up) {
        return;
      }
      final LocalProxy? proxy = proxyPort == null
          ? null
          : await ref
                .read(localProxyAccountStoreProvider)
                .readOrCreate(proxyPort);
      if (record == null ||
          !ref.mounted ||
          state.isConnected ||
          state.isSubmitting) {
        return;
      }
      final bool serverListed = state.servers.any(
        (AvailableServer server) => server.code == record.serverCode,
      );
      final AdoptedSession session = adoptedSession(
        record,
        restoredAt: await _lastRestore(),
        now: DateTime.now(),
      );
      if (!ref.mounted || state.isConnected || state.isSubmitting) {
        return;
      }
      state = state.copyWith(
        peer: () => record.peer,
        xrayClient: () => record.xrayClient,
        connectedServerCode: () => record.serverCode,
        activeProtocolCode: () => record.protocolCode,
        activeProfileCode: () => record.profileCode,
        tunnelEstablished: true,
        tunnelEstablishedAt: () => session.since,
        trafficBaseline: () => session.baseline,
        sanctionsOnly: record.sanctionsOnly,
        throughWarp: () => record.throughWarp,
        localProxy: () => proxy,
        // The screen names the server from the selection, so it has to be
        // the one the tunnel runs through, not whatever was picked since.
        selectedServerCode: serverListed ? () => record.serverCode : null,
        // Automatic stays Automatic: the protocol in use is shown from
        // activeProfileCode, and the next connect should choose again.
        selectedProfileCode: serverListed
            ? () => _selections.readProfileCode() == automaticProfileCode
                  ? automaticProfileCode
                  : record.profileCode
            : null,
      );
      // The same engine runs on, so its proxy is the one recorded.
      _tunnelProxy = record.tunnelProxy;
      if (record.xrayClient != null) {
        await _xrayTunnel.attach();
      }
      _watchTunnel();
    } catch (_) {
      // Unable to tell is the same as nothing to adopt.
    }
  }

  Future<DateTime?> _lastRestore() async {
    try {
      return await ref.read(tunnelRestoreStoreProvider).lastRestoredAt();
    } catch (_) {
      // Unknown is taken as never: the recorded session stands.
      return null;
    }
  }

  /// Keeps the counters' reading at the start of this session, the first
  /// time the screen sees one, so a reopened app's figures continue from it.
  ///
  /// Only for a session whose start was seen, and only once: a later reading
  /// would put the start in the wrong place. Written to the record and not to
  /// state -- the traffic figures are built from state, and changing it on
  /// their first reading would start them over.
  Future<void> rememberTrafficBaseline(TunnelTraffic reading) async {
    if (!ref.mounted ||
        !state.tunnelEstablished ||
        state.tunnelEstablishedAt == null) {
      return;
    }
    final TunnelTraffic baseline = TunnelTraffic(
      rxBytes: reading.rxBytes,
      txBytes: reading.txBytes,
    );
    try {
      await _recordWriting;
      final ConnectionRecord? record = await _records.read();
      if (record == null || record.trafficBaseline != null) {
        return;
      }
      await _records.write(record.withTrafficBaseline(baseline));
    } catch (_) {
      // Without it a reopened app counts from the reopen, as it always did.
    }
  }

  /// Records the connection a tunnel just came up on. Never fails a connect:
  /// without the record, a reopened app is only less informed.
  Future<void> _recordConnection() async {
    unawaited(ref.read(localSitesProvider.notifier).updateIfOld());
    final String? serverCode = state.connectedServerCode;
    final String? profileCode = state.activeProfileCode;
    final String? protocolCode = state.activeProtocolCode;
    if (serverCode == null || profileCode == null || protocolCode == null) {
      return;
    }
    try {
      final Future<void> writing = _records.write(
        ConnectionRecord(
          serverCode: serverCode,
          profileCode: profileCode,
          protocolCode: protocolCode,
          sanctionsOnly: state.sanctionsOnly,
          throughWarp: state.throughWarp,
          peer: state.peer,
          xrayClient: state.xrayClient,
          localProxyPort: state.localProxy?.port,
          tunnelProxy: state.xrayClient == null ? null : _tunnelProxy,
          establishedAt: state.tunnelEstablishedAt,
        ),
      );
      _recordWriting = writing;
      await writing;
    } catch (error) {
      // Not fatal, but a stale record is what a later launch adopts:
      // said in the log, by type only.
      _mark('connection record not saved: ${error.runtimeType}');
    }
  }

  Future<void> _forgetConnection() async {
    try {
      await _records.clear();
    } catch (error) {
      _mark('connection record not cleared: ${error.runtimeType}');
    }
  }

  /// The DNS tunnel's details, then (Android, weekly, on Wi-Fi) its
  /// resolvers. Never awaited by the screen and never able to fail it.
  Future<void> _refreshDnsTunnel() async {
    try {
      if (await ref.read(dnsTunnelSyncProvider).refresh() && ref.mounted) {
        // The list carries the DNS tunnel only once its details are here.
        unawaited(load());
      }
      if (!Platform.isAndroid || !ref.mounted) {
        return;
      }
      final DnsTunnelDetails? details = resolverTester(
        await ref.read(dnsTunnelStoreProvider).read(),
        state.selectedServerCode,
      );
      if (details != null && ref.mounted) {
        await ref.read(dnsTunnelResolversProvider).refreshIfDue(details);
      }
    } catch (error) {
      _mark('DNS tunnel refresh failed: ${error.runtimeType}');
    }
  }

  Future<void>? _loading;

  /// One load at a time: two screens opening together share it instead of
  /// sending the same requests twice.
  Future<void> load() =>
      _loading ??= _load().whenComplete(() => _loading = null);

  Future<void> _load() async {
    state = state.copyWith(loadStatus: DevicesLoadStatus.loading);
    try {
      final List<AvailableServer> servers = await runGuarded(
        ref,
        _repository.listAvailableServers,
      );
      state = state.copyWith(
        loadStatus: DevicesLoadStatus.loaded,
        servers: servers,
      );
      state = state.copyWith(autoServer: _selections.readAutoServer());
      _restoreSelection(servers);
      if (state.autoServer && state.selectedServerCode == null) {
        final AvailableServer? first = servers
            .where(fastestCandidate)
            .firstOrNull;
        if (first != null) {
          _showPicked(first.code);
        }
      }
      // With no server there is usually one relay, and nothing to weigh:
      // the first is chosen rather than leaving "Choose" on the screen. The
      // same for an account with a single server: a new user saw "Choose"
      // twice and a disabled Connect, with nothing to choose between.
      if (state.selectedServerCode == null &&
          servers.isNotEmpty &&
          (ref.read(freeModeProvider) || servers.length == 1)) {
        selectServer(servers.first.code);
        // Chosen for the person, not by them: this launch does not connect
        // to it on its own. The next one finds it remembered and may.
        _launchConnectConsidered = true;
      }
      // The server list arrived, so this address works right now -- which is
      // the only moment the list of other addresses can be refreshed. Never
      // awaited, and never able to fail this screen: it is housekeeping for a
      // future block, and a list that stays as it was is no worse than it was
      // a minute ago.
      try {
        unawaited(ref.read(apiRouteSyncProvider).refresh());
        unawaited(_refreshDnsTunnel());
      } catch (_) {
        // Including storage not being available at all, as in a headless
        // test: loading the screen does not depend on any of this.
      }
      await _adoptRunningTunnel();
    } catch (error) {
      state = state.copyWith(
        loadStatus: DevicesLoadStatus.failed,
        loadErrorMessage: () =>
            userFacingErrorMessage(error, ref.read(appTextProvider)),
      );
    }
  }

  /// Puts back what was chosen last time, if it is still choosable.
  ///
  /// A remembered choice is a hint, not an instruction. A server can be
  /// withdrawn from an account and a profile disabled between one launch and
  /// the next, so each half is checked against what actually came back before
  /// it is restored -- silently selecting something the account can no longer
  /// reach would fail at connect time with nothing explaining why.
  ///
  /// Only fills what is empty. A choice made during this run always wins over
  /// one restored from disk.
  void _restoreSelection(List<AvailableServer> servers) {
    if (state.selectedServerCode != null) {
      return;
    }
    final String? rememberedServer = _selections.readServerCode();
    if (rememberedServer == null) {
      return;
    }
    AvailableServer? server = servers
        .where(
          (AvailableServer candidate) => candidate.code == rememberedServer,
        )
        .firstOrNull;
    String? rememberedProfile = _selections.readProfileCode();
    if (server == null && isOwnLinkCode(rememberedServer)) {
      // Saved before links were grouped, the link was its own "server", and
      // its group now holds it under the same code. Saved by 0.1.24, the
      // group's code came from its name, now from its address: the link
      // chosen in it finds it again.
      final String? link = isOwnLinkCode(rememberedProfile)
          ? rememberedProfile
          : rememberedServer;
      server = servers
          .where(
            (AvailableServer candidate) =>
                candidate.profiles.any((AvailableProfile p) => p.code == link),
          )
          .firstOrNull;
      rememberedProfile = link;
    }
    final AvailableServer? found = server;
    if (found == null) {
      return;
    }
    final String? profile = rememberedProfile;
    final bool profileStillOffered = found.profiles.any(
      (AvailableProfile offered) => offered.code == profile,
    );

    state = state.copyWith(
      selectedServerCode: () => found.code,
      // Automatic unless a protocol the server still offers was chosen.
      selectedProfileCode: () =>
          profileStillOffered ? profile : automaticProfileCode,
    );
  }

  /// The servers screen's Use button. A different server or protocol stops
  /// the running connection (see [_stopForNewChoice]); the person connects
  /// to the new one from the Connect page.
  void choose(String serverCode, String? profileCode) {
    final String? server = state.selectedServerCode;
    final String? profile = state.selectedProfileCode;
    selectServer(serverCode);
    if (profileCode != null) {
      selectProfile(profileCode);
    }
    if (server == state.selectedServerCode &&
        profile == state.selectedProfileCode) {
      return;
    }
    _stopForNewChoice();
  }

  /// The servers screen's Fastest row: from the next connect, the app
  /// ranks the servers and picks. While connected, the connection stops,
  /// as [choose] does for a server.
  void chooseFastest() {
    if (state.autoServer && state.selectedProfileCode == automaticProfileCode) {
      return;
    }
    final String? current = state.selectedServerCode;
    final String? first =
        current != null &&
            state.servers.any(
              (AvailableServer s) => s.code == current && fastestCandidate(s),
            )
        ? current
        : state.servers.where(fastestCandidate).firstOrNull?.code;
    if (first == null) {
      return;
    }
    _showPicked(first);
    state = state.copyWith(autoServer: true, actionErrorMessage: () => null);
    unawaited(_selections.writeAutoServer(true));
    _stopForNewChoice();
  }

  /// Fastest's pick, shown and remembered as the selection without ending
  /// Fastest.
  void _showPicked(String serverCode) {
    state = state.copyWith(
      selectedServerCode: () => serverCode,
      selectedProfileCode: () => automaticProfileCode,
    );
    unawaited(_selections.writeServerCode(serverCode));
    unawaited(_selections.writeProfileCode(automaticProfileCode));
  }

  void selectServer(String serverCode) {
    if (state.autoServer) {
      unawaited(_selections.writeAutoServer(false));
    }
    state = state.copyWith(
      autoServer: false,
      selectedServerCode: () => serverCode,
      // Changing servers invalidates any profile chosen for the old one;
      // the app chooses until the person does.
      selectedProfileCode: () => automaticProfileCode,
      // A message about the last attempt is about a choice no longer made.
      actionErrorMessage: () => null,
    );
    unawaited(_selections.writeServerCode(serverCode));
    unawaited(_selections.writeProfileCode(automaticProfileCode));
  }

  void selectProfile(String profileCode) {
    // Clearing the last attempt's message too: the one telling you to pick
    // another protocol should not outlive your picking one.
    state = state.copyWith(
      selectedProfileCode: () => profileCode,
      actionErrorMessage: () => null,
    );
    unawaited(_selections.writeProfileCode(profileCode));
  }

  DateTime? _lastCredentialRetry;

  DateTime _lastTunnelCheckAway = DateTime.fromMillisecondsSinceEpoch(0);

  // Implemented in the mixins; named here so the other parts can call them.
  Future<void> connect(String deviceId);
  void cancelConnect();
  Future<void> _recordProtocol(
    String serverCode,
    String profileCode,
    ProtocolOutcome outcome,
  );
  Future<void> _keepTest();
  Future<bool> _stillAnswers(
    String deviceId,
    String serverCode,
    AvailableProfile profile,
  );
  Future<void> _lowerSpeed(String serverCode, String profileCode, double to);
  bool get _sitesThroughTunnel;
  Map<String, ProtocolDelay> _delaysHere(String serverCode);
  Future<void> _recordSites(
    String serverCode,
    List<String> records,
    ProtocolOutcome outcome,
  );
  Future<bool> _compareProtocols(
    String deviceId,
    List<AvailableServer> servers,
  );
  Future<String?> _findDecoySite(
    XrayClientResult credential,
    AdvancedSettings settings, {
    bool Function()? stop,
  });
  bool _cancelled(int attempt);
  Future<void> _stopLeftoverTunnel();
  Future<void> disconnect(
    String deviceId, {
    bool keepConnecting = false,
    bool keepBlock = false,
  });
  Future<void> _fetchForNext(String deviceId);
  Future<XrayClientResult> _requestCredential({
    required String deviceId,
    required String serverCode,
    required String profileCode,
  });
  Future<bool> _serverChangedCredential({
    required String deviceId,
    required String serverCode,
    required String profileCode,
    required XrayClientResult saved,
  });
  Future<void> _confirmWithServer({
    required String deviceId,
    required String serverCode,
    required String profileCode,
  });
  Future<void> _revokeXrayClient({
    required String deviceId,
    required String serverCode,
    required String protocolProfileCode,
  });
  Future<void> _remember(
    XrayCredentialStore store, {
    required String serverCode,
    required String profileCode,
    required XrayClientResult credential,
  });
  Future<XrayClientResult?> _testCredential({
    required String deviceId,
    required String serverCode,
    required String profileCode,
  });
  Future<XrayClientResult?> _recalled(
    XrayCredentialStore store, {
    required String serverCode,
    required String profileCode,
  });
  Future<void> _checkAccess();
  Future<void> _sayWhySilent();
  Future<WireGuardKeyPair> _currentOrNewKeyPair();
  void _watchTunnel();
  void _stopWatchingTunnel();
  Future<void> _endTunnel({
    required String? reason,
    required bool revokeOnServer,
  });
  Future<void> unblockInternet();
  Future<void> _stopEngines();
  Future<bool> _blocking();
  Future<bool> _tunnelAnswers();
  String? _storedDeviceId();
  Future<bool> _serverAnswered(int attempt);
  Future<bool> _tunnelCarriesTraffic(
    int attempt, {
    bool viaProxy = true,
    bool slow = false,
    bool engineCheckedData = false,
  });
  Future<String> _probeConfig(
    XrayClientResult credential,
    AdvancedSettings settings,
    CdnDial cdnDial,
  );
  Future<List<CdnDial>> _cdnDialsFor(XrayClientResult result);

  /// Applies the routing settings to the running connection without ending
  /// it; false when they need a new one. Null while nothing runs.
  Future<bool> Function()? _applyRouting;

  /// The server's own address while the connection goes straight to it and has
  /// a CDN to fall back on; null otherwise, and once that route has stalled.
  DirectRoute? _directRoute;

  /// The connection's credential while it goes to its server's IPv6 address
  /// by preference; null otherwise, and once that has stalled.
  XrayClientResult? _ipv6Route;
  void _ipv6Failed(XrayClientResult result);
}

class DevicesController extends _DevicesCore
    with _Connecting, _Credentials, _HealthChecks, _SpeedTests {}

/// How often a tunnel reported as up is checked for still being there.
/// Checks which resolver can fetch Cloudflare's ECH keys before a tunnel
/// that needs them. Replaced in tests, which have no network to ask.
final serverAddressLookupProvider = Provider<Future<String?> Function(String?)>(
  (Ref ref) => resolveServerAddress,
);

final echServerRefreshProvider = Provider<Future<void> Function(String?)>(
  (Ref ref) => refreshEchServer,
);

/// How often [DevicesController] checks the tunnel while the app is out of
/// sight: often enough to bring a dead engine back within a minute, rarely
/// enough not to keep a sleeping phone busy.
const Duration backgroundTunnelCheckInterval = Duration(seconds: 30);

final tunnelWatchIntervalProvider = Provider<Duration>(
  (Ref ref) => const Duration(seconds: 2),
);

/// How long Automatic and Fastest keep starting another try. A protocol that
/// carries nothing is found out in about 20 s, so this covers what most
/// servers offer; what is left when it ends is named, not passed over.
final automaticBudgetProvider = Provider<Duration>(
  (Ref ref) => const Duration(minutes: 3),
);

/// How often an Xray or Hysteria2 tunnel is asked to carry one small request.
/// See DevicesController._checkTraffic.
final trafficCheckIntervalProvider = Provider<Duration>(
  (Ref ref) => const Duration(minutes: 1),
);

/// Whether a [dataProbeBytes] download completes through the tunnel; see
/// DevicesController._tunnelAnswers. Cloudflare's speed endpoint answered
/// from both an Iranian and a German exit.
const int dataProbeBytes = 131072;

/// What the YouTube half of the data check must receive when it gets the page.
const int _pageProbeBytes = 32768;

/// Whether real data moves through the tunnel: 128 KB from Cloudflare *and*
/// the YouTube home page, at once. Cloudflare alone was not enough: direct to
/// Germany from Iran it kept downloading while YouTube failed to play and
/// Google, Telegram and GitHub stalled, and the screen said Protected
///. A redirect from YouTube (a consent page) still counts as an
/// answer, so a working tunnel is never turned off over one.
final tunnelMovesDataProvider =
    Provider<Future<bool> Function(LocalProxy? through)>(
      (Ref ref) => (LocalProxy? through) async {
        _lastBulk = null;
        final Future<bool> bulk = _fetches(
          through,
          host: 'speed.cloudflare.com',
          path: '/__down?bytes=$dataProbeBytes',
          bytes: dataProbeBytes,
        );
        unawaited(bulk.then((bool ok) => _lastBulk = ok));
        return bothMove(
          bulk: bulk,
          page: _fetches(
            through,
            host: 'www.youtube.com',
            path: '/',
            bytes: _pageProbeBytes,
            redirectAnswers: true,
          ),
        );
      },
    );

/// [ask], and again every [step] while the first has said nothing: a request
/// lost on a fresh connection cost its whole time limit, where the next one
/// was answered in under a second. No answer when the first has none, so a
/// dead route is given up as soon as before.
@visibleForTesting
Future<bool> askedAgain(
  Future<bool> Function() ask, {
  Duration step = const Duration(milliseconds: 1500),
}) async {
  final Completer<bool> answer = Completer<bool>();
  void settle(bool ok) {
    if (!answer.isCompleted) {
      answer.complete(ok);
    }
  }

  unawaited(ask().then(settle));
  final Timer again = Timer.periodic(step, (Timer timer) {
    if (timer.tick >= 2) {
      timer.cancel();
    }
    unawaited(
      ask().then((bool ok) {
        if (ok) {
          settle(true);
        }
      }),
    );
  });
  final bool ok = await answer.future;
  again.cancel();
  return ok;
}

/// Both halves of [tunnelMovesDataProvider]. Once [bulk] is down the line is
/// known to carry data, and [page], a few KB asked for at the same moment,
/// gets [grace] more: on a server that cannot reach it, waiting out its own
/// limit cost 12 seconds for every protocol tried.
@visibleForTesting
Future<bool> bothMove({
  required Future<bool> bulk,
  required Future<bool> page,
  Duration grace = const Duration(seconds: 4),
}) async => await bulk && await page.timeout(grace, onTimeout: () => false);

/// What the Cloudflare half of the last [tunnelMovesDataProvider] said.
bool? _lastBulk;

/// The Cloudflare half of [tunnelMovesDataProvider] alone, asked only when
/// the whole check failed while Automatic was choosing: what it just said,
/// or once more if it did not get there.
final tunnelMovesBulkDataProvider =
    Provider<Future<bool> Function(LocalProxy? through)>(
      (Ref ref) =>
          (LocalProxy? through) async =>
              (_lastBulk ?? false) ||
              await _fetches(
                through,
                host: 'speed.cloudflare.com',
                path: '/__down?bytes=$dataProbeBytes',
                bytes: dataProbeBytes,
              ),
    );

/// Megabits a second of a download through the tunnel, null when it was
/// refused. One cut off by the time limit reads as slow as that makes it.
final tunnelSpeedProvider =
    Provider<Future<double?> Function(LocalProxy? through)>(
      (Ref ref) => (LocalProxy? through) async {
        final Stopwatch watch = Stopwatch()..start();
        final bool ok = await _fetches(
          through,
          host: 'speed.cloudflare.com',
          path: '/__down?bytes=$_inUseBytes',
          bytes: _inUseBytes,
        );
        final int ms = watch.elapsedMilliseconds;
        return ms == 0 || (!ok && ms < 11000)
            ? null
            : _inUseBytes * 8 / (ms * 1000);
      },
    );

/// How long after a connect, and after a slow reading, the speed in use is
/// read. See DevicesController._checkSpeed.
final speedCheckAfterProvider = Provider<({Duration first, Duration again})>(
  (Ref ref) =>
      (first: const Duration(minutes: 1), again: const Duration(seconds: 30)),
);

/// A GET of [host][path] through the tunnel: answered, and at least [bytes]
/// of body when the answer is a 200.
Future<bool> _fetches(
  LocalProxy? through, {
  required String host,
  required String path,
  required int bytes,
  bool redirectAnswers = false,
}) async {
  bool good(int status, int length) =>
      (status == 200 && length >= bytes) ||
      (redirectAnswers && status >= 300 && status < 400);
  if (through != null && defaultTargetPlatform == TargetPlatform.android) {
    final ({int status, String body})? answer = await httpsThroughSocks(
      through,
      host: host,
      path: path,
      timeout: const Duration(seconds: 12),
      // The headers come first and are counted too: YouTube's run past
      // 4 KB (cookies, security policy), which failed every working tunnel.
      bodyLimit: bytes + 32768,
    );
    return answer != null && good(answer.status, answer.body.length);
  }
  final HttpClient client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5);
  try {
    return await () async {
      final HttpClientRequest request = await client.getUrl(
        Uri.parse('https://$host$path'),
      );
      request.followRedirects = false;
      final HttpClientResponse response = await request.close();
      int got = 0;
      await for (final List<int> chunk in response) {
        got += chunk.length;
        if (got >= bytes) {
          break;
        }
      }
      return good(response.statusCode, got);
    }().timeout(const Duration(seconds: 12));
  } on Object {
    return false;
  } finally {
    client.close(force: true);
  }
}

/// Whether the sign-in is still good: false once the session expired or was
/// signed out. See DevicesController._checkAccess.
final stillSignedInProvider = Provider<bool Function()>(
  (Ref ref) =>
      () => ref.read(authNotifierProvider) is AuthAuthenticated,
);

/// How soon the traffic watch asks again: once after a connect, and after
/// an unanswered reading. See DevicesController._checkTrafficSoon.
/// How long a tunnel may go unanswered, with a network present, before the
/// screen says nothing gets through and offers another protocol
/// ([TunnelStall.silent]). A minute: a Wi-Fi switch, a hand-over to mobile
/// data or a blip on the line all recover well inside it. The tunnel is
/// never ended for it. Replaced in tests.
final silentAfterProvider = Provider<Duration>(
  (Ref ref) => const Duration(minutes: 1),
);

/// The longest pause between two unanswered readings that still count as one
/// spell: they come some twelve seconds apart while anybody is asking.
final readingGapProvider = Provider<Duration>(
  (Ref ref) => const Duration(seconds: 30),
);

/// Whether the device has a network to tunnel over at all. Android
/// answers; elsewhere null, which never pauses the watch. Replaced in tests.
final deviceHasNetworkProvider = Provider<Future<bool?> Function()>(
  (Ref ref) => () async {
    if (!Platform.isAndroid) {
      return null;
    }
    try {
      return await const NativeTunnelChannel().hasNetwork();
    } on Object {
      return null;
    }
  },
);

final trafficRecheckDelayProvider = Provider<Duration>(
  (Ref ref) => const Duration(seconds: 5),
);

/// Calls back each time the app comes back on screen, and returns how to
/// stop. Nothing where there is no app lifecycle to listen to.
final appResumedProvider = Provider<void Function() Function(void Function())>(
  (Ref ref) => (void Function() onResume) {
    try {
      return AppLifecycleListener(onResume: onResume).dispose;
    } on Object {
      return () {};
    }
  },
);

/// Whether an unanswered request says something about the tunnel.
///
/// Not on Android with the app off screen: a dozing phone may hold back a
/// backgrounded app's own requests while the tunnel carries everyone else's,
/// and a VPN that turned itself off overnight would be worse than the fault
/// this looks for. Untested on a phone either way, so it is not relied on.
final trafficCheckMeaningfulProvider = Provider<bool Function()>(
  (Ref ref) =>
      () =>
          defaultTargetPlatform != TargetPlatform.android ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed,
);

/// How often a connected tunnel checks that its access has not ended. See
/// DevicesController._checkAccess.
final accessCheckIntervalProvider = Provider<Duration>(
  (Ref ref) => const Duration(seconds: 30),
);

/// The step used while waiting for a stopped tunnel to be gone.
final tunnelSettleStepProvider = Provider<Duration>(
  (Ref ref) => const Duration(milliseconds: 200),
);

/// One request for the protocol test's page, sent as any app's would be --
/// so, with a tunnel up, through it. True when it came back.
///
/// [through] is the tunnel's local proxy when this app started it. On
/// Android the request goes through that: the app is outside its own tunnel,
/// so a plain request would answer whenever the phone is online. See
/// [answersThroughSocks].
///
/// [slow]: the DNS tunnel, which carries a request in tens of seconds when
/// it works at all: each is given [slowTrafficProbe] instead of seconds.
final tunnelCarriesTrafficProvider =
    Provider<Future<bool> Function(LocalProxy? through, {bool slow})>(
      (Ref ref) =>
          (LocalProxy? through, {bool slow = false}) =>
              through != null && defaultTargetPlatform == TargetPlatform.android
              ? answersThroughSocks(
                  through,
                  timeout: slow ? slowTrafficProbe : const Duration(seconds: 8),
                )
              : _answers(
                  _delayProbeUrl,
                  timeout: slow ? slowTrafficProbe : const Duration(seconds: 6),
                ),
    );

/// How long one traffic reading waits over the DNS tunnel.
const Duration slowTrafficProbe = Duration(seconds: 30);

/// Whether the tunnel's resolver answers a DNS question sent through the
/// tunnel's proxy over UDP. Android only: elsewhere this app's own traffic is
/// inside the tunnel, so the plain request already takes the apps' path.
final tunnelResolvesProvider =
    Provider<
      Future<bool> Function(
        LocalProxy through,
        InternetAddress dns, {
        bool slow,
      })
    >(
      (Ref ref) =>
          (
            LocalProxy through,
            InternetAddress dns, {
            bool slow = false,
          }) async =>
              defaultTargetPlatform != TargetPlatform.android ||
              await resolvesThroughSocks(
                through,
                dns,
                timeout: slow ? slowTrafficProbe : const Duration(seconds: 6),
              ),
    );

/// Which step to the server fails, from outside the tunnel. See
/// [checkServerReach].
final serverReachProvider = Provider<ServerReachCheck>(
  (Ref ref) => checkServerReach,
);

/// Whether this device reaches the internet at all, with no tunnel up:
/// asked of the address Android itself uses to decide a network is online,
/// so it answers wherever a phone shows it is connected.
final deviceOnlineProvider = Provider<Future<bool> Function()>(
  (Ref ref) =>
      () => _anyAnswers(<String>[
        'https://connectivitycheck.gstatic.com/generate_204',
        // Not Google: on a filtered day Google alone timed out while the
        // network worked, and the app told a connected phone it was offline
        //.
        'https://checkip.amazonaws.com/',
        // Both can go unanswered from Iran while the network works, and a
        // connect that failed for another reason was then reported as
        // "You're offline". Cloudflare answers there.
        'https://www.cloudflare.com/cdn-cgi/trace',
      ]),
);

/// Whether any of [urls] answers; asked together, so the slowest does not
/// decide.
Future<bool> _anyAnswers(List<String> urls) async {
  final Completer<bool> answer = Completer<bool>();
  int left = urls.length;
  for (final String url in urls) {
    unawaited(
      _answers(url).then((bool ok) {
        left--;
        if (!answer.isCompleted && (ok || left == 0)) {
          answer.complete(ok);
        }
      }),
    );
  }
  return answer.future;
}

Future<bool> _answers(
  String url, {
  Duration timeout = const Duration(seconds: 6),
}) async {
  final HttpClient client = HttpClient()
    ..connectionTimeout = timeout - const Duration(seconds: 1);
  try {
    final int status = await () async {
      final HttpClientResponse response = await (await client.getUrl(
        Uri.parse(url),
      )).close();
      await response.drain<void>();
      return response.statusCode;
    }().timeout(timeout);
    return status < 400;
  } on Object {
    return false;
  } finally {
    client.close(force: true);
  }
}

/// When a tunnel picked back up by a reopened app began, and from which
/// counter readings its figures count.
typedef AdoptedSession = ({DateTime? since, TunnelTraffic? baseline});

/// Decides [AdoptedSession] for a running tunnel and the record it was
/// started from.
///
/// A restore newer than the record means Android started the tunnel again
/// underneath it -- after a restart or an update -- so the session began then,
/// with the engine's counters at zero. Otherwise the record's own start
/// stands. A start in the future is a clock that moved, and is unknown.
AdoptedSession adoptedSession(
  ConnectionRecord record, {
  required DateTime? restoredAt,
  required DateTime now,
}) {
  final DateTime? recorded = record.establishedAt;
  if (restoredAt != null &&
      !restoredAt.isAfter(now) &&
      (recorded == null || restoredAt.isAfter(recorded))) {
    return (
      since: restoredAt,
      baseline: const TunnelTraffic(rxBytes: 0, txBytes: 0),
    );
  }
  if (recorded == null || recorded.isAfter(now)) {
    return (since: null, baseline: null);
  }
  return (since: recorded, baseline: record.trafficBaseline);
}

final devicesControllerProvider =
    NotifierProvider<DevicesController, DevicesState>(DevicesController.new);
