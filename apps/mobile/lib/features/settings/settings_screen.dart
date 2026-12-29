import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/format/dates.dart';
import '../../core/history/connection_history.dart';
import '../../core/network/dns_tunnel_resolvers.dart';
import '../../core/platform/app_lock.dart';
import '../../core/routing/local_sites_update.dart';
import '../../core/routing/route_paths.dart';
import '../../core/settings/advanced_settings_controller.dart';
import '../../core/settings/protection_controller.dart';
import '../../core/split_tunnel/split_tunnel_controller.dart';
import '../../core/storage/advanced_settings_store.dart';
import '../../core/storage/protection_preference_store.dart';
import '../../core/theme/appearance_controller.dart';
import '../../core/theme/color_tokens.dart';
import '../../core/theme/look.dart';
import '../../core/theme/theme_mode_controller.dart';
import '../../core/updates/update_check.dart';
import '../../core/warp/warp_settings.dart';
import '../../core/widgets/nebula/nebula_controls.dart';
import '../../core/widgets/nebula/nebula_data.dart';
import '../../core/widgets/nebula/nebula_feedback.dart';
import '../../core/widgets/nebula/nebula_page.dart';
import '../../core/widgets/nebula/nebula_rows.dart';
import '../../core/window/login_item.dart';
import '../../core/wireguard/native_tunnel_channel.dart';
import '../../core/xray/xray_config.dart' show decoySniPlatform;
import '../../l10n/app_localizations.dart';
import '../devices/devices_controller.dart';
import '../devices/devices_state.dart';
import '../history/history_controller.dart';
import 'appearance_screen.dart';
import 'legal_document_screen.dart';
import 'settings_sections.dart';

export 'settings_sections.dart' show androidKillSwitchProvider;

/// Settings: every setting on one page, in groups, its switch in the row.
/// Only lists and expert tools open a page of their own. The search shows
/// the rows themselves, so a setting can be changed from the results.
class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

/// A row and the words the search finds it by: its name, what is on the page
/// it opens, and names people know from other apps.
typedef _Item = (List<String> words, Widget row);

