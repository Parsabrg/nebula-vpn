import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/free/free_mode.dart';
import '../../core/network/error_copy.dart';
import '../../core/servers/editable_link.dart';
import '../../core/servers/profile_link.dart';
import '../../core/storage/storage_providers.dart';
import '../../core/widgets/nebula/nebula_controls.dart';
import '../../core/widgets/nebula/nebula_data.dart';
import '../../core/widgets/nebula/nebula_feedback.dart';
import '../../core/widgets/nebula/nebula_page.dart';
import '../../core/widgets/nebula/nebula_rows.dart';
import '../../l10n/app_localizations.dart';
import '../devices/devices_controller.dart';
import '../devices/devices_state.dart';

/// What each kind of link is called, the same in every language.
const Map<String, String> linkKinds = <String, String>{
  'vless': 'VLESS',
  'trojan': 'Trojan',
  'vmess': 'VMess',
  'ss': 'Shadowsocks',
  'hysteria2': 'Hysteria2',
  'wireguard': 'WireGuard',
  'cottendns': 'CottenDNS',
  'stormdns': 'StormDNS',
  'soar': 'Soar',
};

/// The options by the names other apps and guides give them, the same in
/// every language, so what a guide says to change is found.
const Map<String, String> _optionNames = <String, String>{
  'security': 'Security',
  'type': 'Transport',
  'net': 'Transport',
  'tls': 'TLS',
  'sni': 'SNI',
  'host': 'Host',
  'path': 'Path',
  'serviceName': 'gRPC service name',
  'mode': 'Mode',
  'headerType': 'Header',
  'alpn': 'ALPN',
  'extra': 'XHTTP extra (JSON)',
  'flow': 'Flow',
  'pbk': 'REALITY public key',
  'sid': 'REALITY short ID',
  'fp': 'Fingerprint',
  'encryption': 'VLESS encryption',
  'ech': 'ECH',
  'fm': 'finalmask (JSON)',
  'method': 'Method',
  'obfs': 'Obfuscation',
  'obfs-password': 'Obfuscation password',
  'mport': 'Port hopping',
  'publickey': 'Public key',
  'address': 'Address in the tunnel',
  'presharedkey': 'Preshared key',
  'dns': 'DNS',
  'mtu': 'MTU',
  'keepalive': 'Keepalive (s)',
  'reserved': 'Reserved',
  'encryption_method': 'Encryption method',
  'resolvers': 'Resolvers',
};

String _optionName(String scheme, String key) =>
    scheme == 'vmess' && key == 'type' ? 'Header' : _optionNames[key] ?? key;

/// Changes a connection added by hand ([link]), or makes a new one
/// ([scheme], filled in here; or [link] with [copy], saved beside it).
class LinkEditorScreen extends ConsumerStatefulWidget {
  const LinkEditorScreen({super.key, this.link, this.scheme, this.copy = false})
    : assert(link != null || scheme != null);

  final String? link;
  final String? scheme;
  final bool copy;

  @override
  ConsumerState<LinkEditorScreen> createState() => _LinkEditorScreenState();
}

