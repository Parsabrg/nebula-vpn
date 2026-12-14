import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/account/account_repository.dart';
import '../../core/format/dates.dart';
import '../../core/servers/server_place.dart';
import '../../core/servers/server_repository.dart';
import '../../core/theme/color_tokens.dart';
import '../../core/theme/new_layout.dart';
import '../../core/widgets/country_flag.dart';
import '../../core/widgets/nebula/nebula_controls.dart';
import '../../core/widgets/nebula/nebula_data.dart';
import '../../core/widgets/nebula/nebula_feedback.dart';
import '../../core/widgets/nebula/nebula_page.dart';
import '../../core/widgets/nebula/nebula_rows.dart';
import '../../core/widgets/nebula/nebula_surface.dart';
import '../../core/widgets/panel/panel_atoms.dart';
import '../../core/widgets/refresh_while_visible.dart';
import '../../l10n/app_localizations.dart';
import '../account/account_controller.dart';
import 'devices_controller.dart';

/// View, rename and revoke the devices on this account.
///
/// Scope is deliberately that. No connecting another device, no reading
/// another device's configuration -- a screen that can act on a device you
/// are not holding should be able to do as little as possible.
class DevicesScreen extends ConsumerStatefulWidget {
  const DevicesScreen({super.key});

  @override
  ConsumerState<DevicesScreen> createState() => _DevicesScreenState();
}

