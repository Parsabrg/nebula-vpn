import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/auth/auth_notifier.dart';
import '../../core/auth/auth_state.dart';
import '../../core/format/bytes.dart';
import '../../core/free/free_mode.dart';
import '../../core/network/dns_tunnel_engine.dart';
import '../../core/network/dns_tunnel_resolvers.dart';
import '../../core/routing/route_paths.dart';
import '../../core/servers/server_place.dart';
import '../../core/servers/server_repository.dart';
import '../../core/settings/advanced_settings_controller.dart';
import '../../core/storage/advanced_settings_store.dart';
import '../../core/storage/storage_providers.dart';
import '../../core/theme/color_tokens.dart';
import '../../core/theme/look.dart';
import '../../core/tunnel/android_background_limits.dart';
import '../../core/tunnel/tunnel_traffic.dart';
import '../../core/tunnel/windows_traffic_filters.dart';
import '../../core/warp/warp_settings.dart';
import '../../core/widgets/country_flag.dart';
import '../../core/widgets/nebula/nebula_controls.dart';
import '../../core/widgets/nebula/nebula_data.dart';
import '../../core/widgets/nebula/nebula_nav.dart';
import '../../core/widgets/nebula/nebula_page.dart';
import '../../core/widgets/nebula/nebula_rows.dart';
import '../../core/widgets/panel/panel_atoms.dart';
import '../../core/xray/xray_config.dart';
import '../../l10n/app_localizations.dart';
import '../devices/devices_controller.dart';
import '../devices/devices_state.dart';
import '../devices/fastest.dart';
import '../free/free_mode_screen.dart';
import 'connect_view.dart';
import 'connection_details_screen.dart';
import 'data_limit_notice.dart';
import 'power_ring.dart';
import 'servers_screen.dart';
import 'tunnel_traffic_provider.dart';

/// The first tab, and the whole point of the app (DESIGN_SPEC §4, Connect):
/// deliberately sparse. The status hero, a traffic line while connected,
/// space, one server row, the way to Connection details, and the action.
///
/// One screen with seven presentations: [connectViewOf] decides which, a
/// pure function the states are tested through.
class ConnectScreen extends ConsumerStatefulWidget {
  const ConnectScreen({super.key});

  @override
  ConsumerState<ConnectScreen> createState() => _ConnectScreenState();
}

/// Below this height the Connect screen scrolls as one page.
const double _pinnedLayoutMinHeight = 560;

