import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../network/dns_tunnel_engine.dart';
import '../network/own_resolver.dart';
import '../platform/owned_process.dart';
import '../routing/tunnel_routes.dart';
import '../tunnel/kill_switch_block.dart';
import '../tunnel/tunnel_traffic.dart';
import '../warp/desktop_aether.dart';
import 'linux_tunnel_config.dart';
import 'linux_vpn_supervisor.dart';
import 'local_proxy.dart';
import 'windows_tunnel_config.dart';
import 'xray_tunnel_controller.dart';

/// Linux implementation for Xray-backed profiles: the bundled xray with its
/// own TUN, set up by a root helper started through pkexec. See
/// [linuxVpnSupervisorScript] and [linuxXrayTunConfig].
class LinuxXrayTunnelController implements XrayTunnelController {
  LinuxXrayTunnelController({LinuxXrayRuntime? runtime})
    : _runtime = runtime ?? LinuxXrayRuntime();

  final LinuxXrayRuntime _runtime;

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
    routes: routes,
  );

  @override
  void abandonStart() => _runtime.abandonStart();

  @override
  Future<bool> swapConfig(String xrayConfigJson) =>
      _runtime.swap(xrayConfigJson);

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

typedef _SwapBase = ({String aether, String? host, String? upstreamIp});

class LinuxXrayRuntime {
  /// [runtimeDirectory] holds xray and its geo files; the app bundle's by
  /// default.
  LinuxXrayRuntime({String? runtimeDirectory})
    : _runtimeDirectory = runtimeDirectory ?? desktopRuntimeDirectory();

  final String _runtimeDirectory;
  Directory? _state;
  bool _killSwitch = false;
  int? _localXrayPid;
  int? _dnsTunnelPid;
  int? _hysteriaFrontPid;
  Process? _aether;

  /// What the running tunnel was set up around, null while there is none
  /// whose engine can be swapped. See [swap].
  _SwapBase? _swapBase;
  int _swaps = 0;