class _DevicesScreenState extends ConsumerState<DevicesScreen>
    with RefreshWhileVisible<DevicesScreen> {
  // Loaded once, in initState, the list went on showing devices revoked
  // elsewhere for as long as the app stayed open. See RefreshWhileVisible.
  @override
  Duration get refreshInterval => ref.read(accountRefreshIntervalProvider);

  @override
  void refresh() {
    unawaited(ref.read(accountControllerProvider.notifier).refresh());
  }

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    final AccountState state = ref.watch(accountControllerProvider);

    ref.listen<AccountState>(accountControllerProvider, (
      AccountState? previous,
      AccountState next,
    ) {
      final String? message = next.actionErrorMessage;
      if (message != null && message != previous?.actionErrorMessage) {
        showNebulaSnackbar(context, message);
      }
    });

    final AccountSummary? account = state.account;
    return NebulaPage(
      title: text.tabDevices,
      showBack: false,
      // The new layout's count beside the title, as on the mock-up.
      trailing: kNewLayout && account != null
          ? NebulaPanel(
              radius: 999,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
              child: Text(
                '${account.devicesInUse} / ${account.deviceLimit}',
                semanticsLabel: text.devicesOfLimit(
                  account.devicesInUse,
                  account.deviceLimit,
                ),
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: context.palette.textMuted,
                ),
              ),
            )
          : null,
      children: _body(context, state),
    );
  }

  List<Widget> _body(BuildContext context, AccountState state) {
    final AppText text = AppText.of(context);
    final NebulaPalette palette = context.palette;

    switch (state.loadStatus) {
      case AccountLoadStatus.loading:
        return const <Widget>[
          SizedBox(height: 16),
          _SkeletonDeviceRow(),
          _SkeletonDeviceRow(),
        ];

      case AccountLoadStatus.failed:
        return <Widget>[
          const SizedBox(height: 16),
          NebulaNotice(
            text: state.loadErrorMessage ?? text.couldNotLoadDevices,
            kind: NebulaNoticeKind.error,
          ),
          const SizedBox(height: 12),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: NebulaButton.text(
              label: text.ctaTryAgain,
              onPressed: () =>
                  ref.read(accountControllerProvider.notifier).load(),
            ),
          ),
        ];

      case AccountLoadStatus.loaded:
        final AccountSummary account = state.account!;
        if (kNewLayout) {
          return _newBody(context, state, account);
        }
        return <Widget>[
          NebulaLedeMeter(
            label: text.devicesOfLimit(
              account.devicesInUse,
              account.deviceLimit,
            ),
            value: '${account.devicesInUse} / ${account.deviceLimit}',
            fraction: account.deviceLimit <= 0
                ? 0
                : account.devicesInUse / account.deviceLimit,
          ),
          NebulaSectionLabel(text.devicesSignedIn),
          NebulaRowGroup(
            children: <Widget>[
              for (final AccountDevice device in state.devices)
                NebulaRow(
                  icon: _platformIcon(device.platform),
                  title: device.name,
                  subtitle: _meta(
                    context,
                    text,
                    device,
                    ref.watch(deviceServersProvider).value ??
                        const <AvailableServer>[],
                  ),
                  onTap: () => _renameDevice(context, ref, device),
                  // The current device has no Revoke: revoking the device
                  // you are holding would drop your own tunnel, and the
                  // server refuses it anyway.
                  trailing: device.isCurrent
                      ? NebulaRowTrailing.badge(
                          context,
                          text.deviceThisDeviceBadge,
                        )
                      : _RevokeAction(
                          device: device,
                          busy: state.revokingDeviceId == device.id,
                        ),
                ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            '${text.devicesRenameHint} ${text.revokeFootnote}',
            style: TextStyle(fontSize: 12, color: palette.textMuted),
          ),
          const SizedBox(height: 8),
        ];
    }
  }

  /// The new layout: the count beside the title, this device first as a
  /// card, then one line per other device: where, and since when. Server
  /// codes this app no longer lists (old servers) are left out rather
  /// than shown as codes. Rename and Revoke sit under the row's menu.
  List<Widget> _newBody(
    BuildContext context,
    AccountState state,
    AccountSummary account,
  ) {
    final AppText text = AppText.of(context);
    final NebulaPalette p = context.palette;
    final List<AvailableServer> servers = ref
        .watch(devicesControllerProvider)
        .servers;
    final bool online = ref.watch(
      devicesControllerProvider.select((s) => s.tunnelEstablished),
    );
    final Map<String, ServerLabel> labels = serverLabels(
      servers,
      text,
      Localizations.localeOf(context).languageCode,
    );
    final List<AccountDevice> devices = state.devices;
    final AccountDevice? mine = devices
        .where((AccountDevice d) => d.isCurrent)
        .firstOrNull;
    final List<AccountDevice> others = devices
        .where((AccountDevice d) => !d.isCurrent)
        .toList();

    ServerPlace? placeOfDevice(AccountDevice d) {
      for (final String code in d.serverCodes) {
        final ServerLabel? label = labels[code];
        if (label != null) {
          return label.place;
        }
      }
      return null;
    }

    // One place and how many more: every server a device ever used made
    // rows four lines long.
    String placesOf(AccountDevice d) {
      final List<String> all = <String>{
        for (final String code in d.serverCodes)
          if (labels[code] != null) labels[code]!.title,
      }.toList();
      return all.isEmpty
          ? ''
          : all.length == 1
          ? all.first
          : '${all.first} +${all.length - 1}';
    }

    return <Widget>[
      const SizedBox(height: 8),
      if (mine != null)
        NebulaPanel(
          radius: p.radiusLg,
          padding: const EdgeInsets.all(16),
          child: NebulaPressable(
            semanticLabel: '${mine.name}, ${text.deviceThisDeviceBadge}',
            excludeChildSemantics: true,
            borderRadius: BorderRadius.circular(p.radiusLg),
            onTap: () => _renameDevice(context, ref, mine),
            child: Row(
              children: <Widget>[
                Container(
                  width: 46,
                  height: 46,
                  decoration: BoxDecoration(
                    color: p.blue.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(15),
                  ),
                  child: Icon(
                    _platformIcon(mine.platform),
                    color: p.blue,
                    size: 24,
                  ),
                ),
                const SizedBox(width: 13),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        mine.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w600,
                          color: p.textMax,
                        ),
                      ),
                      const SizedBox(height: 3),
                      // "● This device · on now" while this device's
                      // tunnel is up, as on the mock-up.
                      Row(
                        children: <Widget>[
                          if (online) ...<Widget>[
                            Container(
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                color: p.ok,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 6),
                          ],
                          Flexible(
                            child: Text(
                              <String>[
                                text.deviceThisDeviceBadge,
                                if (online) text.deviceOnNow,
                                // No live credential: said, not left blank.
                                if (placeOfDevice(mine) == null)
                                  text.deviceNoPeer,
                              ].join(' · '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12.5,
                                color: p.textMuted,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                if (placeOfDevice(mine) case final ServerPlace place)
                  PlaceFlags(exit: place.country, via: place.via),
              ],
            ),
          ),
        ),
      if (others.isNotEmpty) ...<Widget>[
        NebulaSectionLabel(text.devicesOther),
        NebulaRowGroup(
          children: <Widget>[
            for (final AccountDevice device in others)
              NebulaRow(
                icon: _platformIcon(device.platform),
                title: device.name,
                oneLine: true,
                subtitle: <String>[
                  if (placesOf(device).isNotEmpty)
                    placesOf(device)
                  else
                    text.deviceNoPeer,
                  formatShortDate(context, device.registeredAt),
                ].join(' · '),
                onTap: () => _renameDevice(context, ref, device),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    if (placeOfDevice(device) case final ServerPlace place)
                      PlaceFlags(
                        exit: place.country,
                        via: place.via,
                        width: 22,
                      ),
                    if (state.revokingDeviceId == device.id)
                      const Padding(
                        padding: EdgeInsets.all(13),
                        child: SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      )
                    else
                      _DeviceMenu(device: device),
                  ],
                ),
              ),
          ],
        ),
      ],
      const SizedBox(height: 8),
    ];
  }

  /// `this device · tunnelling` or `peer on de-fra-1 · registered 2 Sep`.
  ///
  /// Says what the server actually reports. A device with no live credential
  /// says so rather than being described as connected somewhere.
  static String _meta(
    BuildContext context,
    AppText text,
    AccountDevice device,
    List<AvailableServer> servers,
  ) {
    final List<String> places = devicePlaces(
      device.serverCodes,
      servers,
      text,
      Localizations.localeOf(context).languageCode,
    );
    final String where = places.isEmpty
        ? text.deviceNoPeer
        : text.devicePeerOn(places.join(', '));
    if (device.isCurrent) {
      return text.deviceThisDevice(where);
    }
    return text.deviceRegistered(
      where,
      formatShortDate(context, device.registeredAt),
    );
  }

  static IconData _platformIcon(String platform) {
    switch (platform) {
      case 'android':
        return Icons.smartphone;
      case 'windows':
        return Icons.laptop_windows;
      case 'linux':
        return Icons.computer;
      default:
        return Icons.devices_other;
    }
  }
}

class _RevokeAction extends ConsumerWidget {
  const _RevokeAction({required this.device, required this.busy});

  final AccountDevice device;
  final bool busy;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (busy) {
      return SizedBox(
        width: 44,
        height: 44,
        child: Center(
          child: SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: context.palette.textMuted,
            ),
          ),
        ),
      );
    }
    final AppText text = AppText.of(context);
    return NebulaButton.rowAction(
      label: text.revoke,
      danger: true,
      onPressed: () async {
        final bool confirmed = await showNebulaConfirm(
          context,
          title: text.revokeDeviceQuestion(device.name),
          body: text.revokeDeviceBody,
          action: text.revoke,
          cancel: text.cancel,
          destructive: true,
        );
        if (confirmed) {
          await ref
              .read(accountControllerProvider.notifier)
              .revokeDevice(device.id);
        }
      },
    );
  }
}