class _ConnectScreenState extends ConsumerState<ConnectScreen> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final DevicesController controller = ref.read(
        devicesControllerProvider.notifier,
      );
      await controller.load();
      if (!mounted) {
        return;
      }
      await controller.connectOnLaunchIfWanted(
        ref.read(deviceIdStoreProvider).read(),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final DevicesState state = ref.watch(devicesControllerProvider);
    final ConnectView view = connectViewOf(state);
    final NebulaPalette p = context.palette;
    final TunnelTraffic? traffic = ref.watch(tunnelTrafficProvider).value;
    final bool free = ref.watch(freeModeProvider);

    // The state and where it connects to, as one group in the middle of
    // the screen: the place is part of the status, and the middle was empty.
    final Widget block = ConnectStateBlock(
      view: view,
      state: state,
      traffic: traffic,
      freeMode: free,
    );
    final Widget messages = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        ConnectMessages(
          state: state,
          view: view,
          serverUnreachable: ref.watch(authNotifierProvider) is AuthUnreachable,
        ),
        if (view == ConnectView.protected && state.sitesMissing)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: NebulaNotice(
              text: state.autoServer
                  ? AppText.of(context).sitesMissingFastestNotice
                  : AppText.of(context).sitesMissingNotice,
              kind: NebulaNoticeKind.warning,
            ),
          ),
        // Without an account there is no limit to run into.
        if (!free) const DataLimitNotice(),
      ],
    );
    final Widget bottom = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        messages,
        const SizedBox(height: 12),
        _Action(view: view, state: state),
        const SizedBox(height: 16),
      ],
    );

    if (_hasServerRow(view)) {
      return Scaffold(
        backgroundColor: p.bg,
        body: SafeArea(
          child: Padding(
            padding: nebulaPagePadding(context),
            child: _RingLayout(
              hero: ConnectStateBlock(
                view: view,
                state: state,
                traffic: traffic,
                freeMode: free,
                onRing: connectActionOf(context, ref, view, state),
                // The mock-up's "long-press for details", and a tap on the
                // traffic line under it: no separate link.
                onDetails: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (BuildContext context) =>
                        const ConnectionDetailsScreen(),
                  ),
                ),
              ),
              bottom: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  messages,
                  ConnectServerRow(view: view, state: state),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return Scaffold(
      backgroundColor: p.bg,
      body: SafeArea(
        child: Padding(
          padding: nebulaPagePadding(context),
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints box) {
              // Short screens (a phone in landscape) scroll as one page:
              // pinned, the state was squeezed to nothing behind an error.
              if (box.maxHeight < _pinnedLayoutMinHeight) {
                return SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      const _Header(),
                      block,
                      const SizedBox(height: 24),
                      bottom,
                    ],
                  ),
                );
              }
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  const _Header(),
                  // The hero in the middle of the free space, not under the
                  // header with the screen's middle left empty.
                  Expanded(
                    child: Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: SingleChildScrollView(child: block),
                    ),
                  ),
                  bottom,
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  static bool _hasServerRow(ConnectView view) =>
      view != ConnectView.loading &&
      view != ConnectView.unreachable &&
      view != ConnectView.noServers;
}

/// The brand on a phone, the "Connect" title on desktop, and "+" for Your
/// links. Free mode shows it too: a first install looked for the Add
/// buttons here.
class _Header extends StatelessWidget {
  const _Header();

  @override
  Widget build(BuildContext context) {
    final NebulaPalette p = context.palette;
    final AppText text = AppText.of(context);
    return NebulaTabHeader(
      title: nebulaDesktopLayout(context)
          ? Semantics(
              header: true,
              child: Text(
                text.tabConnect,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: nebulaTitleStyle(p),
              ),
            )
          : const NebulaBrand(),
      action: NebulaHeaderAction(
        icon: Icons.add,
        label: text.ownLinksTitle,
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (BuildContext context) =>
                const FreeModeScreen(ownLinks: true),
          ),
        ),
      ),
    );
  }
}

/// The connect failed the way a network that blocks WireGuard makes it fail,
/// and WireGuard was tried: picked, or among what Automatic went through.
/// The other protocols connect the same with Extra help on or off.
bool extraHelpMayFix(DevicesState state, AppText text) {
  final String? error = state.actionErrorMessage;
  final Iterable<AvailableProfile> tried =
      (state.selectedServer?.profiles ?? const <AvailableProfile>[]).where(
        (AvailableProfile profile) =>
            state.selectedProfileCode == null ||
            profile.code == state.selectedProfileCode,
      );
  return !state.tunnelEstablished &&
      tried.any((AvailableProfile p) => p.protocolCode == 'wireguard') &&
      (error == text.errorWireguardNoHandshake ||
          error == text.errorServerUnreachable ||
          error == text.errorTunnelNoTraffic ||
          error == text.errorNoProtocolWorked);
}

/// The status hero and, while connected, the traffic line.
///
/// Public because it is the part worth testing on its own: a pure function
/// of a view and a state.
class ConnectStateBlock extends StatelessWidget {
  const ConnectStateBlock({
    required this.view,
    required this.state,
    super.key,
    this.traffic,
    this.freeMode = false,
    this.onRing,
    this.onDetails,
  });

  final ConnectView view;
  final DevicesState state;

  /// Draw the state as the new layout's round power control, which does
  /// what this calls on a tap; null keeps the text hero.
  final VoidCallback? onRing;

  /// Opens Connection details (new layout: long press on the ring, or a
  /// tap on the line under it).
  final VoidCallback? onDetails;

  /// No account and no server of one's own: the words for a signed-in
  /// failure ("Peer only", "Registered on") would say something untrue.
  final bool freeMode;

  /// The live reading; null (no reading yet) and zero are drawn apart.
  final TunnelTraffic? traffic;

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    final NebulaPalette p = context.palette;

