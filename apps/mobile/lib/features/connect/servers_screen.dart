import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/free/free_mode.dart';
import '../../core/network/dns_tunnel_engine.dart';
import '../../core/servers/server_latency.dart';
import '../../core/servers/server_place.dart';
import '../../core/servers/server_repository.dart';
import '../../core/storage/storage_providers.dart';
import '../../core/theme/color_tokens.dart';
import '../../core/theme/look.dart';
import '../../core/theme/new_layout.dart';
import '../../core/widgets/country_flag.dart';
import '../../core/widgets/nebula/nebula_controls.dart';
import '../../core/widgets/nebula/nebula_data.dart';
import '../../core/widgets/nebula/nebula_feedback.dart';
import '../../core/widgets/nebula/nebula_page.dart';
import '../../core/widgets/nebula/nebula_rows.dart';
import '../../core/widgets/nebula/nebula_surface.dart';
import '../../l10n/app_localizations.dart';
import '../devices/devices_controller.dart';
import '../devices/devices_state.dart';
import '../devices/fastest.dart';
import '../devices/profile_order.dart';

/// Whether a server or protocol test measures the direct path from this
/// device, which is the only answer worth showing.
///
/// With no tunnel, always. Android's Xray and Hysteria2 tunnels leave the
/// app's own traffic out (as v2rayNG's does), so there it is direct while
/// connected too. WireGuard on Android and the desktop tunnels carry the
/// app's own sockets: a number taken through them would be the round trip
/// to the server already in use.
bool testsGoDirect(DevicesState state, TargetPlatform platform) =>
    !state.tunnelEstablished ||
    (platform == TargetPlatform.android &&
        state.activeProtocolCode != wireguardProtocolCode);

/// Locations past this many get a search field; fewer fit on one screen.
const int _searchFrom = 7;

/// Where to connect: Fastest on top, then every location with its flag,
/// name and latency, this device's own links apart, and the protocol for
/// the chosen location folded under Advanced.
///
/// Selection is local until the CTA is pressed. Writing straight through to
/// the controller on each tap would mean backing out of this screen silently
/// changed what the connect screen is pointed at.
class ServersScreen extends ConsumerStatefulWidget {
  const ServersScreen({super.key});

  @override
  ConsumerState<ServersScreen> createState() => _ServersScreenState();
}

class _ServersScreenState extends ConsumerState<ServersScreen> {
  String? _serverCode;
  String? _profileCode;
  bool? _fastest;
  bool? _advancedOpen;
  bool? _dnsTunnelOpen;
  bool _refreshing = false;
  String _query = '';

  /// Fetches every subscription again, now, and reloads the list -- here,
  /// where their servers are picked, not only under Your links.
  Future<void> _refreshSubscriptions() async {
    setState(() => _refreshing = true);
    try {
      await ref.read(subscriptionsProvider.notifier).refresh(force: true);
      await ref.read(devicesControllerProvider.notifier).load();
    } catch (_) {
      // A list that could not be refreshed keeps its last good copy.
    } finally {
      if (mounted) {
        setState(() => _refreshing = false);
      }
    }
  }

  void _pickServer(String code) => setState(() {
    _fastest = false;
    _serverCode = code;
    // A protocol chosen on the previous server may not exist on this one;
    // the app chooses until the person does.
    _profileCode = automaticProfileCode;
  });

  /// The new layout: a tap on a place uses it and connects at once, the
  /// way back to Connect shows it coming up.
  void _connectTo(String? code) {
    final DevicesController controller = ref.read(
      devicesControllerProvider.notifier,
    );
    if (code == null) {
      controller.chooseFastest();
    } else {
      controller.choose(code, automaticProfileCode);
    }
    final String? deviceId = ref.read(deviceIdStoreProvider).read();
    if (deviceId != null) {
      unawaited(controller.connect(deviceId));
    }
    Navigator.of(context).maybePop();
  }