class _LinkEditorScreenState extends ConsumerState<LinkEditorScreen> {
  late EditableLink _parts;
  late String _start;
  final TextEditingController _name = TextEditingController();
  final TextEditingController _address = TextEditingController();
  final TextEditingController _port = TextEditingController();
  final TextEditingController _secret = TextEditingController();
  final Map<String, TextEditingController> _options =
      <String, TextEditingController>{};
  late bool _all = widget.link == null;
  bool _checked = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _show(
      widget.link == null
          ? EditableLink.blank(widget.scheme!)
          : EditableLink.of(widget.link!)!,
    );
    _start = _link();
  }

  @override
  void dispose() {
    for (final TextEditingController c in <TextEditingController>[
      _name,
      _address,
      _port,
      _secret,
      ..._options.values,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  void _show(EditableLink parts) {
    _parts = parts;
    _name.text = parts.name;
    _address.text = parts.address;
    _port.text = parts.port;
    _secret.text = parts.secret;
    for (final LinkField field in linkOptions[parts.scheme]!) {
      (_options[field.key] ??= TextEditingController()).text =
          parts.options[field.key] ?? '';
    }
  }

  String _link() {
    _parts
      ..name = _name.text
      ..address = _address.text
      ..port = _port.text
      ..secret = _secret.text;
    for (final LinkField field in linkOptions[_parts.scheme]!) {
      _parts.options[field.key] = _options[field.key]!.text;
    }
    return _parts.toLink();
  }

  Map<String, String> get _chosen => <String, String>{
    for (final MapEntry<String, TextEditingController> e in _options.entries)
      e.key: e.value.text,
  };

  bool get _portWrong {
    final int? port = int.tryParse(_port.text.trim());
    return _parts.hasPort && (port == null || port < 1 || port > 65535);
  }

  /// An error goes as soon as what it asks for is typed.
  void _typed(String _) {
    if (_checked) {
      setState(() {});
    }
  }

  String? _needed(AppText text, TextEditingController field) =>
      _checked && field.text.trim().isEmpty ? text.linkNeeded : null;

  Future<void> _asText() async {
    final AppText text = AppText.of(context);
    final String link = _link();
    final TextEditingController field = TextEditingController(
      text: linkAsText(link),
    );
    bool wrong = false;
    final EditableLink? parts = await showDialog<EditableLink>(
      context: context,
      builder: (BuildContext context) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setDialog) => NebulaDialog(
          title: text.linkAsText,
          content: TextField(
            controller: field,
            minLines: 4,
            maxLines: 12,
            autocorrect: false,
            enableSuggestions: false,
            textDirection: TextDirection.ltr,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
            decoration: InputDecoration(
              errorText: wrong ? text.linkCannotConnect : null,
              errorMaxLines: 4,
            ),
          ),
          actions: <Widget>[
            NebulaButton.secondary(
              label: text.cancel,
              onPressed: () => Navigator.of(context).pop(),
            ),
            NebulaButton(
              label: text.linkUseText,
              // Checked before it closes: a typo must not lose the rest.
              onPressed: () {
                final String? back = linkFromText(field.text, link);
                final EditableLink? parts = back == null
                    ? null
                    : EditableLink.of(back);
                if (parts == null) {
                  setDialog(() => wrong = true);
                } else {
                  Navigator.of(context).pop(parts);
                }
              },
            ),
          ],
        ),
      ),
    );
    if (parts != null && mounted) {
      setState(() => _show(parts));
    }
  }

  Future<void> _save() async {
    final AppText text = AppText.of(context);
    setState(() => _checked = true);
    if (_portWrong ||
        _address.text.trim().isEmpty ||
        _secret.text.trim().isEmpty) {
      return;
    }
    final String link = _link();
    final ImportedProfile? read = parseLink(link);
    if (read == null) {
      setState(() => _all = true);
      showNebulaSnackbar(context, text.linkCannotConnect);
      return;
    }
    setState(() => _saving = true);
    final DevicesController devices = ref.read(
      devicesControllerProvider.notifier,
    );
    final DevicesState before = ref.read(devicesControllerProvider);
    final FreeProfilesNotifier links = ref.read(freeProfilesProvider.notifier);
    final String? old = widget.copy ? null : widget.link;
    try {
      if (await links.has(link, besides: old)) {
        if (mounted) {
          setState(() => _saving = false);
          showNebulaSnackbar(context, text.linkAlreadyListed);
        }
        return;
      }
      final String? oldCode = (await ref.read(freeProfilesProvider.future))
          .where((FreeProfile p) => p.link == old?.trim())
          .firstOrNull
          ?.code;
      final String? code = await links.save(link, old: old);
      // What failed with the old settings says nothing about these.
      await ref.read(protocolHistoryStoreProvider).forgetRecentFailures();
      await devices.load();
      // Chosen before, it stays the one chosen under its new code.
      if (code != null &&
          oldCode != null &&
          code != oldCode &&
          before.selectedServerCode == LocalServerRepository.importedCode &&
          before.selectedProfileCode == oldCode) {
        devices.selectProfile(code);
      }
      if (mounted) {
        if (oldCode != null && before.activeProfileCode == oldCode) {
          showNebulaSnackbar(context, text.linkNextConnect);
        } else if (read.client.unencrypted) {
          showNebulaSnackbar(context, text.linkNotEncryptedAdded);
        }
        Navigator.of(context).pop(true);
      }
    } catch (error) {
      // Not saved: a keyring left locked, say. What was typed stays.
      if (mounted) {
        setState(() => _saving = false);
        showNebulaSnackbar(context, userFacingErrorMessage(error, text));
      }
    }
  }

  Future<void> _leave() async {
    final AppText text = AppText.of(context);
    if (_link() == _start ||
        await showNebulaConfirm(
          context,
          title: text.linkDiscard,
          action: text.linkDiscardAction,
          cancel: text.cancel,
          destructive: true,
        )) {
      if (mounted) {
        Navigator.of(context).pop();
      }
    }
  }

  Widget _option(LinkField field) {
    final String name = _optionName(_parts.scheme, field.key);
    final TextEditingController value = _options[field.key]!;
    if (field.choices.isEmpty) {
      return Padding(
        padding: const EdgeInsets.only(top: 14),
        child: NebulaField(
          label: name,
          controller: value,
          mono: true,
          autocorrect: false,
        ),
      );
    }
    String shown(String choice) => choice.isEmpty ? '-' : choice;
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: NebulaRowGroup(
        children: <Widget>[
          NebulaRow(
            title: name,
            subtitle: shown(value.text),
            trailing: NebulaRowTrailing.chevron(context),
            onTap: () async {
              final String? chosen = await showNebulaChoice<String>(
                context,
                title: name,
                options: <(String, String)>[
                  for (final String c in <String>{
                    ...choicesFor(field, _chosen),
                    value.text,
                  })
                    (c, shown(c)),
                ],
                selected: value.text,
              );
              if (chosen != null && mounted) {
                setState(() => value.text = chosen);
              }
            },
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    const SizedBox gap = SizedBox(height: 14);
    return PopScope<Object?>(
      canPop: false,
      onPopInvokedWithResult: (bool popped, Object? _) {
        if (!popped && !_saving) {
          unawaited(_leave());
        }
      },
      child: NebulaPage(
        title: widget.link == null || widget.copy
            ? text.linkNew(linkKinds[_parts.scheme]!)
            : text.linkEdit,
        footer: NebulaButton(label: text.save, busy: _saving, onPressed: _save),
        children: <Widget>[
          const SizedBox(height: 12),
          NebulaField(
            label: text.linkName,
            controller: _name,
            textInputAction: TextInputAction.next,
          ),
          gap,
          NebulaField(
            label: text.linkAddress,
            controller: _address,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.next,
            autocorrect: false,
            mono: true,
            onChanged: _typed,
            errorText: _needed(text, _address),
          ),
          if (_parts.hasPort) ...<Widget>[
            gap,
            NebulaField(
              label: text.linkPort,
              controller: _port,
              keyboardType: TextInputType.number,
              textInputAction: TextInputAction.next,
              inputFormatters: <TextInputFormatter>[
                FilteringTextInputFormatter.digitsOnly,
              ],
              mono: true,
              onChanged: _typed,
              errorText: _checked && _portWrong ? text.linkPortWrong : null,
            ),
          ],
          gap,
          NebulaField(
            label: text.linkSecret,
            controller: _secret,
            password: true,
            autocorrect: false,
            mono: true,
            onChanged: _typed,
            errorText: _needed(text, _secret),
          ),
          const SizedBox(height: 20),
          NebulaRowGroup(
            children: <Widget>[
              NebulaRow(
                icon: Icons.tune,
                title: text.linkAllOptions,
                subtitle: text.linkAllOptionsMeta,
                trailing: Icon(_all ? Icons.expand_less : Icons.expand_more),
                onTap: () => setState(() => _all = !_all),
              ),
              if (widget.link != null)
                NebulaRow(
                  icon: Icons.code,
                  title: text.linkAsText,
                  trailing: NebulaRowTrailing.chevron(context),
                  onTap: _asText,
                ),
            ],
          ),
          if (_all)
            for (final LinkField field in linkOptions[_parts.scheme]!)
              if (optionApplies(_parts.scheme, field.key, _chosen))
                _option(field),
          const SizedBox(height: 8),
        ],
      ),
    );
  }
}