    if (view == ConnectView.loading) {
      return const Padding(
        padding: EdgeInsets.only(top: 40),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            SkeletonBar(width: 120, height: 12),
            SizedBox(height: 16),
            SkeletonBar(width: 220, height: 40),
            SizedBox(height: 12),
            SkeletonBar(width: 160, height: 14),
          ],
        ),
      );
    }

    final String? server = placeTitle(context, state);
    // WARP has no protocols of a server to blame: its own words, and the
    // way to its settings under them.
    final bool warpFailed =
        view != ConnectView.protected &&
        state.selectedServer?.code == kWarpServerCode &&
        (state.actionErrorMessage == text.errorNoProtocolWorked ||
            state.actionErrorMessage == text.errorTunnelStopped);
    final String? error = view == ConnectView.protected || state.choosing
        ? null
        : warpFailed && state.actionErrorMessage == text.errorNoProtocolWorked
        ? '${text.errorWarpNoWay}\n${state.automaticReport ?? ''}'.trim()
        : state.actionErrorMessage == text.errorNoProtocolWorked
        ? <String>[
            text.errorNoProtocolWorked,
            ?state.automaticReport,
          ].join('\n')
        : state.actionErrorMessage;

    final (
      Color dot,
      String eyebrow,
      String title,
      Color? titleColor,
    ) = switch (view) {
      // Connected but not answering: said in amber, not "Protected", for
      // as long as it lasts (or while there is no network).
      ConnectView.protected when state.stall != null => (
        p.amber,
        server ?? text.statusConnected,
        stateWord(state, text)!,
        p.amberText,
      ),
      ConnectView.protected => (
        state.unencrypted ? p.amber : p.ok,
        server ?? text.statusConnected,
        stateWord(state, text)!,
        state.unencrypted
            ? p.amberText
            : state.localProxy != null
            ? p.textPrimary
            : p.textMax,
      ),
      ConnectView.connecting => (
        p.blue,
        server ?? text.statusHandshake,
        view.word(text)!,
        null,
      ),
      ConnectView.notProtected => (
        p.amber,
        server ?? text.statusNoTunnel,
        view.word(text)!,
        p.amberText,
      ),
      ConnectView.off when state.internetBlocked => (
        p.amber,
        '',
        stateWord(state, text)!,
        p.amberText,
      ),
      // One word while off: nothing is wrong, so no dot, and the place is
      // the row right under it -- not "Disconnected" twice.
      ConnectView.off => (p.dotOff, '', view.word(text)!, null),
      ConnectView.unreachable => (
        p.red,
        text.statusNoConnection,
        view.word(text)!,
        null,
      ),
      ConnectView.noServers => (
        p.dotOff,
        text.statusNoServers,
        text.nothingToConnect,
        null,
      ),
      ConnectView.loading => throw StateError('handled above'),
    };

    final String? subline =
        error ??
        switch (view) {
          ConnectView.protected when state.stall == TunnelStall.noNetwork =>
            text.statusWaitingForNetwork,
          ConnectView.protected
              when state.stall == TunnelStall.dnsTunnelSilent =>
            text.statusDnsTunnelSilent,
          ConnectView.protected when state.stall == TunnelStall.silent =>
            text.statusSilent,
          ConnectView.protected when state.stall != null =>
            text.statusRecovering,
          ConnectView.protected when state.unencrypted =>
            text.statusNotEncrypted,
          ConnectView.protected when state.localProxy != null =>
            text.statusLocalProxy('127.0.0.1:${state.localProxy!.port}'),
          ConnectView.protected when state.sanctionsOnly =>
            text.statusSanctionsOnly(server ?? ''),
          ConnectView.protected =>
            // A clock only where this process saw the tunnel come up: one
            // started at zero for a tunnel it did not start would lie.
            traffic?.elapsed == null
                ? text.statusConnected
                : '${text.rowSession} · '
                      '${formatTunnelDuration(traffic!.elapsed!)}',
          ConnectView.connecting when state.pinging =>
            text.statusFindingProtocol,
          ConnectView.connecting => text.statusHandshake,
          ConnectView.notProtected =>
            freeMode ? text.statusNoTunnel : text.statusPeerOnly,
          ConnectView.off => null,
          // The reason, not a guess at it: "check your network" over a
          // working network sends people looking in the wrong place.
          ConnectView.unreachable =>
            state.loadErrorMessage ?? text.checkYourNetwork,
          ConnectView.noServers => text.noServersPermitted,
          ConnectView.loading => null,
        };

    if (view != ConnectView.unreachable && view != ConnectView.noServers) {
      // What a tap does, in the ring, where the plain state has nothing
      // else to say: "9:30 · tap to disconnect", "tap to connect".
      final bool plain =
          error == null &&
          state.stall == null &&
          state.localProxy == null &&
          !state.unencrypted &&
          !state.sanctionsOnly;
      // A reason (an error, a stall) goes under the ring in full: it ends
      // in the one thing that fixes it, and the ring had room for three
      // lines at most.
      final String? ringLine = !plain
          ? null
          : switch (view) {
              ConnectView.protected =>
                traffic?.elapsed == null
                    ? text.ringTapToDisconnect
                    : '${formatTunnelDuration(traffic!.elapsed!)} · '
                          '${text.ringTapToDisconnect}',
              ConnectView.off => text.ringTapToConnect,
              _ => subline,
            };
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          PowerRing(
            view: view,
            title: title,
            titleColor: titleColor,
            subline: ringLine,
            sublineColor: error != null ? p.redText : null,
            warn: dot == p.amber,
            onTap: onRing,
            onLongPress: onDetails,
          ),
          if (!plain && subline != null && subline.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
              child: Text(
                subline,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 14,
                  height: 20 / 14,
                  color: error != null ? p.redText : p.textMuted,
                ),
              ),
            ),
          if (onRing != null && error != null && extraHelpMayFix(state, text))
            Consumer(
              builder: (BuildContext context, WidgetRef ref, Widget? _) =>
                  ref.watch(
                    advancedSettingsControllerProvider.select(
                      (AdvancedSettings a) => a.extraHelp,
                    ),
                  )
                  ? const SizedBox.shrink()
                  : NebulaButton.text(
                      label: text.extraHelpConnect,
                      onPressed: () async {
                        await ref
                            .read(advancedSettingsControllerProvider.notifier)
                            .setExtraHelp(enabled: true);
                        onRing!();
                      },
                    ),
            ),
          // The two ways out, said rather than taken: Nebula never switches
          // or turns itself off for silence.
          if (view == ConnectView.protected &&
              (state.stall == TunnelStall.silent ||
                  state.stall == TunnelStall.dnsTunnelSilent))
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
              child: Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                children: <Widget>[
                  NebulaButton.text(
                    label: text.chooseAnotherProtocol,
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (BuildContext context) =>
                            const ServersScreen(),
                      ),
                    ),
                  ),
                  if (onRing != null)
                    NebulaButton.text(
                      label: text.ctaTurnOffVpn,
                      onPressed: onRing,
                    ),
                ],
              ),
            ),
          // What may be behind it, under the buttons: a small screen shows
          // those first.
          if (view == ConnectView.protected &&
              (state.stall == TunnelStall.silent ||
                  state.stall == TunnelStall.dnsTunnelSilent))
            Consumer(
              builder: (BuildContext context, WidgetRef ref, Widget? _) {
                final List<String> programs =
                    ref.watch(trafficFiltersProvider).value ?? const <String>[];
                final List<BackgroundLimit> limits =
                    ref.watch(backgroundLimitsProvider).value ??
                    const <BackgroundLimit>[];
                // One or the other: programs on Windows, settings on Android.
                final String? hint = programs.isNotEmpty
                    ? text.statusTrafficFilters(programs.join(', '))
                    : limits.isNotEmpty
                    ? text.statusBackgroundLimits(
                        limits
                            .map(
                              (BackgroundLimit limit) => switch (limit) {
                                BackgroundLimit.batterySaver =>
                                  text.limitBatterySaver,
                                BackgroundLimit.dataSaver =>
                                  text.limitDataSaver,
                                BackgroundLimit.background =>
                                  text.limitBackground,
                              },
                            )
                            .join(', '),
                      )
                    : null;
                return hint == null
                    ? const SizedBox.shrink()
                    : Padding(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                        child: Text(
                          hint,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 13,
                            height: 18 / 13,
                            color: p.textMuted,
                          ),
                        ),
                      );
              },
            ),
          if (state.internetBlocked && view == ConnectView.off) ...<Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
              child: Text(
                text.killSwitchBlocking,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 14,
                  height: 20 / 14,
                  color: p.textMuted,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Consumer(
                builder: (BuildContext context, WidgetRef ref, Widget? _) =>
                    NebulaButton.text(
                      label: text.killSwitchUnblock,
                      onPressed: () => unawaited(
                        ref
                            .read(devicesControllerProvider.notifier)
                            .unblockInternet(),
                      ),
                    ),
              ),
            ),
          ],
          if (warpFailed)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: NebulaButton.text(
                label: text.warpOpenSettings,
                onPressed: () => context.push(RoutePaths.homeWarp),
              ),
            ),
          if (view == ConnectView.protected)
            _RingStats(state: state, traffic: traffic, onTap: onDetails)
          else if (view == ConnectView.off && plain && state.autoServer)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 14, 24, 0),
              child: Text(
                text.ringFastestHint,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: p.textMuted),
              ),
            ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        NebulaStatusHero(
          dotColor: dot,
          eyebrow: eyebrow,
          title: title,
          titleColor: titleColor,
          // The whole sentence: the copy ends in the one thing that fixes
          // it, and an ellipsis would drop exactly that half.
          subline: subline,
          sublineColor: error != null ? p.redText : null,
        ),
        if (view == ConnectView.protected) _TrafficLine(traffic: traffic),
      ],
    );
  }
}

