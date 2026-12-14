import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/format/bytes.dart';
import '../../core/platform/secure_screen.dart';
import '../../core/servers/server_place.dart';
import '../../core/theme/color_tokens.dart';
import '../../core/theme/new_layout.dart';
import '../../core/tunnel/tunnel_traffic.dart';
import '../../core/widgets/country_flag.dart';
import '../../core/widgets/nebula/nebula_data.dart';
import '../../core/widgets/nebula/nebula_feedback.dart';
import '../../core/widgets/nebula/nebula_page.dart';
import '../../core/widgets/nebula/nebula_rows.dart';
import '../../core/widgets/nebula/nebula_surface.dart';
import '../../core/xray/local_proxy.dart';
import '../../core/xray/xray_config.dart';
import '../../l10n/app_localizations.dart';
import '../devices/devices_controller.dart';
import '../devices/devices_state.dart';
import '../settings/diagnostics_screen.dart';
import 'configuration_screen.dart';
import 'connect_screen.dart';
import 'tunnel_traffic_provider.dart';

/// Where a WARP connection leaves the internet, measured through it: the
/// country and the address sites see.
final FutureProvider<({String? country, String? address})> warpExitProvider =
    FutureProvider.autoDispose<({String? country, String? address})>(
      (Ref ref) => ref.watch(leakTestProvider).exit(),
    );

/// Connection details (DESIGN_SPEC §4, new): what used to fill the Connect
/// screen -- address, session, resolvers, configuration -- one tap away.
class ConnectionDetailsScreen extends ConsumerWidget {
  const ConnectionDetailsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final DevicesState state = ref.watch(devicesControllerProvider);
    final bool warp =
        state.tunnelEstablished &&
        state.xrayClient?.transport == kWarpTransport;
    return NebulaPage(
      title: AppText.of(context).connectionDetails,
      // The configuration opens from the top-right icon (mock-up).
      trailing: kNewLayout
          ? IconButton(
              tooltip: AppText.of(context).rowConfiguration,
              icon: const Icon(Icons.description_outlined),
              onPressed: () => openConfiguration(context),
            )
          : null,
      children: <Widget>[
        ConnectionDetailsBody(
          state: state,
          traffic: ref.watch(tunnelTrafficProvider).value,
          dnsResolvers: activeDnsResolvers(ref, state),
          exit: warp ? ref.watch(warpExitProvider).value : null,
        ),
      ],
    );
  }
}

/// The details as a pure function of the state, for tests.
class ConnectionDetailsBody extends StatelessWidget {
  const ConnectionDetailsBody({
    required this.state,
    super.key,
    this.traffic,
    this.dnsResolvers,
    this.exit,
  });

  final DevicesState state;
  final TunnelTraffic? traffic;

  /// Over the DNS tunnel: the resolvers it uses now. Null otherwise.
  final List<String>? dnsResolvers;

