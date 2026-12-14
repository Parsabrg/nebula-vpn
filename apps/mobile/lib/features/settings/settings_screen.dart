import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/network/dns_tunnel_resolvers.dart';
import '../../core/routing/route_paths.dart';
import '../../core/servers/server_place.dart';
import '../../core/settings/advanced_settings_controller.dart';
import '../../core/settings/protection_controller.dart';
import '../../core/storage/advanced_settings_store.dart';
import '../../core/storage/protection_preference_store.dart';
import '../../core/theme/appearance_controller.dart';
import '../../core/theme/color_tokens.dart';
import '../../core/theme/new_layout.dart';
import '../../core/theme/theme_mode_controller.dart';
import '../../core/updates/update_check.dart';
import '../../core/warp/warp_settings.dart';
import '../../core/widgets/country_flag.dart';
import '../../core/widgets/nebula/nebula_data.dart';
import '../../core/widgets/nebula/nebula_page.dart';
import '../../core/widgets/nebula/nebula_rows.dart';
import '../../core/widgets/nebula/nebula_surface.dart';
import '../../l10n/app_localizations.dart';
import 'appearance_screen.dart';
import 'legal_document_screen.dart';
import 'settings_sections.dart';

export 'settings_sections.dart' show androidKillSwitchProvider;

/// The Settings hub (DESIGN_SPEC §4): search at the top, then Appearance,
/// Connection (Startup, Protection, Routing), Diagnostics, Advanced and
/// About; each group opens its own screen.
class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

/// A setting search can find: its name, where it lives, and how to go there.
class _Entry {
  const _Entry(this.title, this.where, this.open);

  final String title;
  final String where;
  final VoidCallback open;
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
    final ThemeMode mode = ref.watch(themeModeProvider);
    final ProtectionPreferences protection = ref.watch(
      protectionControllerProvider,
    );
    final AdvancedSettings advanced = ref.watch(
      advancedSettingsControllerProvider,
    );
    final bool android = defaultTargetPlatform == TargetPlatform.android;
    final ({bool alwaysOn, bool lockdown})? killSwitch = android
        ? ref.watch(androidKillSwitchProvider).value
        : null;

    void go(String path) => context.push(path);
    final List<_Entry> entries = <_Entry>[
      _Entry(
        text.sectionAppearance,
        text.sectionAppearance,
        () => go(RoutePaths.homeAppearance),
      ),
      _Entry(
        text.language,
        text.sectionAppearance,
        () => chooseLanguage(context, ref),
      ),
      for (final String title in <String>[
        text.connectOnLaunch,
        if (android) text.reconnectAfterRestart else text.startAtLogin,
        text.notificationSpeed,
      ])
        _Entry(title, text.sectionStartup, () => go(RoutePaths.homeStartup)),
      for (final String title in <String>[
        text.killSwitch,
        text.allowLocalNetwork,
      ])
        _Entry(
          title,
          text.sectionProtection,
          () => go(RoutePaths.homeProtection),
        ),
      for (final String title in <String>[
        text.routingEverything,
        text.routingSanctionsOnly,
        text.iranDirect,
        text.blockAds,
      ])
        _Entry(title, text.sectionRouting, () => go(RoutePaths.homeRouting)),
      _Entry(
        text.splitTunneling,
        text.sectionRouting,
        () => go(RoutePaths.homeSplitTunnel),
      ),
      _Entry(
        text.bypassDomains,
        text.sectionRouting,
        () => go(RoutePaths.homeBypassDomains),
      ),
      _Entry(
        text.sectionDiagnostics,
        text.sectionDiagnostics,
        () => go(RoutePaths.homeDiagnostics),
      ),
      _Entry(
        text.connectionLog,
        text.sectionDiagnostics,
        () => go(RoutePaths.homeConnectionLog),
      ),
      if (warpSupported)
        _Entry(
          text.warpTitle,
          text.sectionAdvanced,
          () => go(RoutePaths.homeWarp),
        ),
      _Entry(
        text.tunnelOptions,
        text.sectionAdvanced,
        () => go(RoutePaths.homeAdvanced),
      ),
      _Entry(
        text.cleanIp,
        text.sectionAdvanced,
        () => go(RoutePaths.homeCleanIp),
      ),
      if (dnsTunnelSupported)
        _Entry(
          text.dnsTunnelResolvers,
          text.sectionAdvanced,
          () => go(RoutePaths.homeDnsTunnelResolvers),
        ),
      _Entry(
        text.localProxyMode,
        text.sectionAdvanced,
        () => go(RoutePaths.homeAdvancedGroup),
      ),
      _Entry(
        text.openSourceLicenses,
        text.sectionAbout,
        () => _openLicenses(context),
      ),
      _Entry(
        text.privacyPolicy,
        text.sectionAbout,
        () => _openLegal(context, text.privacyPolicy, true),
      ),
      _Entry(
        text.termsOfUse,
        text.sectionAbout,
        () => _openLegal(context, text.termsOfUse, false),
      ),
    ];

