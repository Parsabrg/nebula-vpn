import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../diagnostics/debug_log.dart';
import '../network/dns_tunnel_engine.dart';
import '../network/own_resolver.dart';
import '../routing/tunnel_routes.dart';
import '../tunnel/kill_switch_block.dart';
import '../tunnel/tunnel_traffic.dart';
import '../tunnel/windows_process.dart';
import '../warp/desktop_aether.dart';
import '../warp/warp_settings.dart';
import 'local_proxy.dart';
import 'windows_network_monitor.dart';
import 'windows_tunnel_config.dart';
import 'windows_vpn_supervisor.dart';
import 'xray_tunnel_controller.dart';

/// Windows implementation for Xray-backed profiles.
///
/// The selected engine owns a Wintun interface and system routes. A hidden
/// helper handles one connect-time elevation and reverts session DNS on exit.
/// The app never passes a server supplied command line to either process.
class WindowsXrayTunnelController implements XrayTunnelController {
  WindowsXrayTunnelController({WindowsXrayRuntime? runtime})
    : _runtime = runtime ?? WindowsXrayRuntime();

  final WindowsXrayRuntime _runtime;

  @override
  Future<bool> requestPermission() async => true;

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
  }) => _runtime.start(
    xrayConfigJson,
    proxyOnly: proxyOnly,
    killSwitch: killSwitch,
    // Routes that leave anything out are "Allow local network" (see
    // tunnel_routes.dart); Windows keeps its routes and lets Xray send
    // those addresses out directly instead.
    localNetworkDirect: routes != null && !routes.contains(kAllIPv4.single),
  );

  @override
  Future<bool> swapConfig(String xrayConfigJson) =>
      _runtime.swap(xrayConfigJson);

  @override
  void abandonStart() => _runtime.abandonStart();

  @override
  Future<void> disconnect() => _runtime.stop();

  @override
  Future<bool> stillBlocking() => _runtime.stillBlocking();

  @override
  Future<void> attach() => _runtime.attach();

  @override
  Stream<TunnelTraffic> get traffic => _runtime.traffic;

  @override
  Future<List<String>> logs() => _runtime.logs();

  @override
  Future<bool> clearLogs() => _runtime.clearLogs();

  @override
  Future<bool?> engineRunning() => _runtime.engineRunning();

  @override
  Future<bool> engineRestarting() => _runtime.engineRestarting();

  @override
  Future<void> forbidRestart() => _runtime.forbidRestart();

  @override
  Future<int?> measureDelay(String config, {required String url}) =>
      _runtime.measureDelay(config, url: url);

  @override
  Future<double?> measureDownload(String config, {required String url}) =>
      _runtime.measureDownload(config, url: url);
}

/// A deliberately narrow process boundary. Only binaries shipped inside this
/// app can run, only generated config paths are passed, and the UAC command is
/// a fixed PowerShell script written by this class.
class WindowsXrayRuntime {
  WindowsXrayRuntime({String? runtimeDirectory})
    : _runtimeDirectory = runtimeDirectory ?? desktopRuntimeDirectory();

  final String _runtimeDirectory;
  Directory? _stateDirectory;
  bool _killSwitch = false;
  bool _abandoned = false;
  int? _xraySupervisorPid;
  int? _xrayPid;
  int? _hysteriaPid;
  int? _dnsTunnelPid;
  int? _aetherPid;

  /// Renders another config for the running tunnel and what it runs now;
  /// null while there is none whose rules can be swapped. See [swap].
  ({Map<String, dynamic> running, Map<String, dynamic> Function(String) next})?
  _swapBase;
  int _swaps = 0;
  bool _swapping = false;
  final List<String> _logs = <String>[];

  void _log(String line) {
    _logs.add(line);
    if (_logs.length > 500) {
      _logs.removeRange(0, _logs.length - 500);
    }
  }

  final StreamController<TunnelTraffic> _trafficController =
      StreamController<TunnelTraffic>.broadcast();
  Timer? _trafficTimer;

  Stream<TunnelTraffic> get traffic => _trafficController.stream;

  Future<void> attach() async {
    if (await WindowsNetworkMonitor.isAdapterUp()) {
      _startTrafficMonitoring();
    }
  }

