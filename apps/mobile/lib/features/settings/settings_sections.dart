import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/app_info.dart';
import '../../core/settings/advanced_settings_controller.dart';
import '../../core/settings/locale_controller.dart';
import '../../core/updates/update_check.dart';
import '../../core/widgets/nebula/nebula_controls.dart';
import '../../core/widgets/nebula/nebula_data.dart';
import '../../core/widgets/nebula/nebula_feedback.dart';
import '../../core/widgets/nebula/nebula_rows.dart';
import '../../core/wireguard/native_tunnel_channel.dart';
import '../../l10n/app_localizations.dart';
import '../account/update_dialog.dart';

/// Android's always-on and block-without-VPN switches for this app, read
/// from Android each time the row is built or the app comes back to the
/// front (from Android's VPN settings, typically).
final androidKillSwitchProvider =
    FutureProvider.autoDispose<({bool alwaysOn, bool lockdown})?>(
      (Ref ref) => const NativeTunnelChannel().killSwitch(),
    );

/// What Android has switched on, never assumed: it used to say "off" while
/// both switches were on.
String androidKillSwitchMeta(
  AppText text,
  ({bool alwaysOn, bool lockdown})? state,
) => switch (state) {
  (alwaysOn: true, lockdown: true) => text.killSwitchMetaOn,
  (alwaysOn: true, lockdown: false) => text.killSwitchMetaAlwaysOn,
  (alwaysOn: false, lockdown: _) => text.killSwitchMeta,
  null => text.killSwitchMetaUnknown,
};

/// The Android kill switch: a row that explains and opens Android's own
/// screen, in amber until Android blocks traffic without the VPN -- the one
/// protection the app cannot switch on itself.
class AndroidKillSwitchRow extends ConsumerStatefulWidget {
  const AndroidKillSwitchRow({required this.onTap, super.key});

  final VoidCallback onTap;

  @override
  ConsumerState<AndroidKillSwitchRow> createState() =>
      _AndroidKillSwitchRowState();
}

class _AndroidKillSwitchRowState extends ConsumerState<AndroidKillSwitchRow> {
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: () => ref.invalidate(androidKillSwitchProvider),
    );
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    final ({bool alwaysOn, bool lockdown})? state = ref
        .watch(androidKillSwitchProvider)
        .value;
    return NebulaRow(
      icon: Icons.shield_outlined,
      title: text.killSwitch,
      subtitle: androidKillSwitchMeta(text, state),
      tone: state?.lockdown == true ? NebulaTone.normal : NebulaTone.warn,
      trailing: NebulaRowTrailing.external(context),
      onTap: widget.onTap,
    );
  }
}

/// Explains first, then opens Android's own screen: Android's always-on and
/// block-without-VPN switches are the only real kill switch, and no app can
/// turn them on for itself.
Future<void> openKillSwitch(BuildContext context) async {
  final AppText text = AppText.of(context);
  final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
  final bool? proceed = await showDialog<bool>(
    context: context,
    builder: (BuildContext context) => NebulaDialog(
      title: text.killSwitch,
      body: text.killSwitchBody,
      actions: <Widget>[
        NebulaButton.secondary(
          label: text.killSwitchNotNow,
          onPressed: () => Navigator.of(context).pop(false),
        ),
        NebulaButton(
          label: text.killSwitchOpen,
          onPressed: () => Navigator.of(context).pop(true),
        ),
      ],
    ),
  );
  if (proceed != true) {
    return;
  }
  final bool opened = await const NativeTunnelChannel().openVpnSettings();
  if (!opened) {
    messenger.showSnackBar(
      SnackBar(content: Text(text.killSwitchCouldNotOpen)),
    );
  }
}

/// `off` rather than a blank when nothing is excluded: an empty line reads
/// as "not implemented yet", and this setting has a real state.
String bypassDomainsMeta(AppText text, List<String> domains) => domains.isEmpty
    ? text.bypassDomainsNone
    : text.bypassDomainsCount(domains.length);

String splitTunnelMeta(AppText text, Set<String> excluded) => excluded.isEmpty
    ? text.splitTunnelingOff
    // Pluralised by the localisation: the rule differs between languages.
    : text.splitTunnelingCount(excluded.length);

/// Choosing the language. Each is named in its own words and script
/// -- so somebody in a language they cannot read can still find the way out.
class LanguageRow extends ConsumerWidget {
  const LanguageRow({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AppText text = AppText.of(context);
    final AppLanguage? chosen = ref.watch(localeControllerProvider);
    return NebulaRow(
      icon: Icons.translate,
      title: text.language,
      subtitle: chosen?.endonym ?? text.languageFollowsDevice,
      trailing: NebulaRowTrailing.chevron(context),
      onTap: () => chooseLanguage(context, ref),
    );
  }
}

/// The language dialog: the device's language, then each one.
Future<void> chooseLanguage(BuildContext context, WidgetRef ref) async {
  final AppText text = AppText.of(context);
  final AppLanguage? chosen = ref.read(localeControllerProvider);
  // Names, not null: "follow the device" must differ from dismissing the
  // dialog, which used to reset the language quietly.
  const String device = '';
  final String? picked = await showNebulaChoice<String>(
    context,
    title: text.language,
    selected: chosen?.name ?? device,
    options: <(String, String)>[
      (device, text.languageSystem),
      for (final AppLanguage language in AppLanguage.values)
        (language.name, language.endonym),
    ],
  );
  if (picked == null || !context.mounted) {
    return;
  }
  await ref
      .read(localeControllerProvider.notifier)
      .choose(
        picked == device
            ? null
            : AppLanguage.values.firstWhere(
                (AppLanguage l) => l.name == picked,
              ),
      );
}

/// The resolver list, edited as text.
///
/// A text field rather than a picker of named providers: the reason somebody
/// opens this is that the shipped resolver is not reachable from where they
/// are, and a fixed list cannot anticipate what is.
class DnsServersRow extends StatelessWidget {
  const DnsServersRow({
    super.key,
    required this.servers,
    required this.controller,
  });

