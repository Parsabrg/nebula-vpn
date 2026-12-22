import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/settings/advanced_settings_controller.dart';
import '../../core/storage/advanced_settings_store.dart';
import '../../core/theme/color_tokens.dart';
import '../../core/widgets/nebula/nebula_controls.dart';
import '../../core/widgets/nebula/nebula_data.dart';
import '../../core/widgets/nebula/nebula_feedback.dart';
import '../../core/widgets/nebula/nebula_page.dart';
import '../../core/widgets/nebula/nebula_rows.dart';
import '../../core/xray/xray_config.dart' show kernelTooOldForDecoy;
import '../../l10n/app_localizations.dart';

/// The knobs that change what the tunnel core is told to do.
///
/// Everything here is off or at its shipped value by default, and turning
/// nothing on produces byte-for-byte the config the app generated before this
/// screen existed. That matters more than it sounds: the people using this
/// have no way to tell an app update apart from a change in what their network
/// is blocking, so a setting that quietly alters a working tunnel costs them
/// a day of guessing.
///
/// Each control says what it actually does rather than naming the field it
/// writes. "Multiplexing" means nothing to somebody whose connection is slow;
/// what they need to know is when it helps and when it hurts.
class AdvancedSettingsScreen extends ConsumerWidget {
  const AdvancedSettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final NebulaPalette palette = context.palette;
    final AdvancedSettings settings = ref.watch(
      advancedSettingsControllerProvider,
    );
    final AdvancedSettingsController controller = ref.read(
      advancedSettingsControllerProvider.notifier,
    );

    final AppText text = AppText.of(context);

    Widget note(String line, {Color? color}) => Padding(
      padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
      child: Text(
        line,
        style: TextStyle(
          color: color ?? palette.textMuted,
          fontSize: 12,
          height: 1.4,
        ),
      ),
    );

    return NebulaPage(
      title: text.tunnelOptions,
      trailing: settings.isDefault
          ? null
          : NebulaButton.text(
              label: text.reset,
              onPressed: controller.restoreDefaults,
            ),
      children: <Widget>[
        const SizedBox(height: 8),
        Text(
          text.advancedIntro,
          style: TextStyle(color: palette.textMuted, fontSize: 14, height: 1.4),
        ),
        NebulaSectionLabel(text.sectionNameResolution),
        NebulaRowGroup(
          children: <Widget>[
            _DnsRow(servers: settings.dnsServers, controller: controller),
          ],
        ),
        NebulaSectionLabel(text.sectionConnection),
        NebulaRowGroup(
          children: <Widget>[
            NebulaSwitchRow(
              title: text.multiplexing,
              subtitle: settings.muxEnabled
                  ? text.muxStreams(settings.muxConcurrency)
                  : text.muxOff,
              value: settings.muxEnabled,
              onChanged: (bool enabled) =>
                  controller.setMuxEnabled(enabled: enabled),
            ),
            if (settings.muxEnabled)
              _ConcurrencyRow(
                title: text.streams,
                value: settings.muxConcurrency,
                max: 128,
                onChanged: controller.setMuxConcurrency,
              ),
          ],
        ),
        NebulaSectionLabel(text.sectionTesting),
        NebulaRowGroup(
          children: <Widget>[
            _ConcurrencyRow(
              title: text.testsAtOnce,
              value: settings.testConcurrency,
              min: AdvancedSettings.minTestConcurrency,
              max: AdvancedSettings.maxTestConcurrency,
              onChanged: controller.setTestConcurrency,
            ),
          ],
        ),
        note(text.testsAtOnceNote),
        NebulaSectionLabel(text.sectionDomainMatching),
        NebulaSegmented<SniffingMode>(
          semanticsLabel: text.readHostnames,
          segments: <(SniffingMode, String, IconData?)>[
            (SniffingMode.whenRoutingNeedsIt, text.sniffAuto, null),
            (SniffingMode.always, text.sniffAlways, null),
            (SniffingMode.never, text.sniffNever, null),
          ],
          selected: settings.sniffing,
          onChanged: controller.setSniffing,
        ),
        note(_sniffingExplanation(text, settings.sniffing)),
        NebulaSectionLabel(text.sectionGettingThrough),
        NebulaRowGroup(
          children: <Widget>[
            NebulaSwitchRow(
              title: text.splitTlsHandshake,
              subtitle: settings.fragment.enabled
                  ? text.fragmentMeta(
                      settings.fragment.packets,
                      settings.fragment.length,
                    )
                  : text.off,
              value: settings.fragment.enabled,
              onChanged: (bool enabled) =>
                  controller.setFragmentEnabled(enabled: enabled),
            ),
          ],
        ),
        if (settings.fragment.enabled) ...<Widget>[
          const SizedBox(height: 12),
          NebulaSegmented<String>(
            semanticsLabel: text.whichPacketsToSplit,
            segments: <(String, String, IconData?)>[
              ('tlshello', text.fragmentHandshakeOnly, null),
              ('1-3', text.fragmentFirstPackets, null),
            ],
            selected: settings.fragment.packets,
            onChanged: controller.setFragmentPackets,
          ),
          const SizedBox(height: 12),
          _RangeField(
            label: text.bytesPerPiece,
            value: settings.fragment.length,
            onSubmitted: controller.setFragmentLength,
          ),
          _RangeField(
            label: text.gapMilliseconds,
            value: settings.fragment.interval,
            onSubmitted: controller.setFragmentInterval,
          ),
        ],
        note(
          settings.fragment.enabled
              ? text.fragmentOnExplain
              : text.fragmentOffExplain,
        ),
        // The decoy lives on its own screen; the two cannot run together.
        if (settings.decoySni.enabled) note(text.fragmentDecoyNote),
        // Logging moved to the Connection log, beside what it records.
        const SizedBox(height: 8),
      ],
    );
  }

  static String _sniffingExplanation(AppText text, SniffingMode mode) {
    return switch (mode) {
      SniffingMode.whenRoutingNeedsIt => text.sniffAutoExplain,
      SniffingMode.always => text.sniffAlwaysExplain,
      SniffingMode.never => text.sniffNeverExplain,
    };
  }
}