  /// The network's own resolver, asked before the tunnel's replaced it.
  String? _ownResolver;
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
    if (await linuxTunnelUp()) {
      _startTrafficMonitoring();
    }
  }

  /// A start under way is not wanted any more: the engines that search for
  /// minutes stop searching, and [start] then fails and clears up.
  bool _abandoned = false;

  void abandonStart() => _abandoned = true;

  Future<void> start(
    String encodedConfig, {
    required bool proxyOnly,
    bool killSwitch = false,
    List<String>? routes,
  }) async {
    _abandoned = false;
    if (killSwitch && proxyOnly && killSwitchBlock.standing) {
      // A local proxy has no block: this would open everything.
      throw const BlockedByKillSwitch();
    }
    await stop();
    _ownResolver = await networkResolver();
    final Map<String, dynamic> source = jsonDecode(
      await withOwnResolver(encodedConfig, find: () async => _ownResolver),
    ) as Map<String, dynamic>;
    // Hysteria2 with Xray in front of its client (routing to do): the client
    // runs as the person, outside the tunnel, on its own port.
    final int? hysteriaFront = source.remove('nebulaHysteriaFront') as int?;
    final String? frontYaml = hysteriaFront == null
        ? null
        : source.remove('nebulaHysteriaConfig') as String?;
    final String? hysteriaYaml = source['nebulaHysteriaConfig'] as String?;
    final Directory state = await linuxPrivateTemp('nebula-tun-');
    _state = state;
    _killSwitch = killSwitch;
    try {
      String? frontIp;
      if (frontYaml != null) {
        frontIp = await resolveServerAddress(hysteriaServerHost(frontYaml));
        if (frontIp == null) {
          throw StateError('Linux could not resolve the VPN server address.');
        }
        await killSwitchBlock.allow(<String>[frontIp]);
        final File yaml = File('${state.path}/hysteria-front.yaml');
        await yaml.writeAsString(
          hysteriaPinnedConfig(frontYaml, frontIp, platform: 'Linux'),
        );
        _hysteriaFrontPid = await _startQuiet(
          await _runtimeBinary('hysteria'),
          <String>['client', '-c', yaml.path],
        );
        if (!await _listening(hysteriaFront!)) {
          throw StateError('Linux Hysteria2 stopped before connecting.');
        }
      }
      if (hysteriaYaml != null) {
        await _startHysteria(
          source,
          hysteriaYaml,
          state,
          proxyOnly: proxyOnly,
          killSwitch: killSwitch,
          localNetworkDirect: routesSkipLocalNetwork(routes),
        );
        await killSwitchBlock.release();
        return;
      }
      // The DNS tunnel's engine runs first, as the person, on loopback;
      // Xray's outbound dials it, and its resolvers leave around the tunnel.
      final Map<String, dynamic>? dnsTunnel =
          source.remove('nebulaDnsTunnel') as Map<String, dynamic>?;
      if (dnsTunnel != null && !proxyOnly) {
        dnsTunnel['resolvers'] = dnsTunnelRoutableResolvers(
          dnsTunnel['resolvers'] as String? ?? '',
        );
      }
      // The Hysteria2 client cannot mark its sockets either: its server
      // leaves around the tunnel like the DNS tunnel's resolvers.
      final List<String> bypass = dnsTunnel == null
          ? <String>[?frontIp]
          : dnsTunnelResolverIpv4s(dnsTunnel['resolvers'] as String? ?? '');
      if (dnsTunnel != null) {
        if (!proxyOnly && bypass.isEmpty) {
          throw StateError('No IPv4 resolver to reach the DNS tunnel through.');
        }
        await killSwitchBlock.allow(bypass, dns: true);
        _dnsTunnelPid = await _startDnsTunnel(dnsTunnel, state);
      }
      // Cloudflare WARP, as on Windows (desktop_aether.dart): registered
      // first; in a full tunnel started after it, through the bridge, whose
      // outbound carries the tunnel's mark.
      final Map<String, dynamic>? aether =
          source.remove('nebulaAether') as Map<String, dynamic>?;
      final List<String> aetherArgs = <String>[
        for (final dynamic arg in (aether?['args'] as List<dynamic>?) ?? [])
          arg as String,
      ];
      final String aetherReady =
          aether?['ready'] as String? ?? 'socks5 server listening';
      final String? aetherEngine = aether == null
          ? null
          : await _runtimeBinary('aether');
      if (aetherArgs.contains('--psiphon')) {
        // Run by Aether from beside it; this sets its executable bit.
        await _runtimeBinary('psiphon-tunnel-core');
      }
      if (aetherEngine != null) {
        await registerAether(
          aetherEngine,
          aetherArgs,
          _log,
          abandoned: () => _abandoned,
        );
        if (proxyOnly) {
          _aether = await startAether(
            aetherEngine,
            aetherArgs,
            aetherReady,
            _log,
            abandoned: () => _abandoned,
          );
        }
      }
      final String xray = await _runtimeBinary('xray');
      final File configFile = File('${state.path}/xray.json');
      if (proxyOnly) {
        await configFile.writeAsString(jsonEncode(source));
        _localXrayPid = await _startQuiet(xray, <String>[
          'run',
          '-c',
          configFile.path,
        ]);
        await killSwitchBlock.release();
        return;
      }
      final List<String> resolvers = windowsTunnelDnsServers(source);
      final Map<String, dynamic> routed;
      String? host;
      String? upstreamIp;
      if (dnsTunnel != null || aether != null || frontIp != null) {
        routed = source;
      } else {
        host = _upstreamAddress(source);
        upstreamIp =
            pinnedUpstream(source, host) ?? await resolveServerAddress(host);
        if (host == null || upstreamIp == null) {
          throw StateError('Linux could not resolve the VPN server address.');
        }
        routed = windowsXrayPinnedUpstream(source, host, upstreamIp);
      }
      final AetherBridge? bridge = aether == null
          ? null
          : AetherBridge((aether['port'] as int) + 1);
      await configFile.writeAsString(
        jsonEncode(linuxXrayTunConfig(routed, resolvers)),
      );
      final File? bridgeFile = bridge == null
          ? null
          : File('${state.path}/bridge.json');
      await bridgeFile?.writeAsString(
        jsonEncode(aetherBridgeConfig(bridge!, mark: linuxTunnelMark)),
      );
      await startLinuxVpnHelper(
        engine: xray,
        config: configFile,
        dnsServers: resolvers,
        // Over the DNS tunnel the kill switch lets its resolvers out too:
        // its engine runs as the person and cannot mark its sockets. WARP
        // needs nothing: Aether's traffic is marked.
        killSwitch: killSwitch,
        killSwitchAllows: bypass,
        bridge: bridgeFile,
        // "Allow local network": private networks keep the normal routes.
        // Only the subnet the machine sits on did before, by its own route.
        bypass: <String>[
          ...bypass,
          if (routesSkipLocalNetwork(routes)) ...kPrivateRanges,
        ],
      );
      if (aetherEngine != null) {
        _aether = await startAether(
          aetherEngine,
          aetherArgs,
          aetherReady,
          _log,
          abandoned: () => _abandoned,
          upstream: bridge!.upstream,
        );
      }
      if (dnsTunnel == null && frontIp == null) {
        _swaps = 0;
        _swapBase = (
          aether: jsonEncode(aether),
          host: host,
          upstreamIp: upstreamIp,
        );
      }
      await killSwitchBlock.release();
      _startTrafficMonitoring();
    } catch (_) {
      await stop();
      rethrow;
    }
  }

  /// Hysteria2 runs its own engine, as on Windows; the helper routes its
  /// TUN as it does Xray's, the server's resolved address left out.
  Future<void> _startHysteria(
    Map<String, dynamic> source,
    String yaml,
    Directory state, {
    required bool proxyOnly,
    required bool killSwitch,
    bool localNetworkDirect = false,
  }) async {
    final String hysteria = await _runtimeBinary('hysteria');
    final File configFile = File('${state.path}/hysteria.yaml');
    if (proxyOnly) {
      await configFile.writeAsString(yaml);
      _localXrayPid = await _startQuiet(hysteria, <String>[
        'client',
        '-c',
        configFile.path,
      ]);
      return;
    }
    final String? upstreamIp = await resolveServerAddress(
      _upstreamAddress(source),
    );
    if (upstreamIp == null) {
      throw StateError('Linux could not resolve the VPN server address.');
    }
    await killSwitchBlock.allow(<String>[upstreamIp]);
    await configFile.writeAsString(
      windowsHysteriaFullTunnelConfig(
        yaml,
        upstreamIp,
        interfaceName: linuxTunnelInterface,
        platform: 'Linux',
        route: false,
      ),
    );
    await startLinuxVpnHelper(
      engine: hysteria,
      config: configFile,
      dnsServers: windowsTunnelDnsServers(source),
      killSwitch: killSwitch,
      bypass: localNetworkDirect ? kPrivateRanges : const <String>[],
    );
    _startTrafficMonitoring();
  }

  /// Runs the tunnel's xray with [encodedConfig] and leaves the rest up.
  /// Only where nothing else has to change with it: the same server and the
  /// same Aether.
  Future<bool> swap(String encodedConfig) async {
    final _SwapBase? base = _swapBase;
    final Directory? state = _state;
    if (base == null || state == null || _swapping) {
      return false;
    }
    final Map<String, dynamic> source = jsonDecode(
      await withOwnResolver(encodedConfig, find: () async => _ownResolver),
    ) as Map<String, dynamic>;
    final Object? aether = source.remove('nebulaAether');
    if (source.containsKey('nebulaHysteriaConfig') ||
        source.containsKey('nebulaHysteriaFront') ||
        source.containsKey('nebulaDnsTunnel') ||
        jsonEncode(aether) != base.aether) {
      return false;
    }
    final List<String> resolvers = windowsTunnelDnsServers(source);
    if (aether == null && _upstreamAddress(source) != base.host) {
      return false;
    }
    _swapping = true;
    try {
      return await swapLinuxVpnEngine(
        state,
        ++_swaps,
        jsonEncode(
          linuxXrayTunConfig(
            aether == null
                ? windowsXrayPinnedUpstream(
                    source,
                    base.host!,
                    base.upstreamIp!,
                  )
                : source,
            resolvers,
          ),
        ),
        resolvers,
      );
    } finally {
      _swapping = false;
    }
  }

  Future<void> stop() async {
    _swapBase = null;
    _trafficTimer?.cancel();
    _trafficTimer = null;
    final int? local = _localXrayPid;
    _localXrayPid = null;
    if (local != null) {
      Process.killPid(local);
    }
    for (final int? child in <int?>[_dnsTunnelPid, _hysteriaFrontPid]) {
      if (child != null) {
        Process.killPid(child);
      }
    }
    _dnsTunnelPid = null;
    _hysteriaFrontPid = null;
    if (_aether != null) {
      _aether!.kill(ProcessSignal.sigkill);
      killStrayPsiphon('linux_runtime/psiphon-tunnel-core');
    }
    _aether = null;
    final Directory? state = _state;
    _state = null;
    if (state != null) {
      await endLinuxVpnSession(state, killSwitch: _killSwitch);
    }
  }

  Future<bool> stillBlocking() async =>
      _killSwitch && await linuxHelperBlocking(_state);

  Future<bool> engineRestarting() => linuxEngineRestarting(_state);

  Future<void> forbidRestart() async {
    final Directory? state = _state;
    if (state != null) {
      await File('${state.path}/no-restart').create();
    }
  }

  Future<bool?> engineRunning() async {
    final Directory? state = _state;
    // Between two engines there is none, and nothing is wrong.
    if (state == null || _swapping) {
      return null;
    }
    final int? enginePid =
        _localXrayPid ??
        int.tryParse(
          await File('${linuxSessionOutputs(state.path)}/xray.pid')
              .readAsString()
              .catchError((Object _) => ''),
        );
    for (final int? child in <int?>[
      _aether?.pid,
      _dnsTunnelPid,
      _hysteriaFrontPid,
    ]) {
      if (child != null && !await Directory('/proc/$child').exists()) {
        return false;
      }
    }
    return enginePid == null ? null : Directory('/proc/$enginePid').exists();
  }

  /// A real request through [config]'s outbound, as on Windows: a local
  /// xray of its own with an HTTP inbound, no root needed.
  Future<int?> measureDelay(String config, {required String url}) =>
      _withProbe<int?>(config, -1, (HttpClient client) async {
        Future<int?> once() async {
          final Stopwatch watch = Stopwatch()..start();
          int? firstAnswer;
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
    final Directory state = await linuxPrivateTemp('nebula-probe-');
    int? probePid;
    try {
      final Map<String, dynamic> source =
          jsonDecode(config) as Map<String, dynamic>;
      if (source.containsKey('nebulaHysteriaConfig')) {
        // Not measurable here (both callers' T is nullable): unknown, not
        // failed.
        return null as T;
      }
      final LocalProxy proxy = await LocalProxy.generate();
      final File file = File('${state.path}/xray.json');
      await file.writeAsString(
        jsonEncode(<String, dynamic>{
          ...source,
          'inbounds': <Map<String, dynamic>>[probeInbound(proxy)],
        }),
      );
      probePid = await _startQuiet(await _runtimeBinary('xray'), <String>[
        'run',
        '-c',
        file.path,
      ]);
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
      if (probePid != null) {
        Process.killPid(probePid);
      }
      try {
        await state.delete(recursive: true);
      } on FileSystemException {
        // Swept at the next start.
      }
    }
  }

  Future<List<String>> logs() async => List<String>.unmodifiable(_logs);

  Future<bool> clearLogs() async {
    _logs.clear();
    return true;
  }

  void _startTrafficMonitoring() {
    _trafficTimer?.cancel();
    _trafficTimer = Timer.periodic(const Duration(seconds: 1), (_) async {
      final TunnelTraffic? reading = await linuxTunnelTraffic();
      if (reading != null && !_trafficController.isClosed) {
        _trafficController.add(reading);
      }
    });
  }

  /// Writes the DNS tunnel's config (it holds the tunnel key) and resolver
  /// list into this session's private folder, starts the engine, and waits
  /// until it accepts on its port: it tests its resolvers first.
  Future<int> _startDnsTunnel(
    Map<String, dynamic> tunnel,
    Directory state,
  ) async {
    final String engine = await _runtimeBinary(
      dnsTunnelDesktopBinary(tunnel['engine'] as String? ?? 'cottendns'),
    );
    final File config = File('${state.path}/dns_tunnel.toml');
    final File resolvers = File('${state.path}/dns_tunnel_resolvers.txt');
    await config.writeAsString(tunnel['config'] as String? ?? '');
    await resolvers.writeAsString(tunnel['resolvers'] as String? ?? '');
    final int pid = await _startQuiet(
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
        if (!await Directory('/proc/$pid').exists()) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    }
    Process.killPid(pid);
    throw StateError('The DNS tunnel found no working resolver.');
  }

  /// The bundled engine. Flutter copies assets without their executable
  /// bit, so the bit is set here when the bundle allows it.
  Future<String> _runtimeBinary(String name) async {
    final String path = '$_runtimeDirectory/$name';
    if (!await File(path).exists()) {
      throw StateError(
        'Nebula runtime file "$name" is missing. Reinstall the app.',
      );
    }
    await Process.run('chmod', <String>['u+x', path]);
    return path;
  }

  static Future<int> _startQuiet(
    String executable,
    List<String> args, {
    Map<String, String>? environment,
  }) async {
    final (String command, List<String> arguments) = ownedCommand(
      executable,
      args,
    );
    final Process process = await Process.start(
      command,
      arguments,
      workingDirectory: File(executable).parent.path,
      environment: environment,
      mode: ProcessStartMode.detached,
    );
    return process.pid;
  }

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

  static String? _upstreamAddress(Map<String, dynamic> source) {
    try {
      final List<dynamic> outbounds = source['outbounds'] as List<dynamic>;
      final Map<String, dynamic> settings =
          (outbounds.first as Map<String, dynamic>)['settings']
              as Map<String, dynamic>;
      // VLESS names its server under vnext, Hysteria2 under servers.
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
}