/// The list behind "Iranian sites skip the VPN": how old it is, and a tap to
/// look for a newer one.
class _LocalSitesRow extends ConsumerWidget {
  const _LocalSitesRow();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AppText text = AppText.of(context);
    final LocalSitesState list = ref.watch(localSitesProvider);
    final bool connected = ref.watch(
      devicesControllerProvider.select((DevicesState s) => s.tunnelEstablished),
    );
    final String date = formatLongDate(
      context,
      DateTime.parse(list.release.substring(0, 8)),
    );
    return NebulaRow(
      icon: Icons.format_list_bulleted,
      title: text.localSites,
      subtitle: switch (list.update) {
        LocalSitesUpdate.running => text.localSitesUpdating,
        LocalSitesUpdate.failed => text.localSitesFailed(date),
        LocalSitesUpdate.newest => text.localSitesNewest(date),
        LocalSitesUpdate.idle =>
          connected ? text.localSitesMeta(date) : text.localSitesOffline(date),
      },
      trailing: connected ? const Icon(Icons.refresh, size: 20) : null,
      onTap: connected && list.update != LocalSitesUpdate.running
          ? () => unawaited(ref.read(localSitesProvider.notifier).update())
          : null,
    );
  }
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  final TextEditingController _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    final ProtectionPreferences protection = ref.watch(
      protectionControllerProvider,
    );
    final ProtectionController protect = ref.read(
      protectionControllerProvider.notifier,
    );
    final AdvancedSettings advanced = ref.watch(
      advancedSettingsControllerProvider,
    );
    final AdvancedSettingsController advance = ref.read(
      advancedSettingsControllerProvider.notifier,
    );
    final bool android = defaultTargetPlatform == TargetPlatform.android;
    final bool proxy = advanced.connectionMode == ConnectionMode.localProxy;
    final AppearanceChoice appearance = ref.watch(appearanceProvider);

    _Item toggle(
      IconData icon,
      String title,
      String? subtitle, {
      required bool value,
      required ValueChanged<bool> onChanged,
      List<String> also = const <String>[],
    }) => (
      <String>[title, ...also],
      NebulaSwitchRow(
        icon: icon,
        title: title,
        subtitle: subtitle,
        value: value,
        onChanged: onChanged,
      ),
    );
    _Item page(
      IconData icon,
      String title,
      String? subtitle,
      VoidCallback open, {
      List<String> also = const <String>[],
    }) => (
      <String>[title, ...also],
      NebulaRow(
        icon: icon,
        title: title,
        subtitle: subtitle,
        trailing: NebulaRowTrailing.chevron(context),
        onTap: open,
      ),
    );
    VoidCallback to(String path) =>
        () => context.push(path);

    final List<(String, List<_Item>)> groups = <(String, List<_Item>)>[
      (
        text.sectionConnection,
        <_Item>[
          toggle(
            Icons.power_settings_new,
            text.connectOnLaunch,
            text.connectOnLaunchMeta,
            value: protection.connectOnLaunch,
            onChanged: (bool on) => protect.setConnectOnLaunch(enabled: on),
          ),
          if (android)
            toggle(
              Icons.restart_alt,
              text.reconnectAfterRestart,
              text.reconnectAfterRestartMeta,
              value: protection.reconnectAfterRestart,
              onChanged: (bool on) =>
                  protect.setReconnectAfterRestart(enabled: on),
            )
          else
            toggle(
              Icons.login,
              text.startAtLogin,
              text.startAtLoginMeta,
              value: ref.watch(loginItemEnabledProvider).value ?? false,
              onChanged: (bool on) async {
                await ref.read(loginItemProvider).set(enabled: on);
                if (context.mounted) {
                  ref.invalidate(loginItemEnabledProvider);
                }
              },
            ),
          if (android)
            toggle(
              Icons.smart_toy_outlined,
              text.otherApps,
              text.otherAppsMeta,
              also: const <String>['automation'],
              value: protection.otherApps,
              onChanged: (bool on) async {
                // Asked first: the choice opens the VPN to every app.
                if (on &&
                    !await showNebulaConfirm(
                      context,
                      title: text.otherApps,
                      body:
                          '${text.otherAppsAsk}\n\n'
                          'org.nebulavpn.action.CONNECT\n'
                          'org.nebulavpn.action.DISCONNECT',
                      action: text.otherAppsAllow,
                      cancel: text.cancel,
                      destructive: true,
                    )) {
                  return;
                }
                await protect.setOtherApps(enabled: on);
              },
            ),
          if (android)
            (
              <String>[text.killSwitch, 'kill switch', 'always-on'],
              AndroidKillSwitchRow(onTap: () => openKillSwitch(context)),
            )
          else
            // Windows and Linux: the app's own, through the elevated helper.
            // Takes effect from the next connection.
            toggle(
              Icons.shield_outlined,
              text.killSwitch,
              text.killSwitchDesktopMeta,
              also: const <String>['kill switch'],
              value: protection.blockWhenVpnDrops,
              onChanged: (bool on) {
                unawaited(protect.setBlockWhenVpnDrops(enabled: on));
                if (!on) {
                  // Off also means a block it is holding now.
                  unawaited(
                    ref
                        .read(devicesControllerProvider.notifier)
                        .unblockInternet(),
                  );
                }
              },
            ),
          toggle(
            Icons.support_outlined,
            text.extraHelp,
            text.extraHelpMeta,
            value: advanced.extraHelp,
            onChanged: (bool on) => advance.setExtraHelp(enabled: on),
          ),
          toggle(
            Icons.looks_6_outlined,
            text.preferIpv6,
            text.preferIpv6Meta,
            value: advanced.preferIpv6,
            onChanged: (bool on) => advance.setPreferIpv6(enabled: on),
          ),
        ],
      ),
      (
        text.routingWhatGoesThrough,
        <_Item>[
          toggle(
            Icons.block,
            text.blockAds,
            text.blockAdsMeta,
            value: advanced.blockAds,
            onChanged: (bool on) => advance.setBlockAds(enabled: on),
          ),
          toggle(
            Icons.home_outlined,
            text.iranDirect,
            text.iranDirectMeta,
            value: advanced.iranDirect,
            onChanged: (bool on) => advance.setIranDirect(enabled: on),
          ),
          if (advanced.iranDirect)
            (<String>[text.localSites], const _LocalSitesRow()),
          toggle(
            Icons.lan_outlined,
            text.allowLocalNetwork,
            text.allowLocalNetworkMeta,
            also: const <String>['LAN'],
            value: protection.bypassLocalNetwork,
            onChanged: (bool on) => protect.setBypassLocalNetwork(enabled: on),
          ),
          toggle(
            Icons.filter_alt_outlined,
            text.routingSanctionsOnly,
            text.routingSanctionsOnlyMeta,
            also: const <String>['routing'],
            value: advanced.routingMode == RoutingMode.sanctionedOnly,
            onChanged: (bool on) => advance.setRoutingMode(
              on ? RoutingMode.sanctionedOnly : RoutingMode.everything,
            ),
          ),
          page(
            Icons.apps,
            text.splitTunneling,
            splitTunnelMeta(text, ref.watch(splitTunnelControllerProvider)),
            to(RoutePaths.homeSplitTunnel),
            also: const <String>['split tunneling', 'per-app'],
          ),
          page(
            Icons.alt_route,
            text.bypassDomains,
            bypassDomainsMeta(text, advanced.bypassDomains),
            to(RoutePaths.homeBypassDomains),
            also: <String>[
              'routing',
              text.ruleBlock,
              text.ruleDirect,
              text.blockTorrents,
              text.blockQuic,
            ],
          ),
        ],
      ),
      (
        text.sectionApp,
        <_Item>[
          // Found by its icon by someone who cannot read the language.
          (<String>[text.language, 'language'], const LanguageRow()),
          page(
            Icons.palette_outlined,
            text.sectionAppearance,
            <String>[
              lookName(text, appearance.look),
              switch (ref.watch(themeModeProvider)) {
                ThemeMode.light => text.themeLight,
                ThemeMode.dark => text.themeDark,
                ThemeMode.system => text.themeSystem,
              },
              accentName(text, appearance.accent),
            ].join(' · '),
            to(RoutePaths.homeAppearance),
            also: <String>[text.themeModeLabel, text.accentLabel],
          ),
          if (android)
            toggle(
              Icons.speed,
              text.notificationSpeed,
              text.notificationSpeedMeta,
              value: protection.notificationSpeed,
              onChanged: (bool on) => protect.setNotificationSpeed(enabled: on),
            ),
          if (android)
            toggle(
              Icons.lock_outline,
              text.appLock,
              text.appLockMeta,
              also: const <String>['PIN', 'fingerprint', 'privacy'],
              value: protection.appLock,
              onChanged: (bool on) async {
                // Both ways: whoever holds an open app should not be able to
                // take its lock off either.
                final OwnerCheck owner = await ref.read(ownerCheckProvider)(
                  text.appLock,
                );
                if (owner == OwnerCheck.none && on) {
                  if (context.mounted) {
                    showNebulaSnackbar(context, text.appLockNoScreenLock);
                  }
                } else if (owner != OwnerCheck.no) {
                  await protect.setAppLock(enabled: on);
                }
              },
            ),
          if (android)
            toggle(
              Icons.visibility_off_outlined,
              text.hideFromScreenshots,
              text.hideFromScreenshotsMeta,
              also: const <String>['screenshot', 'privacy'],
              value: protection.hideFromScreenshots,
              onChanged: (bool on) =>
                  protect.setHideFromScreenshots(enabled: on),
            ),
          page(
            Icons.settings_backup_restore,
            text.backupTitle,
            text.backupMeta,
            to(RoutePaths.homeBackup),
            also: <String>[text.backupRestore],
          ),
        ],
      ),
      (
        text.sectionHelp,
        <_Item>[
          page(
            Icons.monitor_heart_outlined,
            text.sectionDiagnostics,
            text.diagnosticsMeta,
            to(RoutePaths.homeDiagnostics),
            also: <String>[
              text.siteTest,
              text.leakTest,
              text.speedTest,
              text.packetLoss,
            ],
          ),
          page(
            Icons.history,
            text.history,
            ref.watch(
                  historyProvider.select((ConnectionHistory? h) => h != null),
                )
                ? text.on
                : text.off,
            to(RoutePaths.homeHistory),
            also: <String>[text.historyDataUsed],
          ),
          page(
            Icons.receipt_long_outlined,
            text.connectionLog,
            text.connectionLogMeta,
            to(RoutePaths.homeConnectionLog),
          ),
        ],
      ),
      (
        text.sectionAdvanced,
        <_Item>[
          if (warpSupported)
            page(
              Icons.cloud_outlined,
              text.warpTitle,
              switch (advanced.warp) {
                WarpSettings(throughWarp: true) => text.warpThroughOn,
                WarpSettings(leaveOutsideIran: true) => text.warpOutsideIranOn,
                _ => text.warpRowMeta,
              },
              to(RoutePaths.homeWarp),
              also: const <String>['MASQUE', 'Psiphon'],
            ),
          if (decoySniPlatform)
            page(
              Icons.masks_outlined,
              text.decoySni,
              advanced.decoySni.enabled ? advanced.decoySni.site : text.off,
              to(RoutePaths.homeDecoySni),
            ),
          (
            <String>[text.dnsServers, 'DNS'],
            DnsServersRow(servers: advanced.dnsServers, controller: advance),
          ),
          page(
            Icons.travel_explore,
            text.cleanIp,
            advanced.cleanIp ?? text.cleanIpAutomatic,
            to(RoutePaths.homeCleanIp),
            also: const <String>['CDN'],
          ),
          if (dnsTunnelSupported)
            (
              <String>[text.dnsTunnelResolvers, 'DNS'],
              ListenableBuilder(
                listenable: ref.watch(dnsTunnelResolversProvider),
                builder: (BuildContext context, _) {
                  final DnsTunnelResolvers resolvers = ref.read(
                    dnsTunnelResolversProvider,
                  );
                  final String? network = resolvers.network;
                  return NebulaRow(
                    icon: Icons.dns_outlined,
                    title: text.dnsTunnelResolvers,
                    subtitle: text.dnsTunnelResolversSetMeta(
                      resolvers.active ?? text.dnsTunnelResolversBuiltIn,
                      network == null ? 0 : resolvers.workingOn(network).length,
                    ),
                    trailing: NebulaRowTrailing.chevron(context),
                    onTap: to(RoutePaths.homeDnsTunnelResolvers),
                  );
                },
              ),
            ),
          page(
            Icons.tune,
            text.tunnelOptions,
            advanced.isDefault
                ? text.tunnelOptionsDefault
                : text.tunnelOptionsCustomised,
            to(RoutePaths.homeAdvanced),
            also: <String>[
              text.multiplexing,
              text.splitTlsHandshake,
              text.readHostnames,
              text.testsAtOnce,
              'mux',
              'fragment',
              'sniffing',
            ],
          ),
          toggle(
            Icons.cable,
            text.localProxyMode,
            text.localProxyModeMeta,
            also: const <String>['SOCKS5', 'proxy'],
            value: proxy,
            onChanged: (bool on) => advance.setConnectionMode(
              on ? ConnectionMode.localProxy : ConnectionMode.vpn,
            ),
          ),
          if (proxy) (<String>[text.localProxyPort], const LocalProxyPortRow()),
        ],
      ),
      (
        text.sectionAbout,
        <_Item>[
          toggle(
            Icons.system_update_outlined,
            text.checkForUpdates,
            null,
            value: ref.watch(updateChecksProvider),
            onChanged: (bool on) =>
                ref.read(updateChecksProvider.notifier).setEnabled(enabled: on),
          ),
          (<String>[text.version], const VersionRow()),
          if (android)
            page(
              Icons.share_outlined,
              text.shareApp,
              text.shareAppMeta,
              () async {
                try {
                  await const NativeTunnelChannel().shareApp(text.shareApp);
                } on PlatformException {
                  if (context.mounted) {
                    showNebulaSnackbar(context, text.shareAppFailed);
                  }
                }
              },
            ),
          page(
            Icons.description_outlined,
            text.legalDocuments,
            null,
            () => _openAbout(context),
            also: <String>[
              text.privacyPolicy,
              text.termsOfUse,
              text.openSourceLicenses,
            ],
          ),
        ],
      ),
    ];

    final String q = _query.trim().toLowerCase();
    final List<Widget> found = <Widget>[
      if (q.isNotEmpty)
        for (final (String group, List<_Item> items) in groups)
          for (final (List<String> words, Widget row) in items)
            if (<String>[
              group,
              ...words,
            ].any((String w) => w.toLowerCase().contains(q)))
              row,
    ];

    return NebulaPage(
      title: text.settingsTitle,
      children: <Widget>[
        const SizedBox(height: 16),
        NebulaField(
          label: text.searchSettings,
          // The field's icon and hint say what it is; the mock-up has no
          // label over it.
          labelVisible: false,
          hint: text.searchSettings,
          controller: _search,
          prefixIcon: Icons.search,
          autocorrect: false,
          textInputAction: TextInputAction.search,
          onChanged: (String value) => setState(() => _query = value),
        ),
        if (q.isNotEmpty) ...<Widget>[
          NebulaSectionLabel(text.settingsResults),
          if (found.isEmpty)
            NebulaEmptyState(
              icon: Icons.search_off,
              title: text.noSettingsMatch(_query.trim()),
            )
          else
            NebulaRowGroup(children: found),
        ] else
          for (final (String group, List<_Item> items) in groups) ...<Widget>[
            NebulaSectionLabel(group),
            NebulaRowGroup(
              children: <Widget>[for (final _Item item in items) item.$2],
            ),
            // Where the kill switch is not used, said here rather than left
            // to be found out. Windows only: on Linux it stays on over WARP,
            // Aether's traffic being marked.
            if (group == text.sectionConnection &&
                defaultTargetPlatform == TargetPlatform.windows &&
                protection.blockWhenVpnDrops) ...<Widget>[
              const SizedBox(height: 12),
              NebulaNotice(
                text: text.killSwitchWarpLimit,
                kind: NebulaNoticeKind.info,
              ),
            ],
          ],
        const SizedBox(height: 8),
      ],
    );
  }

  /// Privacy, terms and licenses as one choice, instead of three rows.
  static Future<void> _openAbout(BuildContext context) async {
    final AppText text = AppText.of(context);
    final int? choice = await showModalBottomSheet<int>(
      context: context,
      backgroundColor: context.palette.dialog,
      builder: (BuildContext context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            for (final (int i, IconData icon, String title)
                in <(int, IconData, String)>[
                  (0, Icons.privacy_tip_outlined, text.privacyPolicy),
                  (1, Icons.description_outlined, text.termsOfUse),
                  (2, Icons.gavel_outlined, text.openSourceLicenses),
                ])
              ListTile(
                leading: Icon(icon),
                title: Text(title),
                onTap: () => Navigator.of(context).pop(i),
              ),
          ],
        ),
      ),
    );
    if (!context.mounted || choice == null) {
      return;
    }
    switch (choice) {
      case 0:
        _openLegal(context, text.privacyPolicy, true);
      case 1:
        _openLegal(context, text.termsOfUse, false);
      default:
        _openLicenses(context);
    }
  }

  static void _openLicenses(BuildContext context) => showLicensePage(
    context: context,
    applicationName: 'Nebula VPN',
    applicationLegalese: 'GPL-3.0-or-later',
  );

  static void _openLegal(BuildContext context, String title, bool privacy) =>
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (BuildContext context) => LegalDocumentScreen(
            title: title,
            asset: privacy
                ? LegalDocumentScreen.privacyAsset
                : LegalDocumentScreen.termsAsset,
          ),
        ),
      );
}