/// The new layout's one line under the ring: "↓ 398 MB  ↑ 202 MB ·
/// Hysteria2 · 42 ms". A tap opens Connection details.
class _RingStats extends StatelessWidget {
  const _RingStats({required this.state, this.traffic, this.onTap});

  final DevicesState state;
  final TunnelTraffic? traffic;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final NebulaPalette p = context.palette;
    final AppText text = AppText.of(context);
    final String? code = state.activeProfileCode;
    final int? ms = code == null
        ? null
        : state.delaysFor(state.connectedServerCode)[code]?.milliseconds;
    final TextStyle strong = TextStyle(
      fontSize: 13,
      fontWeight: FontWeight.w600,
      color: p.textPrimary,
    );
    final TextStyle quiet = TextStyle(fontSize: 13, color: p.textMuted);
    String bytes(int? b) => b == null ? '—' : formatBytes(b);
    final String rest = <String>[
      if (code != null) state.profileLabel(code),
      if (ms != null && ms > 0) '$ms ms',
    ].join(' · ');
    return Semantics(
      button: onTap != null,
      label:
          '${text.rowDownloaded} ${bytes(traffic?.rxBytes)}, '
          '${text.rowUploaded} ${bytes(traffic?.txBytes)}'
          '${rest.isEmpty ? '' : ', $rest'}',
      excludeSemantics: true,
      onTap: onTap,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Text.rich(
            TextSpan(
              children: <InlineSpan>[
                TextSpan(text: '↓ ', style: quiet),
                TextSpan(text: bytes(traffic?.rxBytes), style: strong),
                TextSpan(text: '   ↑ ', style: quiet),
                TextSpan(text: bytes(traffic?.txBytes), style: strong),
                if (rest.isNotEmpty) TextSpan(text: '  ·  $rest', style: quiet),
              ],
            ),
            textAlign: TextAlign.center,
          ),
        ),
      ),
    );
  }
}