  void _pickFastest() => setState(() {
    _fastest = true;
    _profileCode = automaticProfileCode;
  });

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    final DevicesState state = ref.watch(devicesControllerProvider);
    final ServerLatencyState latency = ref.watch(serverLatencyProvider);
    final NebulaPalette palette = context.palette;
    final String language = Localizations.localeOf(context).languageCode;

    final bool canMeasure = testsGoDirect(state, defaultTargetPlatform);
    final Map<String, ServerLabel> labels = serverLabels(
      state.servers,
      text,
      language,
    );
    final List<AvailableServer> sorted = sortByLatency(state.servers, latency);
    final List<AvailableServer> places = <AvailableServer>[
      for (final AvailableServer s in sorted)
        if (!isOwnLinkCode(s.code)) s,
    ];
    final List<AvailableServer> ownLinks = <AvailableServer>[
      for (final AvailableServer s in sorted)
        if (isOwnLinkCode(s.code)) s,
    ];
    final String query = _query.trim().toLowerCase();
    bool matches(AvailableServer s) =>
        query.isEmpty ||
        labels[s.code]!.title.toLowerCase().contains(query) ||
        s.displayName.toLowerCase().contains(query);

    final bool fastestOffered = state.servers.any(fastestCandidate);
    final bool fastest = fastestOffered && (_fastest ?? state.autoServer);
    final String? serverCode = _serverCode ?? state.selectedServerCode;
    final AvailableServer? server = _serverIn(state, serverCode);
    final String? profileCode = fastest
        ? automaticProfileCode
        : _profileCode ?? state.selectedProfileCode;
    final bool advancedOpen =
        _advancedOpen ??
        (profileCode != null && profileCode != automaticProfileCode);

    final bool pinging =
        server != null &&
        state.pinging &&
        state.protocolDelaysServer == server.code;

    // The new layout keeps each place's last protocol test on its row:
    // the fastest protocol that answered, and how fast.
    String? lastResult(AvailableServer candidate) {
      if (!kNewLayout) {
        return null;
      }
      MapEntry<String, ProtocolDelay>? best;
      for (final MapEntry<String, ProtocolDelay> e
          in state.delaysFor(candidate.code).entries) {
        if (e.value.outcome != DelayOutcome.measured) {
          continue;
        }
        final double rate = e.value.megabits ?? 0;
        final double top = best?.value.megabits ?? -1;
        if (best == null ||
            rate > top ||
            (rate == top &&
                (e.value.milliseconds ?? 1 << 30) <
                    (best.value.milliseconds ?? 1 << 30))) {
          best = e;
        }
      }
      return best == null
          ? null
          : '${state.profileLabel(best.key)} · ${delayLabel(text, best.value)}';
    }

    // "Germany right now · 42 ms": the quickest place at the last test.
    String? quickestNow() {
      AvailableServer? best;
      int bestMs = 1 << 30;
      for (final AvailableServer s in state.servers.where(fastestCandidate)) {
        final int? ms = latency.forServer(s.code)?.milliseconds;
        if (ms != null && ms < bestMs) {
          best = s;
          bestMs = ms;
        }
      }
      return best == null
          ? null
          : text.serversFastestNow(labels[best.code]!.title, bestMs);
    }

    Widget row(AvailableServer candidate) => _PlaceRow(
      result: lastResult(candidate),
      server: candidate,
      label: labels[candidate.code]!,
      reading: latency.forServer(candidate.code),
      selected: !fastest && candidate.code == serverCode,
      onTap: candidate.maintenance
          ? null
          : kNewLayout
          ? () => _connectTo(candidate.code)
          : () => _pickServer(candidate.code),
    );

    final List<AvailableServer> shownPlaces = places.where(matches).toList();
    final List<AvailableServer> shownLinks = ownLinks.where(matches).toList();