  /// Through WARP (and Psiphon): the exit as measured. Null otherwise, and
  /// until measured.
  final ({String? country, String? address})? exit;

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    final bool up = state.tunnelEstablished;
    final List<String>? resolvers = dnsResolvers;
    // Null is "no reading" and drawn as a dash; zero is a reading.
    String bytes(int? value) => !up || value == null ? '—' : formatBytes(value);
    final List<(String, String)> stats = <(String, String)>[
      (text.rowDownloaded, bytes(traffic?.rxBytes)),
      (text.rowUploaded, bytes(traffic?.txBytes)),
      (
        text.rowAddress,
        up
            ? state.xrayClient?.serverAddress ??
                  state.selectedServer?.publicHost ??
                  '—'
            : '—',
      ),
      // WireGuard counts bytes, not time, and a tunnel this process did not
      // start has no known start: a dash, never a clock at zero.
      (
        text.rowSession,
        up && traffic?.elapsed != null
            ? formatTunnelDuration(traffic!.elapsed!)
            : '—',
      ),
      if (resolvers != null)
        (
          text.rowDnsResolvers,
          resolvers.isEmpty
              ? '—'
              : text.dnsResolversInUse(
                  resolvers.length,
                  resolvers.take(2).join(', '),
                ),
        ),
    ];
    final String protocol = state.activeProfileCode != null
        ? state.profileLabel(state.activeProfileCode!)
        : state.activeProtocolCode ??
              (state.selectedProfileCode == null
                  ? '—'
                  : state.profileLabel(state.selectedProfileCode!));
    final LocalProxy? proxy = state.localProxy;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (kNewLayout && state.selectedServer != null) ...<Widget>[
          const SizedBox(height: 16),
          _PlaceCard(state: state, protocol: protocol),
        ],
        const SizedBox(height: 16),
        if (kNewLayout && state.selectedServer != null)
          _Tiles(state: state, traffic: up ? traffic : null)
        else
          NebulaStatsGrid(stats: stats),
        const SizedBox(height: 16),
        NebulaRowGroup(
          children: <Widget>[
            if (!kNewLayout)
              NebulaRow(
                title: text.rowServer,
                trailing: NebulaRowTrailing.value(
                  context,
                  placeTitle(context, state) ?? '—',
                  mono: false,
                ),
              ),
            if (exit?.address != null)
              NebulaRow(
                title: text.warpExitNow,
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    if (exit!.country != null) ...<Widget>[
                      CountryFlag(iso: exit!.country, width: 21),
                      const SizedBox(width: 8),
                    ],
                    Flexible(
                      child: NebulaRowTrailing.value(
                        context,
                        <String>[
                          if (exit!.country != null)
                            countryName(
                                  exit!.country!,
                                  Localizations.localeOf(context).languageCode,
                                ) ??
                                exit!.country!,
                          exit!.address!,
                        ].join(' · '),
                        mono: false,
                      ),
                    ),
                  ],
                ),
              ),
            if (!kNewLayout)
              NebulaRow(
                title: text.rowProtocol,
                trailing: NebulaRowTrailing.value(
                  context,
                  protocol,
                  mono: false,
                ),
              ),
            if (resolvers != null && resolvers.isNotEmpty)
              NebulaRow(
                title: text.rowDnsResolvers,
                trailing: NebulaRowTrailing.valueChevron(
                  context,
                  '${resolvers.length}',
                ),
                onTap: () => showDialog<void>(
                  context: context,
                  builder: (BuildContext context) => NebulaDialog(
                    title: text.rowDnsResolvers,
                    content: SelectableText(
                      resolvers.join('\n'),
                      style: const TextStyle(
                        fontFamily: 'GeistMono',
                        fontSize: 14,
                        height: 1.6,
                      ),
                    ),
                  ),
                ),
              ),
            if (!kNewLayout)
              NebulaRow(
                icon: Icons.description_outlined,
                title: text.rowConfiguration,
                trailing: NebulaRowTrailing.valueChevron(context, text.view),
                onTap: () => openConfiguration(context),
              ),
          ],
        ),
        // What an app is set up with to use the local proxy, each
        // tap-to-copy. The password is shown: the screen exists to be copied
        // from, and it opens only this device's own loopback proxy.
        if (proxy != null) ...<Widget>[
          const SizedBox(height: 16),
          NebulaRowGroup(
            children: <Widget>[
              for (final (String label, String value) in <(String, String)>[
                (text.rowAddress, '127.0.0.1:${proxy.port}'),
                (text.rowUsername, proxy.username),
                (text.rowPassword, proxy.password),
              ])
                NebulaRow(
                  title: label,
                  trailing: NebulaRowTrailing.value(context, value),
                  onTap: () async {
                    await Clipboard.setData(ClipboardData(text: value));
                    if (context.mounted) {
                      showNebulaSnackbar(context, text.copiedToClipboard);
                    }
                  },
                ),
            ],
          ),
        ],
      ],
    );
  }
}

/// The new layout's first card: where (flags, exit first) and how.
class _PlaceCard extends StatelessWidget {
  const _PlaceCard({required this.state, required this.protocol});

  final DevicesState state;
  final String protocol;