/// Rename and Revoke for another device, behind one icon.
class _DeviceMenu extends ConsumerWidget {
  const _DeviceMenu({required this.device});

  final AccountDevice device;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AppText text = AppText.of(context);
    final NebulaPalette p = context.palette;
    return PopupMenuButton<String>(
      icon: Icon(Icons.more_horiz, color: p.textMuted),
      tooltip: MaterialLocalizations.of(context).showMenuTooltip,
      onSelected: (String choice) async {
        if (choice == 'rename') {
          await _renameDevice(context, ref, device);
          return;
        }
        final bool confirmed = await showNebulaConfirm(
          context,
          title: text.revokeDeviceQuestion(device.name),
          body: text.revokeDeviceBody,
          action: text.revoke,
          cancel: text.cancel,
          destructive: true,
        );
        if (confirmed) {
          await ref
              .read(accountControllerProvider.notifier)
              .revokeDevice(device.id);
        }
      },
      itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
        PopupMenuItem<String>(value: 'rename', child: Text(text.renameDevice)),
        PopupMenuItem<String>(
          value: 'revoke',
          child: Text(text.revoke, style: TextStyle(color: p.redText)),
        ),
      ],
    );
  }
}

class _SkeletonDeviceRow extends StatelessWidget {
  const _SkeletonDeviceRow();

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: context.palette.hairline)),
      ),
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: const Row(
        children: <Widget>[
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              SkeletonBar(width: 120, height: 14),
              SizedBox(height: 6),
              SkeletonBar(width: 168, height: 10),
            ],
          ),
        ],
      ),
    );
  }
}