/// ↓ Downloaded and ↑ Uploaded, spelled out: one line, wrapping on narrow
/// screens rather than cutting a figure off.
class _TrafficLine extends StatelessWidget {
  const _TrafficLine({required this.traffic});

  final TunnelTraffic? traffic;

  @override
  Widget build(BuildContext context) {
    final NebulaPalette p = context.palette;
    final AppText text = AppText.of(context);
    Widget item(IconData icon, String label, int? bytes) => Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Icon(icon, size: 16, color: p.textMuted),
        const SizedBox(width: 6),
        Text(
          label,
          style: TextStyle(fontSize: 13, height: 18 / 13, color: p.textMuted),
        ),
        const SizedBox(width: 6),
        Text(
          bytes == null ? '—' : formatBytes(bytes),
          style: TextStyle(
            fontFamily: 'GeistMono',
            fontSize: 15,
            height: 20 / 15,
            color: p.textPrimary,
          ),
        ),
      ],
    );
    return Padding(
      padding: EdgeInsets.only(
        top: 16,
        left: p.look == NebulaLook.minimal ? 0 : 4,
      ),
      child: Wrap(
        spacing: 20,
        runSpacing: 8,
        children: <Widget>[
          item(Icons.arrow_downward, text.rowDownloaded, traffic?.rxBytes),
          item(Icons.arrow_upward, text.rowUploaded, traffic?.txBytes),
        ],
      ),
    );
  }
}