  Future<void> start(
    String encodedConfig, {
    required bool proxyOnly,
    bool killSwitch = false,
    bool localNetworkDirect = false,
  }) async {
    _abandoned = false;
    if (killSwitch && proxyOnly && killSwitchBlock.standing) {
      // A local proxy has no block: this would open everything.
      throw const BlockedByKillSwitch();
    }
    await stop();
    final Directory state = await Directory.systemTemp.createTemp(
      'nebula-tun-',
    );
    killSwitchBlock.began(state.path);
    _stateDirectory = state;
    _killSwitch = killSwitch;
    try {
      final String? resolver = await networkResolver();
      final Map<String, dynamic> source = jsonDecode(
        await withOwnResolver(encodedConfig, find: () async => resolver),
      ) as Map<String, dynamic>;
      // Hysteria2 with Xray in front of its client (routing to do): the
      // client is started outside the tunnel on its own port and Xray's
      // proxy outbound dials it, as the Android plugin does.
      final int? hysteriaFront = source.remove('nebulaHysteriaFront') as int?;
      final String? frontYaml = hysteriaFront == null
          ? null
          : source.remove('nebulaHysteriaConfig') as String?;
      final bool isHysteria = source.containsKey('nebulaHysteriaConfig');
      // The DNS tunnel's engine runs first, outside the VPN, on loopback;
      // Xray's outbound dials it. Its resolvers leave by the physical
      // gateway, as the server's address does otherwise.
      final Map<String, dynamic>? dnsTunnel =
          source.remove('nebulaDnsTunnel') as Map<String, dynamic>?;
      if (dnsTunnel != null && !proxyOnly) {
        dnsTunnel['resolvers'] = dnsTunnelRoutableResolvers(
          dnsTunnel['resolvers'] as String? ?? '',
        );
      }
      final List<String> bypass = dnsTunnel == null
          ? const <String>[]
          : dnsTunnelResolverIpv4s(dnsTunnel['resolvers'] as String? ?? '');
      if (dnsTunnel != null) {
        if (!proxyOnly && bypass.isEmpty) {
          throw StateError('No IPv4 resolver to reach the DNS tunnel through.');
        }
        await killSwitchBlock.allow(bypass, dns: true);
        _dnsTunnelPid = await _startDnsTunnel(dnsTunnel, state);
      }
      // Cloudflare WARP (desktop_aether.dart): the identity is registered
      // before the tunnel exists. In a full tunnel Aether starts after it,
      // dialling out through the bridge; as a local proxy, before Xray.
      final Map<String, dynamic>? aether =
          source.remove('nebulaAether') as Map<String, dynamic>?;
      final List<String> aetherArgs = aetherArgsFor(<String>[
        for (final dynamic arg in (aether?['args'] as List<dynamic>?) ?? [])
          arg as String,
      ], killSwitch: killSwitch && !proxyOnly);
      final String aetherReady =
          aether?['ready'] as String? ?? 'socks5 server listening';
      final String? aetherEngine = aether == null
          ? null
          : _runtimeBinary('aether.exe');
      final AetherBridge? bridge = aether == null || proxyOnly
          ? null
          : AetherBridge((aether['port'] as int) + 1);
      if (aetherEngine != null) {
        await registerAether(
          aetherEngine,
          aetherArgs,
          _log,
          abandoned: () => _abandoned,
        );
        if (proxyOnly) {
          _aetherPid = await startAetherHidden(
            aetherEngine,
            aetherArgs,
            aetherReady,
            _log,
            abandoned: () => _abandoned,
          );
        }
      }

      // Always resolve the server's address first.
      // This is crucial to prevent the routing loop on Windows.
      final String? upstreamAddress = frontYaml != null
          ? hysteriaServerHost(frontYaml)
          : _upstreamAddress(source, isHysteria);
      // Over WARP no server address is dialled directly: the bridge leaves
      // by the real network whatever it reaches, so none is pinned ('').
      final String? upstreamIp = aether != null
          ? ''
          : dnsTunnel != null
          ? (bypass.isEmpty ? '127.0.0.1' : bypass.first)
          : pinnedUpstream(source, upstreamAddress) ??
                await resolveServerAddress(upstreamAddress);
      if (upstreamIp == null) {
        throw StateError('Windows could not resolve the VPN server address.');
      }
      if (dnsTunnel == null) {
        await killSwitchBlock.allow(
          aether == null ? <String>[upstreamIp] : kWarpGatewayIpv4,
        );
      }

      final List<String> dnsServers = windowsTunnelDnsServers(source);

      if (isHysteria) {
        final String? hysteria = _runtimeBinaryOrNull('hysteria.exe');
        if (hysteria == null) {
          throw StateError('The bundled Hysteria2 runtime is missing.');
        }
        final File hysteriaConfig = File('${state.path}\\hysteria.yaml');
        if (!proxyOnly) {
          final List<int> configHash = await windowsWriteHashed(
            hysteriaConfig,
            windowsHysteriaFullTunnelConfig(
              source['nebulaHysteriaConfig'] as String,
              upstreamIp,
              // "Allow local network": its own routes skip them, as Xray's
              // direct rule does on the other protocols.
              exclude: localNetworkDirect ? kPrivateRanges : const <String>[],
            ),
          );
          _xraySupervisorPid = await _startElevatedSupervisor(
            engine: hysteria,
            arguments: <String>['client', '-c', hysteriaConfig.path],
            configHash: configHash,
            state: state.path,
            upstreamIp: upstreamIp,
            dnsServers: dnsServers,
            isXray: false,
            killSwitch: killSwitch,
          );
          if (!await _nativeTunIsReady(state)) {
            throw StateError(
              'Windows did not finish configuring the VPN routes.',
            );
          }
          await killSwitchBlock.release();
          _startTrafficMonitoring();
          return;
        }

        await hysteriaConfig.writeAsString(
          source['nebulaHysteriaConfig'] as String,
        );
        _hysteriaPid = await _startHidden(hysteria, <String>[
          'client',
          '-c',
          hysteriaConfig.path,
        ]);
        await Future<void>.delayed(const Duration(milliseconds: 750));
        if (!await _processIsRunning(_hysteriaPid!)) {
          throw StateError('Windows Hysteria2 stopped before connecting.');
        }
        await killSwitchBlock.release();
        return;
      }

      if (frontYaml != null) {
        final File yaml = File('${state.path}\\hysteria.yaml');
        // Its server pinned to the address the supervisor keeps outside
        // the tunnel, so the client's own packets cannot loop into it.
        await yaml.writeAsString(hysteriaPinnedConfig(frontYaml, upstreamIp));
        _hysteriaPid = await _startHidden(
          _runtimeBinary('hysteria.exe'),
          <String>['client', '-c', yaml.path],
        );
        if (!await _listening(hysteriaFront!)) {
          throw StateError('Windows Hysteria2 stopped before connecting.');
        }
      }

      final String xray = _runtimeBinary('xray.exe');
      final Map<String, dynamic> config = proxyOnly
          ? source
          : bridge != null
          ? withAetherBridge(
              _xrayTunConfig(source, proxyOnly, localNetworkDirect),
              bridge,
            )
          : dnsTunnel != null || frontYaml != null
          ? _xrayTunConfig(source, proxyOnly, localNetworkDirect)
          : windowsXrayPinnedUpstream(
              _xrayTunConfig(source, proxyOnly, localNetworkDirect),
              upstreamAddress!,
              upstreamIp,
            );
      final File configFile = File('${state.path}\\xray.json');
      final List<int> configHash = await windowsWriteHashed(
        configFile,
        jsonEncode(config),
      );

      if (proxyOnly) {
        _xrayPid = await _startHidden(xray, <String>[
          'run',
          '-c',
          configFile.path,
        ]);
        await killSwitchBlock.release();
        return;
      }

      // The kill switch allows what this session dials outside the
      // tunnel: over the DNS tunnel its resolvers (and DNS to them only),
      // over WARP Cloudflare's gateway blocks, Aether picking one of them;
      // otherwise the server. Off over WARP only where the far end is not
      // known beforehand: leaving through Psiphon, or WARP over IPv6.
      // It used to be off over WARP and the DNS tunnel altogether, with
      // nothing on screen saying so.
      _killSwitch =
          killSwitch &&
          (aether == null ||
              (!aetherArgs.contains('--psiphon') &&
                  _aetherIpVersion(aetherArgs) == 'v4'));
      if (killSwitch && !_killSwitch && killSwitchBlock.standing) {
        // Would connect with nothing blocked from here on.
        throw const BlockedByKillSwitch();
      }
      _xraySupervisorPid = await _startElevatedSupervisor(
        engine: xray,
        arguments: <String>['run', '-c', configFile.path],
        configHash: configHash,
        state: state.path,
        upstreamIp: upstreamIp,
        dnsServers: dnsServers,
        isXray: true,
        killSwitch: _killSwitch,
        killSwitchAllows: dnsTunnel != null
            ? bypass
            : aether != null
            ? kWarpGatewayIpv4
            : const <String>[],
        killSwitchDnsBlocked: dnsTunnel != null
            ? <String>[
                ...windowsKillSwitchBlockedIpv4(bypass, local: false),
                ...windowsAllIpv6,
              ]
            : const <String>[],
        bypass: bypass,
      );

      if (!await _nativeTunIsReady(state)) {
        throw StateError('Windows did not finish configuring the VPN routes.');
      }
      if (!await _tunAdapterIsUp()) {
        throw StateError('Windows did not create the Nebula VPN adapter.');
      }
      if (aetherEngine != null) {
        _aetherPid = await startAetherHidden(
          aetherEngine,
          aetherArgs,
          aetherReady,
          _log,
          abandoned: () => _abandoned,
          upstream: bridge!.upstream,
        );
      } else if (dnsTunnel == null && frontYaml == null) {
        // Not over WARP: its client dials through the tunnel's engine and
        // does not get over losing it.
        _swaps = 0;
        _swapBase = (
          running: config,
          next: (String encoded) => windowsXrayPinnedUpstream(
            _xrayTunConfig(
              jsonDecode(
                encoded.replaceAll(
                  ownResolver,
                  resolver ?? iranFallbackResolvers.first,
                ),
              ) as Map<String, dynamic>,
              proxyOnly,
              localNetworkDirect,
            ),
            upstreamAddress!,
            upstreamIp,
          ),
        );
      }
      await killSwitchBlock.release();
      _startTrafficMonitoring();
    } catch (_) {
      await stop();
      rethrow;
    }
  }

