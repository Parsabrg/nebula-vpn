import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/routing/rule_services.dart';
import '../../core/settings/advanced_settings_controller.dart';
import '../../core/settings/protection_controller.dart';
import '../../core/storage/advanced_settings_store.dart';
import '../../core/theme/color_tokens.dart';
import '../../core/widgets/nebula/nebula_controls.dart';
import '../../core/widgets/nebula/nebula_data.dart';
import '../../core/widgets/nebula/nebula_feedback.dart';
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

  /// A service takes the action chosen above, as a typed website does.
  Future<void> _addService() async {
    final AppText text = AppText.of(context);
    final String? id = await showNebulaChoice<String?>(
      context,
      title: text.ruleAddService,
      subtitle: _label(text, _action),
      selected: null,
      options: <(String?, String)>[
        for (final MapEntry<String, RuleService> s in ruleServices.entries)
          (s.key, s.value.name),
      ],
    );
    if (id != null && mounted) {
      await ref
          .read(advancedSettingsControllerProvider.notifier)
          .addBypassDomain('${TrafficRule.servicePrefix}$id', action: _action);
    }
  }

  static String _label(AppText text, RuleAction action) => switch (action) {
    RuleAction.direct => text.ruleDirect,
    RuleAction.vpn => text.ruleVpn,
    RuleAction.block => text.ruleBlock,
  };

  void _say(String message) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));

  Future<void> _copy(List<TrafficRule> rules) async {
    await Clipboard.setData(ClipboardData(text: TrafficRule.toText(rules)));
    if (mounted) {
      _say(AppText.of(context).copiedToClipboard);
    }
  }

  /// Asks first, with what the rules do: a list from someone else can make
  /// websites skip the VPN.
  Future<void> _paste() async {
    final String clip =
        (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
    if (!mounted) {
      return;
    }
    final AppText text = AppText.of(context);
    final ({List<TrafficRule> rules, int unread}) read = TrafficRule.fromText(
      clip,
      bare: _action,
    );
    final Set<String> listed = <String>{
      for (final TrafficRule r in TrafficRule.listOf(
        ref.read(advancedSettingsControllerProvider),
      ))
        r.target,
    };
    final List<TrafficRule> fresh = <TrafficRule>[
      for (final TrafficRule r in read.rules)
        if (!listed.contains(r.target)) r,
    ];
    if (fresh.isEmpty) {
      _say(text.rulesPasteNone);
      return;
    }
    final bool go = await showNebulaConfirm(
      context,
      title: text.rulesPasteTitle(fresh.length),
      body: <String>[
        for (final RuleAction a in RuleAction.values)
          if (fresh.where((TrafficRule r) => r.action == a).length
              case final int n when n > 0)
            '${_label(text, a)}: $n',
        if (read.unread > 0) text.rulesPasteUnread(read.unread),
      ].join('\n'),
      action: text.bypassDomainsAdd,
      cancel: text.cancel,
    );
    if (go && mounted) {
      await ref
          .read(advancedSettingsControllerProvider.notifier)
          .addRules(fresh);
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
    String label(RuleAction action) => _label(text, action);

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
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (all.isNotEmpty)
            IconButton(
              tooltip: text.rulesCopy,
              icon: const Icon(Icons.copy_outlined),
              onPressed: () => _copy(all),
            ),
          IconButton(
            tooltip: text.rulesPaste,
            icon: const Icon(Icons.content_paste_outlined),
            onPressed: _paste,
          ),
        ],
      ),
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
        const SizedBox(height: 12),
        NebulaRowGroup(
          children: <Widget>[
            NebulaRow(
              icon: Icons.apps_outlined,
              title: text.ruleAddService,
              subtitle: text.ruleAddServiceMeta,
              trailing: Icon(Icons.add, color: palette.textMuted),
              onTap: _addService,
            ),
          ],
        ),
        if (rules.isNotEmpty) ...<Widget>[
          const SizedBox(height: 16),
          NebulaRowGroup(
            children: <Widget>[
              for (final (int i, TrafficRule rule) in rules.indexed)
                NebulaRow(
                  title:
                      rule.service?.name ??
                      (rule.ports == null
                          ? rule.target
                          : text.rulePort(rule.ports!)),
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