    return NebulaPage(
      title: text.serversTitle,
      trailing:
          (ref.watch(subscriptionsProvider).value ?? const <Object>[])
              .isNotEmpty
          ? IconButton(
              tooltip: text.serversRefreshSubscriptions,
              constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
              onPressed: _refreshing ? null : _refreshSubscriptions,
              icon: _refreshing
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Icon(Icons.refresh, color: palette.textMuted),
            )
          : null,
      // The new layout connects on a tap; the button stays only for a
      // protocol picked by hand under Advanced.
      footer: kNewLayout && !(advancedOpen && server != null && !fastest)
          ? null
          : NebulaButton(
              label: fastest
                  ? text.useFastest
                  : server == null
                  ? text.useServer
                  : text.useNamedServer(labels[server.code]!.title),
              onPressed: fastest
                  ? () {
                      ref
                          .read(devicesControllerProvider.notifier)
                          .chooseFastest();
                      Navigator.of(context).maybePop();
                    }
                  : server == null
                  ? null
                  : () {
                      ref
                          .read(devicesControllerProvider.notifier)
                          .choose(server.code, profileCode);
                      Navigator.of(context).maybePop();
                    },
            ),
      children: <Widget>[
        if (fastestOffered) ...<Widget>[
          const SizedBox(height: 8),
          _FastestCard(
            selected: fastest,
            onTap: kNewLayout ? () => _connectTo(null) : _pickFastest,
            note: kNewLayout ? quickestNow() : null,
          ),
        ],
        if (state.servers.length >= _searchFrom) ...<Widget>[
          const SizedBox(height: 16),
          NebulaField(
            label: text.serversSearch,
            labelVisible: false,
            hint: text.serversSearch,
            prefixIcon: Icons.search,
            autocorrect: false,
            textInputAction: TextInputAction.search,
            onChanged: (String value) => setState(() => _query = value),
          ),
        ],
        if (places.isNotEmpty || ownLinks.isEmpty) ...<Widget>[
          _SectionWithTest(
            title: text.serversLocations,
            busy: latency.isMeasuring,
            tested: latency.hasResults,
            canMeasure: canMeasure,
            onTest: () =>
                ref.read(serverLatencyProvider.notifier).measure(state.servers),
          ),
          if (shownPlaces.isEmpty && query.isNotEmpty)
            _NoMatch(text.serversNoMatch)
          else
            NebulaRowGroup(
              children: <Widget>[
                for (final AvailableServer s in shownPlaces) row(s),
              ],
            ),
        ],
        if (ownLinks.isNotEmpty) ...<Widget>[
          if (places.isEmpty)
            _SectionWithTest(
              title: text.ownLinksTitle,
              busy: latency.isMeasuring,
              tested: latency.hasResults,
              canMeasure: canMeasure,
              onTest: () => ref
                  .read(serverLatencyProvider.notifier)
                  .measure(state.servers),
            )
          else
            NebulaSectionLabel(text.ownLinksTitle),
          if (shownLinks.isEmpty && query.isNotEmpty)
            _NoMatch(text.serversNoMatch)
          else
            NebulaRowGroup(
              children: <Widget>[
                for (final AvailableServer s in shownLinks) row(s),
              ],
            ),
        ],
        // The protocol is a detail of one location. Fastest picks its own,
        // so there is nothing to fold out under it.
        // One protocol (WARP): nothing to choose, and "Automatic" would be
        // that same protocol under a second name.
        if (server != null &&
            !fastest &&
            server.profiles.length > 1) ...<Widget>[
          const SizedBox(height: 8),
          NebulaRowGroup(
            children: <Widget>[
              NebulaRow(
                title: text.serversAdvanced,
                subtitle: text.protocolForServer(labels[server.code]!.title),
                toggled: advancedOpen,
                onTap: () => setState(() => _advancedOpen = !advancedOpen),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Flexible(
                      child: Text(
                        profileCode == null ||
                                profileCode == automaticProfileCode
                            ? text.protocolAutomatic
                            : state.profileLabel(profileCode),
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          color: palette.textMuted,
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    ExcludeSemantics(
                      child: AnimatedRotation(
                        turns: advancedOpen ? 0.5 : 0,
                        duration: const Duration(milliseconds: 180),
                        curve: Curves.easeOut,
                        child: Icon(
                          Icons.expand_more,
                          size: 20,
                          color: palette.textMuted,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (advancedOpen) ...<Widget>[
            // Every protocol is listed, working from here or not: one blocked
            // on this network can work on another, or on another server. The
            // test beside the heading says which answer right now, by sending
            // a real request through each -- v2ray's "real delay".
            _SectionWithTest(
              title: text.protocolForServer(labels[server.code]!.title),
              busy: pinging,
              tested: state.delaysFor(server.code).isNotEmpty,
              canMeasure: canMeasure,
              // Two tests, as v2rayN: the delay test (almost no data) and,
              // asked for on its own and after saying so, the speed test
              // that downloads through each protocol.
              onTest: () => ref
                  .read(devicesControllerProvider.notifier)
                  .pingProtocols(
                    ref.read(deviceIdStoreProvider).read() ?? '',
                    server: server,
                    measureSpeed: false,
                  ),
              onTestSpeed: () async {
                final bool go = await showNebulaConfirm(
                  context,
                  title: text.testSpeedQuestion,
                  body: text.testSpeedBody,
                  action: text.testSpeed,
                  cancel: text.cancel,
                );
                if (!go || !mounted) {
                  return;
                }
                await ref
                    .read(devicesControllerProvider.notifier)
                    .pingProtocols(
                      ref.read(deviceIdStoreProvider).read() ?? '',
                      server: server,
                    );
              },
            ),
            RadioGroup<String>(
              groupValue: profileCode,
              onChanged: (String? code) {
                if (code != null) {
                  setState(() => _profileCode = code);
                }
              },
              child: NebulaRowGroup(
                children: <Widget>[
                  // First and the default: the app tries the protocols below
                  // in this order until one works.
                  _ProtocolRow(
                    code: automaticProfileCode,
                    title: text.protocolAutomatic,
                    selected: profileCode == automaticProfileCode,
                    onTap: () =>
                        setState(() => _profileCode = automaticProfileCode),
                  ),
                  for (final AvailableProfile profile in orderedProfiles(
                    server.profiles,
                    state.delaysFor(server.code),
                    pinging: pinging,
                  ))
                    if (!isDnsTunnelProfile(profile.code))
                      _ProtocolRow(
                        code: profile.code,
                        title: state.profileLabel(profile.code),
                        subtitle: delayLabel(
                          text,
                          state.delaysFor(server.code)[profile.code],
                        ),
                        delay: state.delaysFor(server.code)[profile.code],
                        selected: profile.code == profileCode,
                        onTap: () =>
                            setState(() => _profileCode = profile.code),
                      ),
                  // The DNS tunnel's engines as one family, folded: each is
                  // slow and for when nothing else gets through.
                  ..._dnsTunnelRows(text, server, profileCode),
                ],
              ),
            ),
            if (server.code == LocalServerRepository.importedCode && !pinging)
              _RemoveFailed(
                failed: <String>{
                  for (final MapEntry<String, ProtocolDelay> entry
                      in state.delaysFor(server.code).entries)
                    if (entry.value.outcome == DelayOutcome.failed) entry.key,
                },
              ),
          ],
        ],
      ],
    );
  }

  List<Widget> _dnsTunnelRows(
    AppText text,
    AvailableServer server,
    String? profileCode,
  ) {
    final List<AvailableProfile> engines = <AvailableProfile>[
      for (final AvailableProfile profile in server.profiles)
        if (isDnsTunnelProfile(profile.code)) profile,
    ];
    if (engines.isEmpty) {
      return const <Widget>[];
    }
    final bool open = _dnsTunnelOpen ?? isDnsTunnelProfile(profileCode);
    return <Widget>[
      NebulaRow(
        title: text.dnsTunnelFamily,
        subtitle: text.dnsTunnelFamilyEngines(
          engines
              .map(
                (AvailableProfile p) =>
                    kDnsTunnelEngineName[dnsTunnelEngineOf(p.code)]!,
              )
              .join(', '),
        ),
        toggled: open,
        onTap: () => setState(() => _dnsTunnelOpen = !open),
        trailing: ExcludeSemantics(
          child: Icon(
            open ? Icons.expand_less : Icons.expand_more,
            size: 20,
            color: context.palette.textMuted,
          ),
        ),
      ),
      if (open)
        for (final AvailableProfile profile in engines)
          _ProtocolRow(
            code: profile.code,
            title: kDnsTunnelEngineName[dnsTunnelEngineOf(profile.code)]!,
            selected: profile.code == profileCode,
            onTap: () => setState(() => _profileCode = profile.code),
          ),
    ];
  }

  static AvailableServer? _serverIn(DevicesState state, String? code) {
    if (code == null) {
      return null;
    }
    for (final AvailableServer server in state.servers) {
      if (server.code == code) {
        return server;
      }
    }
    return null;
  }
}

/// The large choice on top: let the app pick the server and protocol.
class _FastestCard extends StatelessWidget {
  const _FastestCard({required this.selected, required this.onTap, this.note});

  final bool selected;
  final VoidCallback onTap;

  /// Replaces the explanation once a test has said which place leads.
  final String? note;

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    final NebulaPalette p = context.palette;
    final BorderRadius radius = BorderRadius.circular(p.radiusMd);
    final bool glass = kNewLayout && p.look == NebulaLook.glass;
    return NebulaPressable(
      onTap: onTap,
      selected: selected,
      borderRadius: radius,
      child: _GlassIf(
        glass: glass,
        radius: p.radiusMd,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOut,
          constraints: const BoxConstraints(minHeight: 76),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          decoration: glass
              ? BoxDecoration(
                  borderRadius: radius,
                  border: selected
                      ? Border.all(color: p.blue.withValues(alpha: 0.6))
                      : null,
                )
              : BoxDecoration(
                  color: selected ? p.blue.withValues(alpha: 0.14) : p.surface,
                  borderRadius: radius,
                  border: Border.all(
                    color: selected ? p.blue : p.hairline,
                    width: selected ? 1.5 : 1,
                  ),
                ),
          child: Row(
            children: <Widget>[
              ExcludeSemantics(
                child: Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: p.blue,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(Icons.bolt, color: p.onAccent, size: 22),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      text.serversFastest,
                      style: TextStyle(
                        fontSize: 17,
                        height: 22 / 17,
                        fontWeight: FontWeight.w600,
                        color: p.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      note ?? text.serversFastestNote,
                      style: TextStyle(
                        fontSize: 13,
                        height: 18 / 13,
                        color: p.textMuted,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              _Check(selected: selected),
            ],
          ),
        ),
      ),
    );
  }
}

/// One location: flag, name, latency, and a check when it is the one.
class _PlaceRow extends StatelessWidget {
  const _PlaceRow({
    required this.server,
    required this.label,
    required this.reading,
    required this.selected,
    required this.onTap,
    this.result,
  });

  /// The last protocol test, in words; null when there is none.
  final String? result;
  final AvailableServer server;
  final ServerLabel label;
  final ServerLatency? reading;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    final NebulaPalette p = context.palette;
    final bool ownLinks = isOwnLinkCode(server.code);
    return NebulaRow(
      leading: server.code == kWarpServerCode
          ? Icon(Icons.cloud_outlined, size: 22, color: p.blueText)
          : ownLinks
          ? Icon(Icons.link, size: 22, color: p.textMuted)
          : PlaceFlags(exit: label.place.country, via: label.place.via),
      title: label.title,
      titleColor: selected ? p.blueText : null,
      subtitle: server.maintenance
          ? text.serverUnderMaintenance
          // A group of this device's own links: how many, not a code.
          : ownLinks && server.publicHost.isEmpty
          ? text.freeSubscriptionCount(server.profiles.length)
          : result,
      // Under maintenance: listed, amber, and not to be picked.
      subtitleColor: server.maintenance ? p.amberText : null,
      selected: selected,
      onTap: onTap,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (reading != null)
            kNewLayout ? _LatencyDot(reading!) : _Latency(reading!),
          if (!kNewLayout) ...<Widget>[
            const SizedBox(width: 12),
            _Check(selected: selected),
          ],
        ],
      ),
    );
  }
}

/// Signal bars and the figure. Bars alone are a guess; the figure is the
/// reading, and the one a screen reader gets.
class _Latency extends StatelessWidget {
  const _Latency(this.reading);

  final ServerLatency reading;

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    final NebulaPalette p = context.palette;
    final int? ms = reading.milliseconds;
    final int bars = ms == null
        ? 0
        : ms < 150
        ? 3
        : ms < 400
        ? 2
        : 1;
    final bool answered = reading.status == LatencyStatus.reachable;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        ExcludeSemantics(
          child: SizedBox(
            width: 14,
            height: 12,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: <Widget>[
                for (int i = 0; i < 3; i++)
                  Container(
                    width: 3,
                    height: 4.0 + 4 * i,
                    decoration: BoxDecoration(
                      color: i < bars ? p.textPrimary : p.border,
                      borderRadius: BorderRadius.circular(1),
                    ),
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(width: 6),
        Text(
          reading.label(text),
          style: TextStyle(
            fontFamily: answered ? 'GeistMono' : null,
            fontSize: 13,
            color: answered ? p.textPrimary : p.textMuted,
          ),
        ),
      ],
    );
  }
}

/// The selected mark: a filled check, or an empty ring of the same size so
/// rows do not shift when the choice moves.
class _Check extends StatelessWidget {
  const _Check({required this.selected});

  final bool selected;

  @override
  Widget build(BuildContext context) {
    final NebulaPalette p = context.palette;
    return ExcludeSemantics(
      child: AnimatedSwitcher(
        duration: const Duration(milliseconds: 140),
        switchInCurve: Curves.easeOut,
        transitionBuilder: (Widget child, Animation<double> a) =>
            ScaleTransition(
              scale: Tween<double>(begin: 0.8, end: 1).animate(a),
              child: FadeTransition(opacity: a, child: child),
            ),
        child: selected
            ? Icon(
                Icons.check_circle,
                key: const ValueKey<bool>(true),
                size: 22,
                color: p.blue,
              )
            : Icon(
                Icons.radio_button_unchecked,
                key: const ValueKey<bool>(false),
                size: 22,
                color: p.border,
              ),
      ),
    );
  }
}

class _NoMatch extends StatelessWidget {
  const _NoMatch(this.message);

  final String message;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 16),
    child: Text(
      message,
      style: TextStyle(fontSize: 14, color: context.palette.textMuted),
    ),
  );
}

/// A protocol's last test, in words: "42 ms · 48 Mbit/s"; null while testing.
String? delayLabel(AppText text, ProtocolDelay? delay) {
  if (delay == null || delay.outcome == DelayOutcome.testing) {
    return null;
  }
  final String latency = text.latencyMilliseconds(delay.milliseconds ?? -1);
  final double? megabits = delay.megabits;
  if (megabits == null) {
    return latency;
  }
  // Nothing arrived: 0, the figure that says why the route does not work.
  final double shown = megabits < 0 ? 0 : megabits;
  return '$latency · ${text.speedMegabits(shown < 10 ? shown.toStringAsFixed(1) : shown.round().toString())}';
}

/// One protocol in the radio list.
class _ProtocolRow extends StatelessWidget {
  const _ProtocolRow({
    required this.code,
    required this.title,
    required this.selected,
    required this.onTap,
    this.subtitle,
    this.delay,
  });

  final String code;
  final String title;
  final String? subtitle;

  /// The last test, for the dot's colour.
  final ProtocolDelay? delay;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final NebulaPalette p = context.palette;
    if (kNewLayout) {
      // The last test on the row, as on the mock-up: a dot that says
      // whether it answered, and the figures.
      // The figures go under the name: beside it they pushed the radio
      // off a phone's edge.
      return NebulaRow(
        title: title,
        subtitle: subtitle,
        selected: selected,
        onTap: onTap,
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (subtitle != null)
              _Dot(color: (delay?.milliseconds ?? -1) > 0 ? p.ok : p.red),
            Radio<String>(value: code, activeColor: p.blue),
          ],
        ),
      );
    }
    return NebulaRow(
      title: title,
      subtitle: subtitle,
      selected: selected,
      onTap: onTap,
      trailing: Radio<String>(value: code, activeColor: p.blue),
    );
  }
}

/// A section label doubling as the control that tests what is listed under
/// it. Beside the list rather than in the app bar: testing is something a
/// person does while comparing these rows.
class _SectionWithTest extends StatelessWidget {
  const _SectionWithTest({
    required this.title,
    required this.busy,
    required this.tested,
    required this.canMeasure,
    required this.onTest,
    this.onTestSpeed,
  });