/// The one server row: server, protocol, "Change". Not tappable while
/// connecting: changing the target mid-handshake would leave the request
/// and the screen disagreeing.
class ConnectServerRow extends ConsumerWidget {
  const ConnectServerRow({super.key, required this.view, required this.state});

  final ConnectView view;
  final DevicesState state;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AppText text = AppText.of(context);
    final NebulaPalette p = context.palette;
    final bool live =
        view == ConnectView.protected || view == ConnectView.connecting;
    // What was chosen; the one in use is on the line under the ring.
    final String? profile = state.selectedProfileCode;
    // One protocol (WARP), or Fastest, which picks its own: nothing to choose.
    final bool protocols =
        (state.selectedServer?.profiles.length ?? 0) > 1 &&
        !(state.autoServer && state.servers.any(fastestCandidate));
    final String protocol = profile == null || profile == automaticProfileCode
        ? text.protocolAutomatic
        : state.profileLabel(profile);
    final bool tappable = view != ConnectView.connecting;
    // Fastest before it has connected anywhere: the choice, not a server.
    final bool fastest = state.autoServer && !live;
    final String? place = placeTitle(context, state);
    final ServerPlace? where = state.selectedServer == null
        ? null
        : placeOf(state.selectedServer!);
    final String language = Localizations.localeOf(context).languageCode;
    final String? exitName = where?.country == null
        ? null
        : countryName(where!.country!, language);
    final String? viaName = where?.via == null
        ? null
        : countryName(where!.via!, language);
    // WARP: a cloud, and where it leaves when that is through Psiphon
    // ("exits in Finland · via Psiphon"), with that country's flag.
    final bool warp = state.selectedServer?.code == kWarpServerCode;
    // Read only for WARP: the settings live in storage.
    final WarpSettings? warpSettings = warp
        ? ref.watch(advancedSettingsControllerProvider.select((a) => a.warp))
        : null;
    final String? psiphonExit = warpSettings?.leaveOutsideIran ?? false
        ? warpSettings!.psiphonRegion
        : null;
    final String? warpNote = !(warpSettings?.leaveOutsideIran ?? false)
        ? null
        : psiphonExit == null
        ? text.warpViaPsiphon
        : text.warpExitsVia(countryName(psiphonExit, language) ?? psiphonExit);
    return NebulaRowGroup(
      children: <Widget>[
        NebulaRow(
          leading: fastest
              ? Icon(Icons.bolt, size: 24, color: p.blueText)
              : warp
              ? Icon(Icons.cloud_outlined, size: 24, color: p.blueText)
              : place == null
              ? Icon(Icons.public, size: 24, color: p.textMuted)
              : PlaceFlags(exit: where?.country, via: where?.via),
          title: fastest
              ? text.serversFastest
              // The mock-up's card: the country, and the way in under it.
              : viaName != null
              ? exitName ?? place ?? text.chooseLocation
              : place ?? text.chooseLocation,
          // "Try another server" is what the error says when none of a
          // server's protocols got through: the row says where to do it.
          titleColor: view == ConnectView.notProtected ? p.amberText : null,
          // "VLESS Encryption · through WARP · Iranian sites direct": on a
          // working connection, the settings that change how it behaves --
          // only those that apply to it, so a setting this protocol skips
          // is simply not there.
          subtitle: fastest
              ? text.serversFastestNote
              : place == null
              ? null
              : <String>[
                  ?warpNote,
                  if (viaName != null) text.placeVia(viaName),
                  if (live && state.stall == null)
                    ...traitLabels(text, state.traits),
                ].join(' · '),
          trailing: !tappable
              ? null
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    if (psiphonExit != null) ...<Widget>[
                      CountryFlag(iso: psiphonExit, width: 22),
                      const SizedBox(width: 8),
                    ],
                    Icon(Icons.chevron_right, color: p.textMuted),
                  ],
                ),
          onTap: tappable
              ? () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (BuildContext context) => const ServersScreen(),
                  ),
                )
              : null,
        ),
        if (protocols)
          NebulaRow(
            // As wide as the flag above it, so the names line up.
            leading: SizedBox(
              width: 28,
              child: Icon(Icons.alt_route, size: 22, color: p.textMuted),
            ),
            title: text.rowProtocol,
            trailing: tappable
                ? NebulaRowTrailing.valueChevron(context, protocol)
                : NebulaRowTrailing.value(context, protocol, mono: false),
            onTap: tappable
                ? () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (BuildContext context) =>
                          const ServersScreen.protocols(),
                    ),
                  )
                : null,
          ),
      ],
    );
  }
}