/// The decoy hello, a screen of its own like WARP and the DNS tunnel: on or
/// off, the site it names (found by the protocol test, or typed in), its hop
/// count, and which protocols it changes.
class DecoySniScreen extends ConsumerWidget {
  const DecoySniScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final NebulaPalette palette = context.palette;
    final DecoySniSettings decoy = ref.watch(
      advancedSettingsControllerProvider.select(
        (AdvancedSettings s) => s.decoySni,
      ),
    );
    final AdvancedSettingsController controller = ref.read(
      advancedSettingsControllerProvider.notifier,
    );
    final AppText text = AppText.of(context);

    Widget note(String line) => Padding(
      padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
      child: Text(
        line,
        style: TextStyle(color: palette.textMuted, fontSize: 12, height: 1.4),
      ),
    );

    return NebulaPage(
      title: text.decoySni,
      children: <Widget>[
        const SizedBox(height: 16),
        NebulaRowGroup(
          children: <Widget>[
            NebulaSwitchRow(
              title: text.decoySni,
              subtitle: decoy.enabled ? decoy.site : text.off,
              value: decoy.enabled,
              onChanged: (bool enabled) =>
                  controller.setDecoySniEnabled(enabled: enabled),
            ),
          ],
        ),
        note(decoy.enabled ? text.decoyOnExplain : text.decoyOffExplain),
        // a Linux kernel's version; Windows sends the decoy another way
        if (!Platform.isWindows)
          if (kernelTooOldForDecoy(Platform.operatingSystemVersion)
              case final String kernel)
            note(text.decoyOldKernel(kernel)),
        if (decoy.enabled) ...<Widget>[
          NebulaSectionLabel(text.decoySite),
          NebulaSegmented<bool>(
            semanticsLabel: text.decoySite,
            segments: <(bool, String, IconData?)>[
              (true, text.protocolAutomatic, null),
              (false, text.decoySiteManual, null),
            ],
            selected: decoy.auto,
            onChanged: (bool auto) => controller.setDecoySiteAuto(auto: auto),
          ),
          const SizedBox(height: 12),
          if (decoy.auto)
            note(text.decoySiteAutoNote(decoy.site))
          else
            _RangeField(
              label: text.decoySite,
              value: decoy.site,
              invalidText: text.decoySiteInvalid,
              keyboardType: TextInputType.url,
              onSubmitted: controller.setDecoySite,
            ),
          const SizedBox(height: 12),
          _RangeField(
            label: text.decoyHops,
            value: decoy.hops == DecoySniSettings.autoHops
                ? 'auto'
                : '${decoy.hops}',
            invalidText: text.decoyHopsInvalid,
            onSubmitted: controller.setDecoyHops,
          ),
        ],
        NebulaSectionLabel(text.decoyAppliesTitle),
        note(text.decoyAppliesTo),
        note(text.decoyFragmentNote),
        const SizedBox(height: 8),
      ],
    );
  }
}