    final String q = _query.trim().toLowerCase();
    final List<_Entry> matches = q.isEmpty
        ? const <_Entry>[]
        : entries
              .where(
                (_Entry e) =>
                    e.title.toLowerCase().contains(q) ||
                    e.where.toLowerCase().contains(q),
              )
              .toList();

    return NebulaPage(
      title: text.settingsTitle,
      children: <Widget>[
        const SizedBox(height: 16),
        NebulaField(
          label: text.searchSettings,
          // The field's icon and hint say what it is; the mock-up has no
          // label over it.
          labelVisible: !kNewLayout,
          hint: kNewLayout ? text.searchSettings : text.searchHint,
          controller: _search,
          prefixIcon: Icons.search,
          autocorrect: false,
          textInputAction: TextInputAction.search,
          onChanged: (String value) => setState(() => _query = value),
        ),
        if (q.isNotEmpty) ...<Widget>[
          NebulaSectionLabel(text.settingsResults),
          if (matches.isEmpty)
            NebulaEmptyState(
              icon: Icons.search_off,
              title: text.noSettingsMatch(_query.trim()),
            )
          else
            NebulaRowGroup(
              children: <Widget>[
                for (final _Entry e in matches)
                  NebulaRow(
                    title: e.title,
                    subtitle: e.where,
                    trailing: NebulaRowTrailing.chevron(context),
                    onTap: e.open,
                  ),
              ],
            ),
        ] else if (kNewLayout) ...<Widget>[
          const SizedBox(height: 12),
          // The four settings people change most, each with its value.
          _TileGrid(
            children: <Widget>[
              _Tile(
                icon: Icons.palette_outlined,
                title: text.sectionAppearance,
                value: lookName(text, ref.watch(appearanceProvider).look),
                note:
                    '${switch (mode) {
                      ThemeMode.light => text.themeLight,
                      ThemeMode.dark => text.themeDark,
                      ThemeMode.system => text.themeSystem,
                    }} · ${accentName(text, ref.watch(appearanceProvider).accent).toLowerCase()}',
                onTap: () => go(RoutePaths.homeAppearance),
              ),
              _Tile(
                icon: Icons.alt_route,
                title: text.sectionRouting,
                value: advanced.routingMode == RoutingMode.sanctionedOnly
                    ? text.routingSanctionsOnly
                    : text.routingEverything,
                note: advanced.blockAds ? text.traitAdBlock : null,
                onTap: () => go(RoutePaths.homeRouting),
              ),
              _Tile(
                icon: Icons.shield_outlined,
                title: text.sectionProtection,
                value: text.killSwitch,
                note: android
                    ? androidKillSwitchMeta(text, killSwitch)
                    : (protection.blockWhenVpnDrops ? text.on : text.off),
                warn: android
                    ? killSwitch?.lockdown != true
                    : !protection.blockWhenVpnDrops,
                onTap: () => go(RoutePaths.homeProtection),
              ),
              if (warpSupported)
                _Tile(
                  icon: Icons.cloud_outlined,
                  title: text.warpTitle,
                  // The exit country, with its flag, as chosen on its page.
                  value: advanced.warp.psiphonRegion == null
                      ? text.warpAutomatic
                      : countryName(
                              advanced.warp.psiphonRegion!,
                              Localizations.localeOf(context).languageCode,
                            ) ??
                            advanced.warp.psiphonRegion!,
                  flag: advanced.warp.psiphonRegion,
                  onTap: () => go(RoutePaths.homeWarp),
                )
              else
                _Tile(
                  icon: Icons.power_settings_new,
                  title: text.sectionStartup,
                  value: protection.connectOnLaunch
                      ? text.connectOnLaunch
                      : text.off,
                  onTap: () => go(RoutePaths.homeStartup),
                ),
            ],
          ),
          const SizedBox(height: 12),
          NebulaRowGroup(
            children: <Widget>[
              NebulaRow(
                icon: Icons.monitor_heart_outlined,
                title: text.sectionDiagnostics,
                subtitle: text.diagnosticsMeta,
                trailing: NebulaRowTrailing.chevron(context),
                onTap: () => go(RoutePaths.homeDiagnostics),
              ),
              NebulaRow(
                icon: Icons.receipt_long_outlined,
                title: text.connectionLog,
                subtitle: text.connectionLogMeta,
                trailing: NebulaRowTrailing.chevron(context),
                onTap: () => go(RoutePaths.homeConnectionLog),
              ),
              // On the first page: someone who landed in a language they
              // cannot read looks for the way out here, not under "More".
              const LanguageRow(),
              // Startup, the tunnel's advanced options and About: one level
              // deeper, as on the mock-up.
              NebulaRow(
                icon: Icons.tune,
                title: text.settingsMore,
                subtitle: text.settingsMoreMeta,
                trailing: NebulaRowTrailing.chevron(context),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (BuildContext context) =>
                        _MorePage(onAbout: () => _openAbout(context)),
                  ),
                ),
              ),
            ],
          ),
        ] else ...<Widget>[
          NebulaSectionLabel(text.sectionAppearance),
          NebulaRowGroup(
            children: <Widget>[
              NebulaRow(
                icon: Icons.palette_outlined,
                title: text.sectionAppearance,
                subtitle:
                    '${lookName(text, ref.watch(appearanceProvider).look)} · '
                    '${switch (mode) {
                      ThemeMode.light => text.themeLight,
                      ThemeMode.dark => text.themeDark,
                      ThemeMode.system => text.themeSystem,
                    }}',
                trailing: NebulaRowTrailing.chevron(context),
                onTap: () => go(RoutePaths.homeAppearance),
              ),
              const LanguageRow(),
            ],
          ),
          NebulaSectionLabel(text.sectionConnection),
          NebulaRowGroup(
            children: <Widget>[
              NebulaRow(
                icon: Icons.power_settings_new,
                title: text.sectionStartup,
                subtitle: protection.connectOnLaunch
                    ? text.connectOnLaunch
                    : text.off,
                trailing: NebulaRowTrailing.chevron(context),
                onTap: () => go(RoutePaths.homeStartup),
              ),
              NebulaRow(
                icon: Icons.shield_outlined,
                title: text.sectionProtection,
                subtitle: android
                    ? '${text.killSwitch}: '
                          '${androidKillSwitchMeta(text, killSwitch)}'
                    : '${text.killSwitch}: '
                          '${protection.blockWhenVpnDrops ? text.on : text.off}',
                // Amber until the kill switch really blocks.
                tone: android
                    ? (killSwitch?.lockdown == true
                          ? NebulaTone.normal
                          : NebulaTone.warn)
                    : (protection.blockWhenVpnDrops
                          ? NebulaTone.normal
                          : NebulaTone.warn),
                trailing: NebulaRowTrailing.chevron(context),
                onTap: () => go(RoutePaths.homeProtection),
              ),
              NebulaRow(
                icon: Icons.alt_route,
                title: text.sectionRouting,
                subtitle: <String>[
                  advanced.routingMode == RoutingMode.sanctionedOnly
                      ? text.routingSanctionsOnly
                      : text.routingEverything,
                  if (advanced.blockAds) text.traitAdBlock,
                ].join(' · '),
                trailing: NebulaRowTrailing.chevron(context),
                onTap: () => go(RoutePaths.homeRouting),
              ),
            ],
          ),
          NebulaSectionLabel(text.sectionDiagnostics),
          NebulaRowGroup(
            children: <Widget>[
              NebulaRow(
                icon: Icons.monitor_heart_outlined,
                title: text.sectionDiagnostics,
                subtitle: text.diagnosticsMeta,
                trailing: NebulaRowTrailing.chevron(context),
                onTap: () => go(RoutePaths.homeDiagnostics),
              ),
              NebulaRow(
                icon: Icons.receipt_long_outlined,
                title: text.connectionLog,
                subtitle: text.connectionLogMeta,
                trailing: NebulaRowTrailing.chevron(context),
                onTap: () => go(RoutePaths.homeConnectionLog),
              ),
            ],
          ),
          NebulaSectionLabel(text.sectionAdvanced),
          NebulaRowGroup(
            children: <Widget>[
              NebulaRow(
                icon: Icons.tune,
                title: text.sectionAdvanced,
                subtitle: advanced.isDefault
                    ? text.tunnelOptionsDefault
                    : text.tunnelOptionsCustomised,
                trailing: NebulaRowTrailing.chevron(context),
                onTap: () => go(RoutePaths.homeAdvancedGroup),
              ),
            ],
          ),
          NebulaSectionLabel(text.sectionAbout),
          NebulaRowGroup(
            children: <Widget>[
              NebulaSwitchRow(
                icon: Icons.system_update_outlined,
                title: text.checkForUpdates,
                subtitle: text.checkForUpdatesMeta,
                value: ref.watch(updateChecksProvider),
                onChanged: (bool on) => ref
                    .read(updateChecksProvider.notifier)
                    .setEnabled(enabled: on),
              ),
              NebulaRow(
                icon: Icons.gavel_outlined,
                title: text.openSourceLicenses,
                subtitle: text.openSourceLicensesMeta,
                trailing: NebulaRowTrailing.chevron(context),
                onTap: () => _openLicenses(context),
              ),
              NebulaRow(
                icon: Icons.privacy_tip_outlined,
                title: text.privacyPolicy,
                subtitle: text.privacyPolicyMeta,
                trailing: NebulaRowTrailing.chevron(context),
                onTap: () => _openLegal(context, text.privacyPolicy, true),
              ),
              NebulaRow(
                icon: Icons.description_outlined,
                title: text.termsOfUse,
                subtitle: text.termsOfUseMeta,
                trailing: NebulaRowTrailing.chevron(context),
                onTap: () => _openLegal(context, text.termsOfUse, false),
              ),
              const VersionRow(),
            ],
          ),
        ],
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