/// A failure while connected (the hero says it otherwise), and where the
/// screen's contents came from when that is not the server.
class ConnectMessages extends StatelessWidget {
  const ConnectMessages({
    required this.state,
    super.key,
    this.view = ConnectView.protected,
    this.serverUnreachable = false,
  });

  final DevicesState state;
  final ConnectView view;

  /// A session is stored but the server did not answer: what is on screen
  /// comes from this device rather than from the server.
  final bool serverUnreachable;

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        // A disconnect can fail too; the hero is busy saying Protected.
        if (view == ConnectView.protected &&
            state.actionErrorMessage != null) ...<Widget>[
          NebulaNotice(
            text: state.actionErrorMessage!,
            kind: NebulaNoticeKind.error,
          ),
          const SizedBox(height: 12),
        ],
        if (state.settingsWait) ...<Widget>[
          NebulaNotice(text: text.settingsWait),
          Consumer(
            builder: (BuildContext context, WidgetRef ref, Widget? _) =>
                NebulaButton.text(
                  label: text.ctaReconnect,
                  onPressed: () => unawaited(
                    ref
                        .read(devicesControllerProvider.notifier)
                        .reconnectForSettings(),
                  ),
                ),
          ),
          const SizedBox(height: 12),
        ],
        // Only while that connection is up: after it ended, "Connected with
        // credentials saved on this device" sat under Off.
        if (serverUnreachable ||
            (state.fromSavedCredential && state.tunnelEstablished)) ...<Widget>[
          NebulaNotice(
            text: state.fromSavedCredential && state.tunnelEstablished
                ? text.savedCredentialNotice
                : text.offlineNotice,
          ),
          const SizedBox(height: 12),
        ],
      ],
    );
  }
}

/// Try again, where there is no server list to connect from. Everywhere else
/// the power control is the action.
class _Action extends ConsumerWidget {
  const _Action({required this.view, required this.state});

  final ConnectView view;
  final DevicesState state;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (view == ConnectView.loading) {
      return const SizedBox(height: 52);
    }
    final String label = view.ctaLabel(AppText.of(context))!;
    final VoidCallback? action = connectActionOf(context, ref, view, state);
    return view == ConnectView.noServers
        ? NebulaButton.secondary(label: label, onPressed: action)
        : NebulaButton(label: label, onPressed: action);
  }
}

/// What the Connect screen's action does in [view]: the button's, and the
/// new layout's power control's.
VoidCallback? connectActionOf(
  BuildContext context,
  WidgetRef ref,
  ConnectView view,
  DevicesState state,
) {
  return connectActionFor(
    view: view,
    state: state,
    controller: ref.read(devicesControllerProvider.notifier),
    deviceId: ref.watch(deviceIdStoreProvider).read(),
    chooseServer: () => Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => const ServersScreen(),
      ),
    ),
  );
}