/// Asks for a new name for [device] and saves it.
Future<void> _renameDevice(
  BuildContext context,
  WidgetRef ref,
  AccountDevice device,
) async {
  final AppText text = AppText.of(context);
  final TextEditingController field = TextEditingController(text: device.name);
  final String? name = await showDialog<String>(
    context: context,
    builder: (BuildContext context) => NebulaDialog(
      title: text.renameDevice,
      content: NebulaField(
        label: text.deviceNameLabel,
        controller: field,
        autofocus: true,
        inputFormatters: <TextInputFormatter>[
          LengthLimitingTextInputFormatter(80),
        ],
        onSubmitted: (String value) => Navigator.of(context).pop(value),
      ),
      actions: <Widget>[
        NebulaButton.secondary(
          label: text.cancel,
          onPressed: () => Navigator.of(context).pop(),
        ),
        NebulaButton(
          label: text.save,
          onPressed: () => Navigator.of(context).pop(field.text),
        ),
      ],
    ),
  );
  field.dispose();
  final String? trimmed = name?.trim();
  if (trimmed == null || trimmed.isEmpty || trimmed == device.name) {
    return;
  }
  await ref
      .read(accountControllerProvider.notifier)
      .renameDevice(device.id, trimmed);
}

/// The servers a device holds credentials on, as the picker names them
/// ("Germany", "Netherlands") rather than by code. A relay is left out: the
/// API lists one beside its exit, whose credential it uses. A code this
/// device's list does not have is shown as it is.
/// The server list the device rows name places from. Codes are shown as
/// they are while it loads, or if it cannot.
final FutureProvider<List<AvailableServer>> deviceServersProvider =
    FutureProvider.autoDispose<List<AvailableServer>>(
      (Ref ref) => ref.watch(serverRepositoryProvider).listAvailableServers(),
    );

@visibleForTesting
List<String> devicePlaces(
  List<String> codes,
  List<AvailableServer> servers,
  AppText text,
  String language,
) {
  final Map<String, ServerLabel> labels = serverLabels(servers, text, language);
  final Map<String, AvailableServer> byCode = <String, AvailableServer>{
    for (final AvailableServer server in servers) server.code: server,
  };
  final List<String> places = <String>[];
  for (final String code in codes) {
    final AvailableServer? server = byCode[code];
    if (server != null && placeOf(server).via != null) {
      continue;
    }
    final String place = labels[code]?.title ?? code;
    if (!places.contains(place)) {
      places.add(place);
    }
  }
  return places;
}