  final String title;
  final bool busy;
  final bool tested;
  final bool canMeasure;
  final VoidCallback onTest;

  /// With it, two tests (Delay, Speed) in place of one.
  final VoidCallback? onTestSpeed;

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: <Widget>[
        Expanded(child: NebulaSectionLabel(title)),
        if (busy)
          const Padding(
            padding: EdgeInsets.all(15),
            child: SizedBox(
              height: 14,
              width: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          )
        else
        // Disabled rather than hidden while connected, so the control does
        // not appear and vanish as the tunnel comes up: with the tunnel up,
        // a request could go through it and report on the wrong path.
        if (onTestSpeed != null && canMeasure) ...<Widget>[
          NebulaButton.text(label: text.testDelay, onPressed: onTest),
          NebulaButton.text(label: text.testSpeed, onPressed: onTestSpeed),
        ] else
          NebulaButton.text(
            label: canMeasure
                ? (tested ? text.latencyTestAgain : text.latencyTest)
                : text.latencyDisconnectToTest,
            onPressed: canMeasure ? onTest : null,
          ),
      ],
    );
  }
}

/// After a test of the links added by hand: removes those that failed it,
/// once confirmed. Subscriptions' links come back with their next refresh, so
/// only these.
class _RemoveFailed extends ConsumerWidget {
  const _RemoveFailed({required this.failed});