  @override
  Widget build(BuildContext context) {
    final NebulaPalette p = context.palette;
    final ServerPlace place = placeOf(state.selectedServer!);
    final String language = Localizations.localeOf(context).languageCode;
    final String? exitName = place.country == null
        ? null
        : countryName(place.country!, language);
    final String? viaName = place.via == null
        ? null
        : countryName(place.via!, language);
    return NebulaPanel(
      radius: p.radiusLg,
      padding: const EdgeInsets.all(16),
      child: Row(
        children: <Widget>[
          PlaceFlags(exit: place.country, via: place.via),
          const SizedBox(width: 13),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  // The country; the way in goes on the line under it.
                  (place.via == null ? null : exitName) ??
                      placeTitle(context, state) ??
                      place.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w600,
                    color: p.textMax,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  <String>[
                    if (viaName != null) AppText.of(context).placeVia(viaName),
                    protocol,
                  ].join(' · '),
                  style: TextStyle(fontSize: 12.5, color: p.textMuted),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Opens the running configuration on a screen that blocks screenshots.
void openConfiguration(BuildContext context) => Navigator.of(context).push(
  MaterialPageRoute<void>(
    builder: (BuildContext context) =>
        const SecureScreen(child: ConfigurationScreen()),
  ),
);

/// The new layout's four numbers: round trip, speed, session, data.
class _Tiles extends StatelessWidget {
  const _Tiles({required this.state, this.traffic});

  final DevicesState state;

  /// Null while the tunnel is down: every tile then shows a dash.
  final TunnelTraffic? traffic;

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    final String? code = state.activeProfileCode ?? state.selectedProfileCode;
    final ProtocolDelay? delay = code == null
        ? null
        : state.delaysFor(state.selectedServer!.code)[code];
    final int? ms = delay?.outcome == DelayOutcome.measured
        ? delay!.milliseconds
        : null;
    final double? mbit = delay?.megabits;
    final int? rx = traffic?.rxBytes;
    final int? tx = traffic?.txBytes;
    final Duration? elapsed = traffic?.elapsed;
    final List<(String, String)> tiles = <(String, String)>[
      (text.rowRoundTrip, ms == null ? '—' : text.latencyMilliseconds(ms)),
      (
        text.rowSpeed,
        mbit == null
            ? '—'
            : text.speedMegabits(
                mbit < 0
                    ? '0'
                    : mbit < 10
                    ? mbit.toStringAsFixed(1)
                    : mbit.round().toString(),
              ),
      ),
      (text.rowSession, elapsed == null ? '—' : formatTunnelDuration(elapsed)),
      (text.rowData, rx == null || tx == null ? '—' : formatBytes(rx + tx)),
    ];
    final String? dataNote = rx == null || tx == null
        ? null
        : '↓ ${formatBytes(rx)} · ↑ ${formatBytes(tx)}';
    Widget tile(int i) => Expanded(
      child: _Tile(
        label: tiles[i].$1,
        value: tiles[i].$2,
        note: i == 3 ? dataNote : null,
      ),
    );
    return Column(
      children: <Widget>[
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[tile(0), const SizedBox(width: 10), tile(1)],
          ),
        ),
        const SizedBox(height: 10),
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[tile(2), const SizedBox(width: 10), tile(3)],
          ),
        ),
      ],
    );
  }
}

class _Tile extends StatelessWidget {
  const _Tile({required this.label, required this.value, this.note});

  final String label;
  final String value;
  final String? note;

  @override
  Widget build(BuildContext context) {
    final NebulaPalette p = context.palette;
    return NebulaPanel(
      radius: p.radiusMd,
      padding: const EdgeInsets.fromLTRB(15, 13, 15, 13),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(label, style: TextStyle(fontSize: 12, color: p.textMuted)),
          const SizedBox(height: 6),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w600,
              color: p.textMax,
            ),
          ),
          if (note != null) ...<Widget>[
            const SizedBox(height: 3),
            Text(
              note!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, color: p.textMuted),
            ),
          ],
        ],
      ),
    );
  }
}