/// The resolver list, edited as text.
///
/// A text field rather than a picker of named providers: the reason somebody
/// opens this is that the shipped resolver is not reachable from where they
/// are, and a fixed list cannot anticipate what is.
class _DnsRow extends StatelessWidget {
  const _DnsRow({required this.servers, required this.controller});

  final List<String> servers;
  final AdvancedSettingsController controller;

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    return NebulaRow(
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
    final String? entered = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => NebulaDialog(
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
    if (entered != null) {
      await controller.setDnsServers(entered.split(','));
    }
    field.dispose();
  }
}

class _ConcurrencyRow extends StatelessWidget {
  const _ConcurrencyRow({
    required this.title,
    required this.value,
    required this.max,
    required this.onChanged,
    this.min = 1,
  });

  final String title;
  final int value;
  final int min;
  final int max;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) {
    final NebulaPalette palette = context.palette;
    return NebulaRow(
      title: title,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          IconButton(
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            icon: Icon(Icons.remove, color: palette.textMuted),
            tooltip: AppText.of(context).decrease,
            onPressed: value > min ? () => onChanged(value - 1) : null,
          ),
          SizedBox(
            width: 32,
            child: Text(
              '$value',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: palette.textPrimary,
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
          ),
          IconButton(
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            icon: Icon(Icons.add, color: palette.textMuted),
            tooltip: AppText.of(context).increase,
            onPressed: value < max ? () => onChanged(value + 1) : null,
          ),
        ],
      ),
    );
  }
}

/// A typed value: one of the two fragment ranges, or the decoy's site or
/// hops.
///
/// What works varies by network and changes over time, so a fixed set of
/// presets would go stale. Validated on submit and refused rather than stored
/// when the core would not accept it: storing a bad value means finding out
/// at connect time, as a tunnel that will not start with nothing pointing
/// back at this box.
class _RangeField extends StatefulWidget {
  const _RangeField({
    required this.label,
    required this.value,
    required this.onSubmitted,
    this.invalidText,
    this.keyboardType = TextInputType.text,
  });

  final String label;
  final String value;
  final Future<bool> Function(String) onSubmitted;

  /// Shown when a value is refused; the fragment range's message by default.
  final String? invalidText;
  final TextInputType keyboardType;

  @override
  State<_RangeField> createState() => _RangeFieldState();
}

class _RangeFieldState extends State<_RangeField> {
  late final TextEditingController _field = TextEditingController(
    text: widget.value,
  );
  String? _error;

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  Future<void> _submit(String value) async {
    final bool accepted = await widget.onSubmitted(value.trim());
    if (!mounted) {
      return;
    }
    setState(() {
      // Put back what was actually kept, so the box never shows a value the
      // tunnel is not using.
      _error = accepted
          ? null
          : widget.invalidText ?? AppText.of(context).rangeInvalid;
      if (!accepted) {
        _field.text = widget.value;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: TextField(
        // Not a credential: no password manager offering one here.
        autofillHints: null,
        controller: _field,
        keyboardType: widget.keyboardType,
        decoration: InputDecoration(
          isDense: true,
          labelText: widget.label,
          errorText: _error,
        ),
        onSubmitted: _submit,
        onTapOutside: (PointerDownEvent _) => _submit(_field.text),
      ),
    );
  }
}