/// Tiles two by two, each pair as tall as its taller tile: sized to the
/// words, so a long value wraps instead of being cut, and a short one
/// leaves no gap.
class _TileGrid extends StatelessWidget {
  const _TileGrid({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Column(
    children: <Widget>[
      for (int i = 0; i < children.length; i += 2) ...<Widget>[
        if (i > 0) const SizedBox(height: 10),
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Expanded(child: children[i]),
              const SizedBox(width: 10),
              Expanded(
                child: i + 1 < children.length
                    ? children[i + 1]
                    : const SizedBox(),
              ),
            ],
          ),
        ),
      ],
    ],
  );
}

/// One of the hub's four tiles: what it is, its current value, a note.
class _Tile extends StatelessWidget {
  const _Tile({
    required this.icon,
    required this.title,
    required this.value,
    required this.onTap,
    this.note,
    this.warn = false,
    this.flag,
  });

  final IconData icon;
  final String title;
  final String value;

  /// A country's flag after [value] (the WARP exit country).
  final String? flag;
  final String? note;
  final bool warn;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final NebulaPalette p = context.palette;
    return Semantics(
      button: true,
      label: <String>[title, value, ?note].join(', '),
      excludeSemantics: true,
      child: NebulaPanel(
        radius: p.radiusLg,
        child: InkWell(
          borderRadius: BorderRadius.circular(p.radiusLg),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Icon(icon, size: 16, color: p.blue),
                    const SizedBox(width: 7),
                    // Two lines rather than cut ("Cloudflare WA…").
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12.5, color: p.textMuted),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: <Widget>[
                    Flexible(
                      // Two lines before an ellipsis: "Sanctioned services
                      // only" does not fit one at half the width.
                      child: Text(
                        value,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          height: 1.15,
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          color: p.textMax,
                        ),
                      ),
                    ),
                    if (flag != null) ...<Widget>[
                      const SizedBox(width: 6),
                      CountryFlag(iso: flag, width: 20),
                    ],
                  ],
                ),
                if (note != null)
                  Text(
                    note!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: warn ? p.amberText : p.textMuted,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Settings > More: startup, language and the tunnel's advanced options,
/// then About.
class _MorePage extends ConsumerWidget {
  const _MorePage({required this.onAbout});

  final VoidCallback onAbout;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AppText text = AppText.of(context);
    final AdvancedSettings advanced = ref.watch(
      advancedSettingsControllerProvider,
    );
    final ProtectionPreferences protection = ref.watch(
      protectionControllerProvider,
    );
    return NebulaPage(
      title: text.settingsMore,
      children: <Widget>[
        const SizedBox(height: 12),
        NebulaRowGroup(
          children: <Widget>[
            NebulaRow(
              icon: Icons.power_settings_new,
              title: text.sectionStartup,
              subtitle: protection.connectOnLaunch
                  ? text.connectOnLaunch
                  : text.off,
              trailing: NebulaRowTrailing.chevron(context),
              onTap: () => context.push(RoutePaths.homeStartup),
            ),
            NebulaRow(
              icon: Icons.tune,
              title: text.sectionAdvanced,
              subtitle: advanced.isDefault
                  ? text.tunnelOptionsDefault
                  : text.tunnelOptionsCustomised,
              trailing: NebulaRowTrailing.chevron(context),
              onTap: () => context.push(RoutePaths.homeAdvancedGroup),
            ),
          ],
        ),
        NebulaSectionLabel(text.sectionAbout),
        NebulaRowGroup(
          children: <Widget>[
            NebulaSwitchRow(
              icon: Icons.system_update_outlined,
              title: text.checkForUpdates,
              value: ref.watch(updateChecksProvider),
              onChanged: (bool on) => ref
                  .read(updateChecksProvider.notifier)
                  .setEnabled(enabled: on),
            ),
            NebulaRow(
              icon: Icons.description_outlined,
              title: text.legalDocuments,
              trailing: NebulaRowTrailing.chevron(context),
              onTap: onAbout,
            ),
            const VersionRow(),
          ],
        ),
        const SizedBox(height: 8),
      ],
    );
  }
}