/// [connectActionOf] without a screen, for the tray menu too. [chooseServer]
/// runs when nothing is chosen to connect to yet.
FutureOr<void> Function()? connectActionFor({
  required ConnectView view,
  required DevicesState state,
  required DevicesController controller,
  required String? deviceId,
  required VoidCallback chooseServer,
}) {
  switch (view) {
    case ConnectView.off:
      // With nothing chosen yet, Connect opens the server list: a button
      // that looked live and did nothing left a first launch stuck
      // (the controller ignores a connect with nothing selected).
      final bool ready =
          state.selectedServerCode != null && state.selectedProfileCode != null;
      return deviceId == null
          ? null
          : ready
          ? () => controller.connect(deviceId)
          : chooseServer;
    case ConnectView.connecting:
      // Live while a connect is in flight; a disconnect finishing has
      // nothing to cancel.
      return controller.canCancelConnect ? controller.cancelConnect : null;
    case ConnectView.protected:
      return deviceId == null ? null : () => controller.disconnect(deviceId);
    case ConnectView.notProtected:
      return deviceId == null ? null : () => controller.connect(deviceId);
    case ConnectView.unreachable:
    case ConnectView.noServers:
      return controller.load;
    case ConnectView.loading:
      return null;
  }
}

/// The new layout: header, the power control in the middle of the free
/// space, then the place and the way to its details at the bottom, by the
/// thumb. Short screens scroll it as one page.
class _RingLayout extends StatelessWidget {
  const _RingLayout({required this.hero, required this.bottom});

  final Widget hero;
  final Widget bottom;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints box) {
        if (box.maxHeight < _pinnedLayoutMinHeight) {
          return SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                const _Header(),
                const SizedBox(height: 16),
                hero,
                const SizedBox(height: 24),
                bottom,
              ],
            ),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            const _Header(),
            Expanded(
              child: Center(child: SingleChildScrollView(child: hero)),
            ),
            bottom,
            const SizedBox(height: 8),
          ],
        );
      },
    );
  }
}

/// Over the DNS tunnel, the resolvers in use; null on any other protocol.
List<String>? activeDnsResolvers(WidgetRef ref, DevicesState state) =>
    isDnsTunnelProfile(state.activeProfileCode)
    ? ref.watch(dnsTunnelActiveResolversProvider).value
    : null;

/// The settings that change how this connection behaves, in words: what
/// follows the protocol on Connect. Only what applies to it is recorded
/// (connectionTraits), so a setting this protocol skips is simply absent.
List<String> traitLabels(AppText text, ConnectionTraits traits) => <String>[
  if (traits.on.contains(ConnectionTrait.warp)) text.viaWarp,
  if (traits.on.contains(ConnectionTrait.sanctionsOnly))
    text.traitSanctionsOnly,
  if (traits.on.contains(ConnectionTrait.iranDirect)) text.traitIranDirect,
  if (traits.bypassSites > 0) text.traitSitesSkip(traits.bypassSites),
  if (traits.bypassApps > 0) text.splitTunnelingCount(traits.bypassApps),
  if (traits.on.contains(ConnectionTrait.fragment)) text.traitSplitHandshake,
  if (traits.on.contains(ConnectionTrait.decoySni)) text.traitDecoySite,
  if (traits.on.contains(ConnectionTrait.mux)) text.traitMux,
  if (traits.on.contains(ConnectionTrait.adBlock)) text.traitAdBlock,
];

/// The selected server's place as the picker names it ("Germany, via
/// Iran"), or null with none selected.
String? placeTitle(BuildContext context, DevicesState state) => placeTitleIn(
  state,
  AppText.of(context),
  Localizations.localeOf(context).languageCode,
);

/// [placeTitle] without a screen, for the tray menu.
String? placeTitleIn(DevicesState state, AppText text, String languageCode) {
  final AvailableServer? server = state.selectedServer;
  if (server == null) {
    return state.connectedServerCode;
  }
  return serverLabels(state.servers, text, languageCode)[server.code]?.title;
}
