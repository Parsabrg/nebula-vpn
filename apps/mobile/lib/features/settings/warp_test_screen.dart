import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/diagnostics/speed_test.dart';
import '../../core/settings/advanced_settings_controller.dart';
import '../../core/storage/storage_providers.dart';
import '../../core/theme/color_tokens.dart';
import '../../core/warp/warp_settings.dart';
import '../../core/warp/warp_xray.dart';
import '../../core/widgets/nebula/nebula_controls.dart';
import '../../core/widgets/nebula/nebula_page.dart';
import '../../core/widgets/nebula/nebula_rows.dart';
import '../../core/xray/local_proxy.dart';
import '../../l10n/app_localizations.dart';
import '../devices/devices_controller.dart';
import '../devices/devices_state.dart';

/// The speed of the connection that is up: less data than the speed test of
/// Diagnostics, since every route is measured.
final warpSpeedProvider = Provider<Future<SpeedReport> Function()>(
  (Ref ref) => () {
    final route = ref.read(devicesControllerProvider.notifier).measurementRoute;
    return SpeedTest(
      download: Uri.parse('https://speed.cloudflare.com/__down?bytes=5000000'),
      uploadBytes: 2 * 1024 * 1024,
      // Each way waits for this one, and a stalled upload takes the longest.
      limit: const Duration(seconds: 4),
      proxy: route == null ? null : httpProxyDirective(route.proxy),
    ).run();
  },
);

typedef _Result = ({
  WarpRoute route,
  bool connected,
  String? sni,
  SpeedReport? speed,
});

/// Connects WARP over each route in turn, shows which carry data both ways,
/// and uses the one that is tapped. Nothing changes otherwise.
class WarpTestScreen extends ConsumerStatefulWidget {
  const WarpTestScreen({super.key});

  @override
  ConsumerState<WarpTestScreen> createState() => _WarpTestScreenState();
}

class _WarpTestScreenState extends ConsumerState<WarpTestScreen> {
  /// Kept from initState: leaving the screen stops the test, and `ref` is
  /// gone by then.
  late final DevicesController _devices = ref.read(
    devicesControllerProvider.notifier,
  );
  final List<_Result> _results = <_Result>[];
  WarpRoute? _running;
  String? _deviceId;
  bool _stopped = false;

  @override
  void initState() {
    super.initState();
    _devices;
  }

  @override
  void dispose() {
    if (_running != null) {
      _stopped = true;
      // After this frame: it changes what other screens show.
      final String? deviceId = _deviceId;
      if (deviceId != null) {
        Future<void>.microtask(() => _devices.stopWarpTry(deviceId));
      }
    }
    super.dispose();
  }

  void _stop(String deviceId) {
    setState(() => _stopped = true);
    unawaited(_devices.stopWarpTry(deviceId));
  }

  Future<void> _run(String deviceId) async {
    _deviceId = deviceId;
    final WarpSettings warp = ref.read(advancedSettingsControllerProvider).warp;
    final List<WarpRoute> offered = warpRouteOrder(warp, hasKeys: true);
    setState(() {
      _results.clear();
      _stopped = false;
    });
    // Xray right after Aether over HTTP/2: it needs the keys and dials the
    // gateway Aether found last, which has to be one for HTTP/2.
    for (final WarpRoute route in <WarpRoute>[
      WarpRoute.aetherHttp2,
      if (offered.contains(WarpRoute.xrayHttp2)) WarpRoute.xrayHttp2,
      WarpRoute.aetherHttp3,
      WarpRoute.aetherWireguard,
    ]) {
      if (route == WarpRoute.xrayHttp2 &&
          await ref.read(warpIdentityReaderProvider)(warp) == null) {
        continue;
      }
      if (!mounted || _stopped) {
        break;
      }
      setState(() => _running = route);
      final tried = await _devices.tryWarpRoute<SpeedReport?>(
        deviceId,
        route,
        () async => _stopped ? null : await ref.read(warpSpeedProvider)(),
      );
      if (!mounted) {
        return;
      }
      if (tried == null || _stopped) {
        break;
      }
      setState(
        () => _results.add((
          route: route,
          connected: tried.up || tried.stalled,
          sni: tried.sni,
          speed: tried.measured,
        )),
      );
    }
    if (mounted) {
      setState(() => _running = null);
    }
  }

  Future<void> _use(_Result result) async {
    final WarpSettings warp = ref.read(advancedSettingsControllerProvider).warp;
    await ref
        .read(advancedSettingsControllerProvider.notifier)
        .setWarp(
          warpRouteSettings(
            warp,
            result.route,
          ).copyWith(auto: false, masqueSni: result.sni ?? warp.masqueSni),
        );
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    final NebulaPalette palette = context.palette;
    final String? deviceId = ref.watch(deviceIdStoreProvider).read();
    final bool vpnOn = ref.watch(
      devicesControllerProvider.select(
        (DevicesState s) => s.isConnected || s.isSubmitting,
      ),
    );
    Widget note(String line) => Padding(
      padding: const EdgeInsets.fromLTRB(4, 12, 4, 16),
      child: Text(
        line,
        style: TextStyle(color: palette.textMuted, fontSize: 14, height: 1.4),
      ),
    );
    final bool usable = _results.any(_carries);
    return NebulaPage(
      title: text.warpTest,
      footer: _running != null
          ? NebulaButton.secondary(
              label: text.cancel,
              onPressed: _stopped || deviceId == null
                  ? null
                  : () => _stop(deviceId),
              busy: _stopped,
            )
          : NebulaButton(
              label: text.warpTestRun,
              onPressed: vpnOn || deviceId == null
                  ? null
                  : () => _run(deviceId),
            ),
      children: <Widget>[
        note(text.warpTestIntro),
        if (vpnOn && _running == null) note(text.warpTestVpnOff),
        if (_results.isNotEmpty || _running != null)
          NebulaRowGroup(
            children: <Widget>[
              for (final _Result r in _results)
                NebulaRow(
                  title: _name(r.route),
                  subtitle: _line(text, r),
                  trailing: _carries(r) && _running == null
                      ? NebulaRowTrailing.chevron(context)
                      : null,
                  onTap: _carries(r) && _running == null ? () => _use(r) : null,
                ),
              if (_running case final WarpRoute route)
                Semantics(
                  liveRegion: true,
                  child: NebulaRow(
                    title: _name(route),
                    subtitle: text.warpTestRunning,
                  ),
                ),
            ],
          ),
        if (usable && _running == null) note(text.warpTestUse),
      ],
    );
  }

  /// Data went both ways.
  static bool _carries(_Result r) =>
      r.speed?.downloadMbps != null && r.speed?.uploadMbps != null;

  /// Two of them are HTTP/2: only the engine tells those apart.
  static String _name(WarpRoute route) => route == WarpRoute.xrayHttp2
      ? '${warpRouteLabel(route)} (Xray)'
      : warpRouteLabel(route);

  static String _line(AppText text, _Result r) => _carries(r)
      ? text.speedMegabits(
          '\u2193 ${formatMbps(r.speed!.downloadMbps!)}  '
          '\u2191 ${formatMbps(r.speed!.uploadMbps!)}',
        )
      : r.connected
      ? text.warpTestStalled
      : text.warpTestNone;
}