  final List<String> servers;
  final AdvancedSettingsController controller;

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    return NebulaRow(
      icon: Icons.dns_outlined,
      title: text.dnsServers,
      subtitle: servers.isEmpty ? text.dnsDefault : servers.join(', '),
      trailing: NebulaRowTrailing.chevron(context),
      onTap: () => _edit(context),
    );
  }

  Future<void> _edit(BuildContext context) async {
    final AppText text = AppText.of(context);
    final TextEditingController field = TextEditingController(
      text: servers.join(', '),
    );
    String? error;
    await showDialog<void>(
      context: context,
      builder: (BuildContext context) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setState) {
          Future<void> save() async {
            // The Persian and Arabic keyboards' own comma too.
            final bool taken = await controller.setDnsServers(
              field.text.split(RegExp(r'[,;\s\u060C\u061B]+')),
            );
            if (!context.mounted) {
              return;
            }
            if (taken) {
              Navigator.of(context).pop();
            } else {
              setState(() => error = text.dnsInvalid);
            }
          }

          return NebulaDialog(
            title: text.dnsServers,
            body: text.dnsEditHelp,
            content: NebulaField(
              label: text.dnsServers,
              labelVisible: false,
              controller: field,
              autofocus: true,
              mono: true,
              autocorrect: false,
              hint: '1.1.1.1, 9.9.9.9',
              errorText: error,
              onSubmitted: (_) => save(),
            ),
            actions: <Widget>[
              NebulaButton.secondary(
                label: text.cancel,
                onPressed: () => Navigator.of(context).pop(),
              ),
              NebulaButton(label: text.save, onPressed: save),
            ],
          );
        },
      ),
    );
    // field is not disposed: the dialog still draws it while it closes.
  }
}

/// The local proxy's port, chosen by hand: apps are set up with this number.
/// Checked before it is kept: a port no app can use would only show up later
/// as a proxy that never starts.
class LocalProxyPortRow extends ConsumerWidget {
  const LocalProxyPortRow({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final int port = ref
        .watch(advancedSettingsControllerProvider)
        .localProxyPort;
    return NebulaRow(
      icon: Icons.numbers,
      title: AppText.of(context).localProxyPort,
      trailing: NebulaRowTrailing.value(context, '127.0.0.1:$port'),
      onTap: () => _edit(context, ref, port),
    );
  }

  Future<void> _edit(BuildContext context, WidgetRef ref, int current) async {
    final TextEditingController field = TextEditingController(text: '$current');
    String? error;
    await showDialog<void>(
      context: context,
      builder: (BuildContext context) {
        final AppText text = AppText.of(context);
        return StatefulBuilder(
          builder: (BuildContext context, StateSetter setState) {
            Future<void> save() async {
              final int? port = int.tryParse(field.text.trim());
              final bool taken =
                  port != null &&
                  await ref
                      .read(advancedSettingsControllerProvider.notifier)
                      .setLocalProxyPort(port);
              if (!context.mounted) {
                return;
              }
              if (taken) {
                Navigator.of(context).pop();
              } else {
                setState(() => error = text.localProxyPortInvalid);
              }
            }

            return NebulaDialog(
              title: text.localProxyPort,
              body: text.localProxyPortHelp,
              content: NebulaField(
                label: text.localProxyPort,
                labelVisible: false,
                controller: field,
                mono: true,
                keyboardType: TextInputType.number,
                errorText: error,
                onSubmitted: (_) => save(),
              ),
              actions: <Widget>[
                NebulaButton.secondary(
                  label: text.cancel,
                  onPressed: () => Navigator.of(context).pop(),
                ),
                NebulaButton(label: text.save, onPressed: save),
              ],
            );
          },
        );
      },
    );
    // field is not disposed: the dialog still draws it while it closes.
  }
}

/// The app's version, read from the build: a written-down one is wrong
/// within a release.
/// The installed version. A tap checks for a newer one now and offers it,
/// or says there is none.
class VersionRow extends ConsumerStatefulWidget {
  const VersionRow({super.key});

  @override
  ConsumerState<VersionRow> createState() => _VersionRowState();
}

class _VersionRowState extends ConsumerState<VersionRow> {
  bool _checking = false;

  Future<void> _check() async {
    setState(() => _checking = true);
    final AvailableUpdate? update = await checkForUpdateNow(ref);
    if (!mounted) {
      return;
    }
    setState(() => _checking = false);
    if (update == null) {
      showNebulaSnackbar(context, AppText.of(context).updateNoneFound);
      return;
    }
    await offerUpdate(context, ref, update);
  }

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    return NebulaRow(
      icon: Icons.info_outline,
      title: text.version,
      subtitle: _checking ? text.updateCheckingNow : text.updateTapToCheck,
      trailing: NebulaRowTrailing.value(context, kClientVersion),
      onTap: _checking ? null : _check,
    );
  }
}
