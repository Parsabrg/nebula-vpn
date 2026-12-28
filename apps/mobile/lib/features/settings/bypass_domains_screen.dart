import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/settings/advanced_settings_controller.dart';
import '../../core/settings/protection_controller.dart';
import '../../core/storage/advanced_settings_store.dart';
import '../../core/theme/color_tokens.dart';
import '../../core/widgets/nebula/nebula_controls.dart';
import '../../core/widgets/nebula/nebula_data.dart';
import '../../core/widgets/nebula/nebula_page.dart';
import '../../core/widgets/nebula/nebula_rows.dart';
import '../../l10n/app_localizations.dart';

/// The person's own routing rules: a website with its subdomains, an address
/// or range, or a port, and whether it skips the VPN, uses it or is blocked.
/// The first that matches wins. For Xray-routed protocols.
class BypassDomainsScreen extends ConsumerStatefulWidget {
  const BypassDomainsScreen({super.key});

  @override
  ConsumerState<BypassDomainsScreen> createState() =>
      _BypassDomainsScreenState();
}

class _BypassDomainsScreenState extends ConsumerState<BypassDomainsScreen> {
  final TextEditingController _field = TextEditingController();
  bool _invalid = false;
  RuleAction _action = RuleAction.direct;

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  Future<void> _add() async {
    // Those have switches, and only block: a torrent that skips the VPN shows
    // the person's own address to everyone it shares with.
    final bool taken =
        !TrafficRule.readyMade.contains(_field.text) &&
        await ref
            .read(advancedSettingsControllerProvider.notifier)
            .addBypassDomain(_field.text, action: _action);
    if (!mounted) {
      return;
    }
    setState(() => _invalid = !taken);
    if (taken) {
      _field.clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    final NebulaPalette palette = context.palette;
    final AppText text = AppText.of(context);
    final List<TrafficRule> all = TrafficRule.listOf(
      ref.watch(advancedSettingsControllerProvider),
    );
    final List<TrafficRule> rules = <TrafficRule>[
      for (final TrafficRule r in all)
        if (!r.isReadyMade) r,
    ];
    final AdvancedSettingsController controller = ref.read(
      advancedSettingsControllerProvider.notifier,
    );
    String label(RuleAction action) => switch (action) {
      RuleAction.direct => text.ruleDirect,
      RuleAction.vpn => text.ruleVpn,
      RuleAction.block => text.ruleBlock,
    };

    Widget readyMade(IconData icon, String title, String meta, String target) {
      final String entry = TrafficRule(RuleAction.block, target).entry;
      return NebulaSwitchRow(
        icon: icon,
        title: title,
        subtitle: meta,
        value: all.any((TrafficRule r) => r.entry == entry),
        onChanged: (bool on) => on
            ? controller.addBypassDomain(target, action: RuleAction.block)
            : controller.removeBypassDomain(entry),
      );
    }

    return NebulaPage(
      title: text.bypassDomains,
      children: <Widget>[
        const SizedBox(height: 8),
        Text(
          text.bypassDomainsIntro,
          style: TextStyle(
            fontSize: 14,
            height: 20 / 14,
            color: palette.textMuted,
          ),
        ),
        const SizedBox(height: 16),
        NebulaSegmented<RuleAction>(
          semanticsLabel: text.bypassDomains,
          segments: <(RuleAction, String, IconData?)>[
            for (final RuleAction a in RuleAction.values) (a, label(a), null),
          ],
          selected: _action,
          onChanged: (RuleAction a) => setState(() => _action = a),
        ),
        const SizedBox(height: 12),
        NebulaField(
          label: text.bypassDomainsField,
          controller: _field,
          hint: 'example.com',
          keyboardType: TextInputType.url,
          autocorrect: false,
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => _add(),
          errorText: _invalid ? text.bypassDomainsInvalid : null,
          addLabel: text.bypassDomainsAdd,
          onAdd: _add,
        ),
        if (rules.isNotEmpty) ...<Widget>[
          const SizedBox(height: 16),
          NebulaRowGroup(
            children: <Widget>[
              for (final (int i, TrafficRule rule) in rules.indexed)
                NebulaRow(
                  title: rule.ports == null
                      ? rule.target
                      : text.rulePort(rule.ports!),
                  subtitle: label(rule.action),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      if (i > 0)
                        IconButton(
                          tooltip: text.ruleMoveUp,
                          constraints: const BoxConstraints(
                            minWidth: 44,
                            minHeight: 44,
                          ),
                          icon: Icon(
                            Icons.arrow_upward,
                            size: 20,
                            color: palette.textMuted,
                          ),
                          onPressed: () => controller.moveRuleUp(rule.entry),
                        ),
                      IconButton(
                        tooltip: text.bypassDomainsRemove,
                        constraints: const BoxConstraints(
                          minWidth: 44,
                          minHeight: 44,
                        ),
                        icon: Icon(
                          Icons.close,
                          size: 20,
                          color: palette.textMuted,
                        ),
                        onPressed: () =>
                            controller.removeBypassDomain(rule.entry),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ],
        const SizedBox(height: 8),
        NebulaSectionLabel(text.readyRules),
        NebulaRowGroup(
          children: <Widget>[
            readyMade(
              Icons.swap_vert,
              text.blockTorrents,
              text.blockTorrentsMeta,
              TrafficRule.torrents,
            ),
            readyMade(
              Icons.bolt_outlined,
              text.blockQuic,
              text.blockQuicMeta,
              TrafficRule.quic,
            ),
          ],
        ),
        const SizedBox(height: 16),
        Text(
          text.bypassDomainsNote,
          style: TextStyle(
            fontSize: 13,
            height: 18 / 13,
            color: palette.textMuted,
          ),
        ),
        if (defaultTargetPlatform == TargetPlatform.windows &&
            rules.any((TrafficRule r) => r.action == RuleAction.direct) &&
            ref
                .watch(protectionControllerProvider)
                .blockWhenVpnDrops) ...<Widget>[
          const SizedBox(height: 12),
          NebulaNotice(
            text: text.bypassDomainsKillSwitchWindows,
            kind: NebulaNoticeKind.warning,
          ),
        ],
      ],
    );
  }
}