  final Set<String> failed;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (failed.isEmpty) {
      return const SizedBox.shrink();
    }
    final AppText text = AppText.of(context);
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: NebulaButton.text(
        label: text.removeFailed(failed.length),
        danger: true,
        onPressed: () async {
          final bool sure = await showNebulaConfirm(
            context,
            title: text.removeFailedTitle(failed.length),
            body: text.removeFailedBody,
            action: text.freeRemove,
            cancel: text.cancel,
            destructive: true,
          );
          if (!sure) {
            return;
          }
          await ref.read(freeProfilesProvider.notifier).removeCodes(failed);
          await ref.read(devicesControllerProvider.notifier).load();
        },
      ),
    );
  }
}

/// A glass panel round [child] on the new layout's Liquid glass.
class _GlassIf extends StatelessWidget {
  const _GlassIf({
    required this.glass,
    required this.radius,
    required this.child,
  });

  final bool glass;
  final double radius;
  final Widget child;

  @override
  Widget build(BuildContext context) =>
      glass ? NebulaPanel(radius: radius, child: child) : child;
}

/// A small status dot with a soft glow, as on the mock-up.
class _Dot extends StatelessWidget {
  const _Dot({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: Container(
      width: 8,
      height: 8,
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        boxShadow: <BoxShadow>[
          BoxShadow(color: color.withValues(alpha: 0.6), blurRadius: 8),
        ],
      ),
    ),
  );
}

/// The new layout's latency: a dot (green quick, amber slow, red no
/// answer) and the figure.
class _LatencyDot extends StatelessWidget {
  const _LatencyDot(this.reading);

  final ServerLatency reading;

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    final NebulaPalette p = context.palette;
    final int? ms = reading.milliseconds;
    final bool answered = reading.status == LatencyStatus.reachable;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        _Dot(
          color: !answered || ms == null
              ? p.red
              : ms < 150
              ? p.ok
              : p.amber,
        ),
        const SizedBox(width: 8),
        Text(
          reading.label(text),
          style: TextStyle(
            fontSize: 13,
            color: answered ? p.textPrimary : p.textMuted,
          ),
        ),
      ],
    );
  }
}