  /// Runs the tunnel's engine with [encodedConfig]'s rules and leaves the
  /// session up. False, with nothing touched, where more than the rules
  /// would have to change: the supervisor takes no more than those.
  Future<bool> swap(String encodedConfig) async {
    final Directory? state = _stateDirectory;
    final base = _swapBase;
    if (base == null || state == null || _swapping) {
      return false;
    }
    final Map<String, dynamic> next = base.next(encodedConfig);
    if (!windowsOnlyRulesDiffer(base.running, next)) {
      return false;
    }
    _swapping = true;
    try {
      final int number = ++_swaps;
      final String out = windowsSessionOutputs(state.path);
      await File('${state.path}\\next-$number.json')
          .writeAsString(jsonEncode(next), flush: true);
      await File('${state.path}\\swap-$number').create();
      final DateTime end = DateTime.now().add(const Duration(seconds: 60));
      while (DateTime.now().isBefore(end)) {
        if (await File('$out\\swapped-$number').exists()) {
          return true;
        }
        if (await File('$out\\refused-$number').exists() ||
            await File('$out\\runtime.error').exists() ||
            await File('$out\\stopped').exists()) {
          return false;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      return false;
    } finally {
      _swapping = false;
    }
  }

  /// Cancel pressed while [start] runs, which on a slow PC takes a minute:
  /// it asks for no permission any more, and a supervisor already launched
  /// finds the request to stop as soon as its engine is up. [start] then
  /// fails and clears up as after any other failure.
  void abandonStart() {
    _abandoned = true;
    final Directory? state = _stateDirectory;
    if (state == null) {
      return;
    }
    try {
      File('${state.path}\\${killSwitchBlock.keep ? 'hold' : 'stop'}')
          .createSync();
    } on FileSystemException {
      // Gone already, and the session with it.
    }
  }

  /// Has the session let go of everything but its block, for the next one to
  /// take over from. False when it has none to hold.
  Future<bool> _hold(int pid) async {
    final Directory state = _stateDirectory!;
    if (!await stillBlocking() || windowsProcessRunning(pid) == false) {
      return false;
    }
    final String out = windowsSessionOutputs(state.path);
    await File('${state.path}\\hold').create();
    for (int i = 0; i < 240 && !await File('$out\\held').exists(); i++) {
      if (windowsProcessRunning(pid) == false) {
        return false;
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    await killSwitchBlock.hand(_WindowsHeldSession(this, pid, state));
    return true;
  }

  Future<void> stop() async {
    _swapBase = null;
    _trafficTimer?.cancel();
    _trafficTimer = null;

    final int? localXrayPid = _xrayPid;
    _xrayPid = null;
    if (localXrayPid != null) {
      await _stopHidden(localXrayPid);
    }
    final int? pid = _xraySupervisorPid;
    _xraySupervisorPid = null;
    bool canDeleteState = true;
    if (pid != null && killSwitchBlock.keep && await _hold(pid)) {
      canDeleteState = false;
    } else if (pid != null) {
      try {
        canDeleteState = await _stopElevated(pid, _stateDirectory?.path);
        if (!canDeleteState && windowsProcessRunning(pid) == false) {
          // What the session left is still there (the permission to clean up
          // was declined): remembered, so [stillBlocking] says so and the
          // next stop asks again.
          _xraySupervisorPid = pid;
        }
      } on Object catch (error) {
        _logs.add('Unable to stop VPN supervisor: $error');
        appLog('Unable to stop VPN supervisor: $error');
      }
    }
    final int? hysteriaPid = _hysteriaPid;
    _hysteriaPid = null;
    if (hysteriaPid != null) {
      await _stopHidden(hysteriaPid);
    }
    final int? dnsTunnelPid = _dnsTunnelPid;
    _dnsTunnelPid = null;
    if (dnsTunnelPid != null) {
      await _stopHidden(dnsTunnelPid);
    }
    final int? aether = _aetherPid;
    _aetherPid = null;
    if (aether != null) {
      // With its tree: Psiphon, which Aether starts, outlives a killed
      // parent on Windows (measured).
      await _stopHidden(aether, tree: true);
    }
    final Directory? state = _stateDirectory;
    if (_xraySupervisorPid == null) {
      _stateDirectory = null;
    }
    if (canDeleteState && state != null && await state.exists()) {
      try {
        await state.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// A profile's real delay, as the Android plugin measures it: an xray.exe
  /// of its own with the probe's outbound, a request through it, timed.
  /// Hysteria2's probe carries the reference client's config, which is
  /// started first and measured through, as on Android.
  ///
  /// ponytail: the local HTTP inbound has no password, unlike the tunnel's,
  /// because it lives for one request on a random loopback port. Lock it like
  /// the tunnel's if probes ever run for longer.
  Future<int?> measureDelay(String config, {required String url}) =>
      _withProbe<int?>(config, -1, (HttpClient client) async {
        Future<int?> once() async {
          final Stopwatch watch = Stopwatch()..start();
          int? firstAnswer;
          // One deadline for the whole request. The proxy's own handshake
          // happens before any response, and against a server that never
          // answers it waited forever with the probe's xray.exe left running.
          final int status = await () async {
            final HttpClientResponse response = await (await client.getUrl(
              Uri.parse(url),
            )).close();
            firstAnswer = watch.elapsedMilliseconds;
            // Read to the end: a route can answer and then stall the body.
            await response.drain<void>();
            return response.statusCode;
          }().timeout(const Duration(seconds: 12));
          return status < 400 ? firstAnswer : -1;
        }

        // Twice over the same proxy, two seconds apart: a route that
        // carries the first request and drops what follows (WireGuard on
        // some networks) reads -1, not the first request's delay.
        final int? first = await once();
        if (first == null || first < 0) {
          return -1;
        }
        await Future<void>.delayed(const Duration(seconds: 2));
        final int? second = await once();
        return second == null || second < 0 ? -1 : first;
      });

  /// Megabits a second over a download of [url] through [config]'s
  /// outbound, as v2rayN's speed test: what arrived in at most ten seconds,
  /// so a route that stalls part way reads slow rather than failed.
  Future<double?> measureDownload(String config, {required String url}) =>
      _withProbe<double?>(config, -1, (HttpClient client) async {
        final Stopwatch watch = Stopwatch()..start();
        int got = 0;
        try {
          final HttpClientResponse response = await (await client.getUrl(
            Uri.parse(url),
          )).close().timeout(const Duration(seconds: 10));
          await for (final List<int> chunk in response.timeout(
            const Duration(seconds: 5),
          )) {
            got += chunk.length;
            if (watch.elapsed > const Duration(seconds: 10)) {
              break;
            }
          }
        } on Object {
          // What arrived before the stall still counts.
        }
        final double seconds = watch.elapsedMicroseconds / 1e6;
        return got == 0 || seconds == 0 ? -1 : got * 8 / seconds / 1e6;
      });

  Future<T> _withProbe<T>(
    String config,
    T failed,
    Future<T> Function(HttpClient client) use,
  ) async {
    final Directory state = await Directory.systemTemp.createTemp(
      'nebula-probe-',
    );
    final List<int> pids = <int>[];
    try {
      final Map<String, dynamic> source =
          jsonDecode(config) as Map<String, dynamic>;
      final String? hysteriaYaml =
          source.remove('nebulaHysteriaConfig') as String?;
      final int? hysteriaPort = source.remove('nebulaHysteriaPort') as int?;
      if (hysteriaYaml != null) {
        final File yaml = File('${state.path}\\hysteria.yaml');
        await yaml.writeAsString(hysteriaYaml);
        pids.add(
          await _startHidden(_runtimeBinary('hysteria.exe'), <String>[
            'client',
            '-c',
            yaml.path,
          ]),
        );
        if (hysteriaPort == null || !await _listening(hysteriaPort)) {
          return failed;
        }
      }
      final LocalProxy proxy = await LocalProxy.generate();
      final File xrayConfig = File('${state.path}\\xray.json');
      await xrayConfig.writeAsString(
        jsonEncode(<String, dynamic>{
          ...source,
          'inbounds': <Map<String, dynamic>>[probeInbound(proxy)],
        }),
      );
      pids.add(
        await _startHidden(_runtimeBinary('xray.exe'), <String>[
          'run',
          '-c',
          xrayConfig.path,
        ]),
      );
      if (!await _listening(proxy.port)) {
        return failed;
      }
      final HttpClient client = HttpClient()
        ..findProxy = ((Uri _) => httpProxyDirective(proxy))
        ..connectionTimeout = const Duration(seconds: 10);
      try {
        return await use(client);
      } finally {
        client.close(force: true);
      }
    } on Object {
      return failed;
    } finally {
      for (final int pid in pids) {
        await _stopHidden(pid);
      }
      try {
        await state.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// Whether something accepts on this loopback port within ten seconds.
  static Future<bool> _listening(int port) async {
    final DateTime deadline = DateTime.now().add(const Duration(seconds: 10));
    while (DateTime.now().isBefore(deadline)) {
      try {
        final Socket socket = await Socket.connect(
          InternetAddress.loopbackIPv4,
          port,
          timeout: const Duration(milliseconds: 300),
        );
        socket.destroy();
        return true;
      } on SocketException {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    return false;
  }

  Future<List<String>> logs() async => List<String>.unmodifiable(_logs);
  Future<bool> clearLogs() async {
    _logs.clear();
    return true;
  }

  void _startTrafficMonitoring() {
    _trafficTimer?.cancel();
    _trafficTimer = Timer.periodic(const Duration(seconds: 1), (_) async {
      final TunnelTraffic? reading = await WindowsNetworkMonitor.readTraffic();
      if (reading != null && !_trafficController.isClosed) {
        _trafficController.add(reading);
      }
    });
  }

  String _runtimeBinary(String name) =>
      _runtimeBinaryOrNull(name) ??
      (throw StateError(
        'Nebula runtime file "$name" is missing. Reinstall the app.',
      ));

  String? _runtimeBinaryOrNull(String name) {
    final String path = '$_runtimeDirectory\\$name';
    return File(path).existsSync() ? path : null;
  }

  Map<String, dynamic> _xrayTunConfig(
    Map<String, dynamic> config,
    bool proxyOnly,
    bool localNetworkDirect,
  ) => proxyOnly
      ? config
      : windowsXrayTunConfig(config, localNetworkDirect: localNetworkDirect);

  /// The IP version Aether's arguments ask for: v4 unless `--ip` says.
  /// [args], with either IP version narrowed to IPv4 under the kill switch:
  /// it knows WARP's IPv4 gateways, and would be off for the other. Automatic
  /// asks for either, so with it the kill switch never came on.
  @visibleForTesting
  static List<String> aetherArgsFor(
    List<String> args, {
    required bool killSwitch,
  }) => killSwitch && _aetherIpVersion(args) == WarpIpVersion.both.core
      ? <String>[
          for (final (int i, String arg) in args.indexed)
            i > 0 && args[i - 1] == '--ip' ? WarpIpVersion.v4.core : arg,
        ]
      : args;

  static String _aetherIpVersion(List<String> args) {
    final int at = args.indexOf('--ip');
    return at < 0 || at + 1 >= args.length ? 'v4' : args[at + 1];
  }

  String? _upstreamAddress(Map<String, dynamic> source, bool isHysteria) {
    try {
      final List<dynamic> outbounds = source['outbounds'] as List<dynamic>;
      final Map<String, dynamic> settings =
          (outbounds.first as Map<String, dynamic>)['settings']
              as Map<String, dynamic>;
      // VLESS and VMess name their server under vnext; Hysteria2 and
      // Shadowsocks under servers. Reading only vnext, every Shadowsocks-2022
      // connect on Windows ended in "could not resolve the VPN server
      // address" before it dialled anything.
      final Object? servers = settings['vnext'] ?? settings['servers'];
      // MASQUE (WARP inside Xray) names its endpoint in the settings.
      if (servers == null) {
        return settings['address'] as String?;
      }
      return ((servers as List<dynamic>).first
              as Map<String, dynamic>)['address']
          as String?;
    } on Object {
      return null;
    }
  }

  Future<int> _startElevatedSupervisor({
    required String engine,
    required List<String> arguments,
    required List<int> configHash,
    required String state,
    required String upstreamIp,
    required List<String> dnsServers,
    required bool isXray,
    bool killSwitch = false,
    List<String> killSwitchAllows = const <String>[],
    List<String> killSwitchDnsBlocked = const <String>[],
    List<String> bypass = const <String>[],
  }) async {
    if (_abandoned) {
      throw StateError('Cancelled before the tunnel started.');
    }
    final bool v6 = upstreamIp.contains(':');
    final String supervisorArguments = <String>[
      windowsPowerShellLiteral(engine),
      windowsPowerShellLiteral(jsonEncode(arguments)),
      windowsPowerShellLiteral(state),
      windowsPowerShellLiteral(upstreamIp),
      windowsPowerShellLiteral(jsonEncode(dnsServers)),
      '$pid',
      isXray ? "'true'" : "'false'",
      killSwitch ? "'true'" : "'false'",
      windowsPowerShellLiteral(
        jsonEncode(<String>[
          if (killSwitch)
            ...windowsKillSwitchBlockedIpv4(
              killSwitchAllows.isEmpty && !v6
                  ? <String>[upstreamIp]
                  : killSwitchAllows,
            ),
          if (killSwitch)
            ...windowsKillSwitchBlockedIpv6(v6 ? upstreamIp : null),
        ]),
      ),
      windowsPowerShellLiteral(jsonEncode(bypass)),
      windowsPowerShellLiteral(
        jsonEncode(killSwitch ? killSwitchDnsBlocked : const <String>[]),
      ),
      '-ConfigSha256 ${windowsHex(configHash)}',
    ].join(' ');
    final String launch =
        '''
\$ErrorActionPreference = 'Stop'
\$child = ${await supervisorLaunch(state, supervisorArguments)} -PassThru
\$child.Id
''';
    final ProcessResult result = await Process.run('powershell.exe', <String>[
      '-NoProfile',
      '-NonInteractive',
      '-WindowStyle',
      'Hidden',
      '-EncodedCommand',
      windowsEncodedCommand(launch),
    ]);
    if (result.exitCode != 0) {
      throw StateError('Windows VPN permission was not granted.');
    }
    final int? supervisorPid = int.tryParse((result.stdout as String).trim());
    if (supervisorPid == null) {
      throw StateError('Windows did not start the VPN tunnel.');
    }
    return supervisorPid;
  }

  /// The Start-Process call that runs the supervisor elevated with
  /// [arguments]. Script and arguments are files in [state], run only while
  /// they are still what was written: that folder is the person's own, so
  /// another program of theirs could swap them while the permission prompt is
  /// open. The arguments too, as they can be long -- with the kill switch,
  /// each of the DNS tunnel's resolvers is in three lists -- and on the
  /// command line, encoded twice, some 50 resolvers passed what Windows takes.
  @visibleForTesting
  static Future<String> supervisorLaunch(String state, String arguments) async {
    Future<String> checked(String name, String script) async {
      final File file = File('$state\\$name');
      return windowsCheckedScript(
        file.path,
        await windowsWriteHashed(file, script),
      );
    }

    final String supervisor = await checked(
      'elevated-supervisor.ps1',
      windowsVpnSupervisorScript,
    );
    final String session = await checked(
      'session.ps1',
      '$supervisor $arguments',
    );
    return windowsElevatedLaunch(
      '-NoProfile -NonInteractive -WindowStyle Hidden '
      '-ExecutionPolicy Bypass -EncodedCommand ${windowsEncodedCommand(session)}',
    );
  }

  /// Undoes what a supervisor ended outright left behind, which takes one
  /// more permission prompt. True when nothing is left.
  Future<bool> _cleanUpAfter(String state) async {
    final String launch = await supervisorLaunch(
      state,
      '-State ${windowsPowerShellLiteral(state)} -CleanUp true',
    );
    await Process.run('powershell.exe', <String>[
      '-NoProfile',
      '-NonInteractive',
      '-WindowStyle',
      'Hidden',
      '-EncodedCommand',
      windowsEncodedCommand('$launch -Wait'),
    ]);
    return File('${windowsSessionOutputs(state)}\\stopped').exists();
  }

  Future<bool> _nativeTunIsReady(Directory state) async {
    final String out = windowsSessionOutputs(state.path);
    debugLog('engine log: $out\\engine.err (kept a day)');
    // PowerShell and its network commands alone took 45 s on a slow PC; a
    // supervisor that fails says so itself, long before this.
    final DateTime deadline = DateTime.now().add(const Duration(seconds: 100));
    while (DateTime.now().isBefore(deadline)) {
      final File failure = File('$out\\startup.error');
      if (await failure.exists()) {
        final String message = (await failure.readAsString()).trim();
        throw StateError(
          message.startsWith('Windows ')
              ? message
              : 'Windows could not configure the VPN tunnel.',
        );
      }
      if (await File('$out\\routes-ready').exists() &&
          await _tunAdapterIsUp()) {
        return true;
      }
      if (await File('$out\\stopped').exists() ||
          windowsProcessRunning(_xraySupervisorPid!) == false) {
        return false;
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    return false;
  }

  /// Whether the kill switch's block is in place, the tunnel or not: the
  /// supervisor has set the session up and not yet undone it.
  Future<bool> stillBlocking() async {
    final Directory? state = _stateDirectory;
    if (!_killSwitch || state == null) {
      return false;
    }
    final String out = windowsSessionOutputs(state.path);
    return await File('$out\\routes-ready').exists() &&
        !await File('$out\\stopped').exists();
  }

  Future<bool> engineRestarting() async {
    final Directory? state = _stateDirectory;
    final int? pid = _xraySupervisorPid;
    return state != null &&
        pid != null &&
        await File(
          '${windowsSessionOutputs(state.path)}\\restarting',
        ).exists() &&
        // One ended outright leaves its files.
        windowsProcessRunning(pid) != false;
  }

  Future<void> forbidRestart() async {
    final Directory? state = _stateDirectory;
    if (state != null) {
      await File('${state.path}\\no-restart').create();
    }
  }

  /// Whether every process this runtime started is still alive; null when
  /// it started none (nothing running, or a tunnel adopted from an earlier
  /// run whose processes this instance never learned).
  Future<bool?> engineRunning() async {
    final Directory? state = _stateDirectory;
    if (state != null &&
        await File('${windowsSessionOutputs(state.path)}\\runtime.error')
            .exists()) {
      // The engine died. With the kill switch on its supervisor runs on to
      // hold the block, and must not read as an engine still working.
      return false;
    }
    final List<int> pids = <int>[
      ?_xraySupervisorPid,
      ?_xrayPid,
      ?_hysteriaPid,
      ?_dnsTunnelPid,
      ?_aetherPid,
    ];
    if (pids.isEmpty) {
      return null;
    }
    for (final int pid in pids) {
      if (!await _processIsRunning(pid)) {
        return false;
      }
    }
    return true;
  }

  // Unknown counts as running: never a tunnel taken down on a guess.
  Future<bool> _processIsRunning(int pid) async =>
      windowsProcessRunning(pid) ?? true;

  /// Writes the DNS tunnel's config (it holds the tunnel key) and resolver
  /// list into this session's folder, starts the engine, and waits until it
  /// accepts on its port: it tests its resolvers first, which takes seconds.
  Future<int> _startDnsTunnel(
    Map<String, dynamic> tunnel,
    Directory state,
  ) async {
    final String? engine = _runtimeBinaryOrNull(
      dnsTunnelDesktopBinary(tunnel['engine'] as String? ?? 'cottendns'),
    );
    if (engine == null) {
      throw StateError('The bundled DNS tunnel engine is missing.');
    }
    final File config = File('${state.path}\\dns_tunnel.toml');
    final File resolvers = File('${state.path}\\dns_tunnel_resolvers.txt');
    await config.writeAsString(tunnel['config'] as String? ?? '');
    await resolvers.writeAsString(tunnel['resolvers'] as String? ?? '');
    final int pid = await _startHidden(
      engine,
      dnsTunnelLaunchArgs(
        tunnel,
        config: config.path,
        resolvers: resolvers.path,
      ),
      environment: dnsTunnelEnvironment(tunnel),
    );
    final int port = tunnel['port'] as int;
    final DateTime deadline = DateTime.now().add(const Duration(seconds: 90));
    while (!_abandoned && DateTime.now().isBefore(deadline)) {
      try {
        final Socket socket = await Socket.connect(
          InternetAddress.loopbackIPv4,
          port,
          timeout: const Duration(seconds: 1),
        );
        socket.destroy();
        return pid;
      } on SocketException {
        if (!await _processIsRunning(pid)) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }
    await _stopHidden(pid);
    throw StateError('The DNS tunnel found no working resolver.');
  }

  /// Starts one of the bundled engines with no window and no pipes back to
  /// this app, and returns its process id.
  ///
  /// It used to go through a PowerShell script that could never have worked:
  /// its `$Error` parameter is PowerShell's own read-only variable, so the
  /// script failed before starting anything, and local proxy mode on Windows
  /// never ran. Once that was fixed the call hung instead -- the engine
  /// inherited PowerShell's output pipe and kept it open for as long as it
  /// ran. Detached, Windows gives the engine no console and nothing to
  /// inherit, and Dart quotes each argument itself.
  Future<int> _startHidden(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
  }) async {
    final Process process = await Process.start(
      executable,
      arguments,
      workingDirectory: File(executable).parent.path,
      environment: environment,
      mode: ProcessStartMode.detached,
    );
    return process.pid;
  }

  Future<bool> _stopElevated(int pid, String? statePath) async {
    if (statePath != null) {
      await File('$statePath\\stop').create();
      // Its clean-up is a dozen PowerShell commands: 29 s on a slow PC.
      for (int attempt = 0; attempt < 240; attempt++) {
        if (windowsProcessRunning(pid) == false) {
          final String out = windowsSessionOutputs(statePath);
          return await File('$out\\stopped').exists() ||
              !await File('$out\\supervisor.pid').exists() ||
              await _cleanUpAfter(statePath);
        }
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
    _logs.add('Windows tunnel supervisor did not stop cleanly.');
    appLog('Windows tunnel supervisor did not stop cleanly.');
    return false;
  }

  Future<void> _stopHidden(int pid, {bool tree = false}) async {
    await Process.run('taskkill.exe', <String>[
      '/PID',
      '$pid',
      if (tree) '/T',
      '/F',
    ]);
    for (int attempt = 0; attempt < 12; attempt++) {
      if (windowsProcessRunning(pid) == false) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  Future<bool> _tunAdapterIsUp() => WindowsNetworkMonitor.isAdapterUp();
}

/// The session of [name], whose block outlived an app that ended without
/// asking for its end. Null when it left none.
Future<HeldSession?> windowsLeftSession(String name) async {
  final Directory state = Directory('${Directory.systemTemp.path}\\$name');
  final Directory out = Directory(windowsSessionOutputs(state.path));
  Future<bool> says(String file) => File('${out.path}\\$file').exists();
  for (int i = 0; i < 80; i++) {
    if (!await says('blocking') || await says('stopped')) {
      return null;
    }
    final int? pid = int.tryParse(
      await File('${out.path}\\supervisor.pid').readAsString(),
    );
    if (pid == null) {
      return null;
    }
    // Ended outright as well, it left its rules: [HeldSession.end] removes
    // them.
    if (await says('held') || windowsProcessRunning(pid) == false) {
      return _WindowsHeldSession(
        WindowsXrayRuntime(),
        pid,
        state,
        await answersIn(out, 'allowed-') +
            await answersIn(out, 'refused-allow-'),
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  return null;
}

class _WindowsHeldSession implements HeldSession {
  _WindowsHeldSession(this._runtime, this._pid, this._state, [this._asked = 0]);

  final WindowsXrayRuntime _runtime;
  final int _pid;
  final Directory _state;

  /// The number of the last request, which the supervisor counts on from.
  int _asked;

  @override
  Future<void> allow(List<String> addresses, {bool dns = false}) async {
    if (windowsProcessRunning(_pid) == false) {
      if (addresses.isEmpty) {
        return;
      }
      // Nobody to ask, and the next session's supervisor would take these
      // rules away before it has its own.
      throw const BlockedByKillSwitch();
    }
    bool v6(String address) => address.contains(':');
    final List<String> ipv4 = <String>[
      for (final String address in addresses)
        if (!v6(address)) address,
    ];
    final String name = 'allow-${++_asked}.json';
    final File ask = File('${_state.path}\\$name.new');
    await ask.writeAsString(
      jsonEncode(<String, List<String>>{
        'blocked': <String>[
          ...windowsKillSwitchBlockedIpv4(ipv4),
          ...windowsKillSwitchBlockedIpv6(addresses.where(v6).firstOrNull),
        ],
        'dns': <String>[
          if (dns) ...<String>[
            ...windowsKillSwitchBlockedIpv4(ipv4, local: false),
            ...windowsAllIpv6,
          ],
        ],
      }),
      flush: true,
    );
    await ask.rename('${_state.path}\\$name');
    final String out = windowsSessionOutputs(_state.path);
    for (int i = 0; i < 100; i++) {
      if (await File('$out\\allowed-$_asked').exists()) {
        return;
      }
      if (await File('$out\\refused-allow-$_asked').exists()) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    appLog('kill switch: the held block did not take what to let out');
  }

  @override
  Future<bool> end() async {
    if (!await _runtime._stopElevated(_pid, _state.path)) {
      return false;
    }
    try {
      await _state.delete(recursive: true);
    } on FileSystemException {
      // Swept at the next start.
    }
    return true;
  }
}
