import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/format/bytes.dart';
import '../../core/free/free_mode.dart';
import '../../core/free/subscriptions.dart';
import '../../core/network/error_copy.dart';
import '../../core/platform/secure_screen.dart';
import '../../core/platform/sensitive_clipboard.dart';
import '../../core/routing/route_paths.dart';
import '../../core/servers/profile_link.dart';
import '../../core/theme/color_tokens.dart';
import '../../core/warp/warp_settings.dart';
import '../../core/widgets/nebula/nebula_controls.dart';
import '../../core/widgets/nebula/nebula_data.dart';
import '../../core/widgets/nebula/nebula_feedback.dart';
import '../../core/widgets/nebula/nebula_page.dart';
import '../../core/widgets/nebula/nebula_rows.dart';
import '../../core/widgets/nebula/nebula_surface.dart';
import '../../core/widgets/qr_code_view.dart';
import '../../l10n/app_localizations.dart';
import '../devices/devices_controller.dart';
import '../pairing/qr_scan.dart';
import 'link_editor_screen.dart';

/// The system's file picker; a provider so that tests can hand in a file.
final pickLinkFileProvider = Provider<Future<XFile?> Function()>(
  (Ref ref) => openFile,
);

/// More than any list of links needs, and little enough to read at once: the
/// picker offers every file on the device.
const int maxLinkFileBytes = 1024 * 1024;

/// The third tab with no server: the relays this app connects through, where
/// one's own is added, and the way back to a server.
class FreeModeScreen extends ConsumerStatefulWidget {
  const FreeModeScreen({super.key, this.ownLinks = false});

  /// Signed in to a server: the same links and subscriptions, kept beside
  /// that server's list, without what only free mode has -- its shared
  /// relays, its introduction, and the way back to the door.
  final bool ownLinks;

  @override
  ConsumerState<FreeModeScreen> createState() => _FreeModeScreenState();
}

class _FreeModeScreenState extends ConsumerState<FreeModeScreen> {
  final TextEditingController _field = TextEditingController();
  final TextEditingController _subscriptionField = TextEditingController();
  bool _invalid = false;
  bool _subscriptionInvalid = false;
  bool _refreshing = false;
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    // What is due, not everything: opening this screen often must not mean
    // asking every list's host each time. Quietly -- no spinner for a check
    // nobody asked for. Again whenever the app comes back to the front: the
    // screen stays built for days, and a list fetched once at build time was
    // never refreshed again, though the screen says "a few times a day".
    unawaited(_refreshDue());
    _lifecycle = AppLifecycleListener(onResume: () => unawaited(_refreshDue()));
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _field.dispose();
    _subscriptionField.dispose();
    super.dispose();
  }

  Future<void> _refreshDue() async {
    final DevicesController devices = _devices;
    try {
      await ref.read(subscriptionsProvider.notifier).refresh();
      await devices.load();
    } catch (_) {
      // A list that could not be refreshed keeps its last good copy.
    }
  }

  Future<void> _refreshSubscriptions({required bool force}) async {
    setState(() => _refreshing = true);
    final DevicesController devices = _devices;
    try {
      await ref.read(subscriptionsProvider.notifier).refresh(force: force);
      await devices.load();
    } finally {
      if (mounted) {
        setState(() => _refreshing = false);
      }
    }
  }

  Future<void> _addSubscription() async {
    setState(() => _refreshing = true);
    final DevicesController devices = _devices;
    try {
      final bool taken = await ref
          .read(subscriptionsProvider.notifier)
          .add(_subscriptionField.text);
      if (mounted) {
        setState(() => _subscriptionInvalid = !taken);
        if (taken) {
          _subscriptionField.clear();
        }
      }
      if (taken) {
        await devices.load();
      }
    } finally {
      if (mounted) {
        setState(() => _refreshing = false);
      }
    }
  }

  /// Its name in Servers. Empty goes back to the address's host.
  Future<void> _renameSubscription(Subscription subscription) async {
    final AppText text = AppText.of(context);
    final TextEditingController field = TextEditingController(
      text: subscription.label ?? '',
    );
    final String? name = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => NebulaDialog(
        title: text.subscriptionRename,
        content: NebulaField(
          label: text.subscriptionRename,
          labelVisible: false,
          controller: field,
          autofocus: true,
          hint: Uri.tryParse(subscription.url)?.host,
          inputFormatters: <TextInputFormatter>[
            LengthLimitingTextInputFormatter(40),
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
    // field is not disposed: the dialog still draws it while it closes.
    if (name == null || !mounted) {
      return;
    }
    final DevicesController devices = _devices;
    await ref
        .read(subscriptionsProvider.notifier)
        .rename(subscription.url, name);
    await devices.load();
  }

  /// Which of its connections are listed, by words in their names.
  Future<void> _filterSubscription(Subscription subscription) async {
    final AppText text = AppText.of(context);
    // Not disposed: the dialog still draws it while it closes.
    final TextEditingController field = TextEditingController(
      text: subscription.filter ?? '',
    );
    bool none = false;
    final String? filter = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setState) {
          void save() {
            final Subscription asked = subscription.withChoices(
              label: subscription.label,
              filter: field.text,
              off: subscription.off,
            );
            // Said here: afterwards the connections would only be missing.
            if (asked.links.isEmpty ||
                asked.links.any(
                  (String link) => asked.lists(parseLink(link)?.name ?? ''),
                )) {
              Navigator.of(context).pop(field.text);
            } else {
              setState(() => none = true);
            }
          }

          return NebulaDialog(
            title: text.subscriptionFilter,
            body: text.subscriptionFilterHelp,
            content: NebulaField(
              label: text.subscriptionFilter,
              labelVisible: false,
              controller: field,
              autofocus: true,
              autocorrect: false,
              errorText: none ? text.subscriptionFilterNone : null,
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
    if (filter == null || !mounted) {
      return;
    }
    final DevicesController devices = _devices;
    await ref
        .read(subscriptionsProvider.notifier)
        .setFilter(subscription.url, filter);
    await devices.load();
  }

  Future<void> _switchSubscription(Subscription subscription) async {
    final DevicesController devices = _devices;
    await ref
        .read(subscriptionsProvider.notifier)
        .setOff(subscription.url, off: !subscription.off);
    await devices.load();
    if (subscription.off && mounted) {
      // It was not fetched while it was off.
      await _refreshSubscriptions(force: false);
    }
  }

  Future<void> _removeSubscription(Subscription subscription) async {
    final DevicesController devices = _devices;
    await ref.read(subscriptionsProvider.notifier).remove(subscription.url);
    await devices.load();
  }

  String _subscriptionStatus(AppText text, Subscription s) {
    final String? failure = switch (s.failure) {
      null => null,
      SubscriptionError.unreachable => text.freeSubscriptionUnreachable,
      SubscriptionError.refused => text.freeSubscriptionRefused,
      SubscriptionError.tooLarge => text.freeSubscriptionTooLarge,
      SubscriptionError.empty => text.freeSubscriptionEmpty,
    };
    final MaterialLocalizations local = MaterialLocalizations.of(context);
    final DateTime? at = s.checkedAt?.toLocal();
    if (s.off) {
      return text.off;
    }
    final List<String> parts = <String>[
      if (s.links.isNotEmpty || failure == null)
        text.freeSubscriptionCount(s.links.length),
      if (s.filter case final String words) text.subscriptionFiltered(words),
      if (s.info case (
        total: final int total,
        :final int? used,
        ends: _,
        title: _,
        hours: _,
      ))
        text.freeSubscriptionLeft(formatBytes(max(0, total - (used ?? 0)))),
      if (s.info?.ends?.toLocal() case final DateTime ends)
        ends.isAfter(DateTime.now())
            ? text.freeSubscriptionUntil(local.formatShortDate(ends))
            : text.freeSubscriptionEnded(local.formatShortDate(ends)),
      if (at != null)
        text.freeSubscriptionUpdated(
          '${local.formatShortDate(at)} '
          '${local.formatTimeOfDay(TimeOfDay.fromDateTime(at))}',
        ),
      ?failure,
      if (s.skipped.isNotEmpty)
        text.freeSubscriptionSkipped(
          s.skipped.values.fold<int>(0, (int sum, int n) => sum + n),
        ),
    ];
    return s.checkedAt == null && failure == null
        ? text.freeSubscriptionNotYet
        : parts.join(' · ');
  }

  /// The connect screen's list is the controller's; it is read again so a
  /// relay added here is there to choose. Taken before anything is waited
  /// for: with this screen left meanwhile, `ref` no longer works, and what
  /// was added did not show up in Servers.
  DevicesController get _devices =>
      ref.read(devicesControllerProvider.notifier);

  Future<void> _add() async {
    // A subscription's address pasted here: added as one, not refused.
    if (isSubscriptionAddress(_field.text)) {
      _subscriptionField.text = _field.text.trim();
      _field.clear();
      setState(() => _invalid = false);
      await _addSubscription();
      return;
    }
    final DevicesController devices = _devices;
    Set<String> plain() => <String>{
      for (final FreeProfile p
          in ref.read(freeProfilesProvider).value ?? const <FreeProfile>[])
        if (p.sources.isEmpty && p.client.unencrypted) p.code,
    };
    final Set<String> before = plain();
    final bool taken = await ref
        .read(freeProfilesProvider.notifier)
        .add(_field.text);
    if (mounted) {
      setState(() => _invalid = !taken);
      if (plain().difference(before).isNotEmpty) {
        showNebulaSnackbar(context, AppText.of(context).linkNotEncryptedAdded);
      }
      if (taken) {
        _field.clear();
      }
    }
    if (taken) {
      await devices.load();
    }
  }

  Future<void> _remove(FreeProfile profile) async {
    final DevicesController devices = _devices;
    await ref.read(freeProfilesProvider.notifier).remove(profile.link);
    await devices.load();
  }

  Future<void> _leave() async {
    final FreeModeNotifier mode = ref.read(freeModeProvider.notifier);
    await _devices.disconnectBeforeSignOut();
    await mode.leave();
  }

  /// Paste or Scan: an https address is a subscription, anything else a
  /// single link. What cannot be used is said in a snackbar.
  Future<void> _take(String? raw) async {
    final AppText text = AppText.of(context);
    final String value = raw?.trim() ?? '';
    if (value.isEmpty) {
      showNebulaSnackbar(context, text.linksNothing);
      return;
    }
    final bool subscription = value.startsWith('https://');
    try {
      if (subscription) {
        _subscriptionField.text = value;
        await _addSubscription();
      } else {
        _field.text = value;
        await _add();
      }
    } catch (error) {
      // Not saved: a keyring left locked, say.
      if (mounted) {
        showNebulaSnackbar(context, userFacingErrorMessage(error, text));
      }
      return;
    }
    if (mounted && (subscription ? _subscriptionInvalid : _invalid)) {
      showNebulaSnackbar(
        context,
        subscription ? text.freeSubscriptionInvalid : text.freeAddInvalid,
      );
    }
  }

  Future<void> _paste() async =>
      _take((await Clipboard.getData(Clipboard.kTextPlain))?.text);

  Future<void> _scan() async {
    final String? scanned = await ref.read(qrScanProvider)(context);
    if (mounted && scanned != null) {
      await _take(scanned);
    }
  }

  /// Any file: Android knows no type for .conf, and a filter would hide it.
  Future<void> _openFile() async {
    String? held;
    try {
      final XFile? file = await ref.read(pickLinkFileProvider)();
      if (file == null) {
        return;
      }
      if (await file.length() <= maxLinkFileBytes) {
        // Windows' editors put a byte order mark first, which no link has.
        held = utf8
            .decode(await file.readAsBytes())
            .replaceFirst('\u{FEFF}', '');
      }
    } on Object {
      // Not text, or not readable: said below like any other wrong file.
    }
    if (!mounted) {
      return;
    }
    if (held == null) {
      showNebulaSnackbar(context, AppText.of(context).freeAddInvalid);
      return;
    }
    await _take(held);
  }

  /// [profile] as a code for another phone's camera.
  Future<void> _showQr(FreeProfile profile) {
    final AppText text = AppText.of(context);
    return showDialog<void>(
      context: context,
      builder: (BuildContext context) => NebulaDialog(
        title: profile.name,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (fitsQr(profile.link)) ...<Widget>[
              SecureScreen(child: QrCodeView(data: profile.link, size: 260)),
              const SizedBox(height: 12),
              Text(text.linkQrNote, textAlign: TextAlign.center),
            ] else
              Text(text.linkQrTooLong),
          ],
        ),
        actions: <Widget>[
          NebulaButton(
            label: text.close,
            onPressed: () => Navigator.of(context).pop(),
          ),
        ],
      ),
    );
  }

  /// A row's actions, from the bottom of the screen.
  Future<String?> _actions(List<(String, IconData, String)> actions) =>
      showModalBottomSheet<String>(
        context: context,
        showDragHandle: true,
        isScrollControlled: true,
        builder: (BuildContext context) => SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: NebulaRowGroup(
              children: <Widget>[
                for (final (String action, IconData icon, String title)
                    in actions)
                  NebulaRow(
                    icon: icon,
                    title: title,
                    onTap: () => Navigator.of(context).pop(action),
                  ),
              ],
            ),
          ),
        ),
      );

  Future<void> _edit({String? link, String? scheme, bool copy = false}) =>
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (BuildContext context) =>
              LinkEditorScreen(link: link, scheme: scheme, copy: copy),
        ),
      );

  Future<void> _profileActions(FreeProfile profile) async {
    final AppText text = AppText.of(context);
    final String? action = await _actions(<(String, IconData, String)>[
      ('edit', Icons.edit_outlined, text.linkEdit),
      ('copy', Icons.copy, text.linkCopy),
      ('qr', Icons.qr_code, text.linkQr),
      ('duplicate', Icons.control_point_duplicate, text.linkDuplicate),
      ('remove', Icons.close, text.freeRemove),
    ]);
    if (!mounted) {
      return;
    }
    switch (action) {
      case 'edit':
        await _edit(link: profile.link);
      case 'copy':
        await copySensitive(profile.link);
        if (mounted) {
          showNebulaSnackbar(context, text.linkCopied);
        }
      case 'qr':
        await _showQr(profile);
      case 'duplicate':
        await _edit(link: profile.link, copy: true);
      case 'remove':
        if (await showNebulaConfirm(
          context,
          title: text.linkRemove(profile.name),
          action: text.freeRemove,
          cancel: text.cancel,
          destructive: true,
        )) {
          await _remove(profile);
        }
    }
  }

  Future<void> _addByHand() async {
    final String? scheme = await _actions(<(String, IconData, String)>[
      for (final MapEntry<String, String> kind in linkKinds.entries)
        (kind.key, Icons.add, kind.value),
    ]);
    if (scheme != null && mounted) {
      await _edit(scheme: scheme);
    }
  }

  /// A subscription's row opens its actions.
  Future<void> _subscriptionActions(Subscription subscription) async {
    final AppText text = AppText.of(context);
    final String? action = await _actions(<(String, IconData, String)>[
      ('rename', Icons.edit_outlined, text.subscriptionRename),
      ('filter', Icons.filter_alt_outlined, text.subscriptionFilter),
      (
        'switch',
        Icons.power_settings_new,
        subscription.off ? text.subscriptionTurnOn : text.subscriptionTurnOff,
      ),
      ('remove', Icons.close, text.freeRemove),
    ]);
    switch (action) {
      case 'rename':
        await _renameSubscription(subscription);
      case 'filter':
        await _filterSubscription(subscription);
      case 'switch':
        await _switchSubscription(subscription);
      case 'remove':
        await _removeSubscription(subscription);
    }
  }

  /// The new layout (mock-up "Your links"): two big actions, subscriptions
  /// with whether their last refresh worked, then single configs.
  List<Widget> _newLinks(
    AppText text,
    List<FreeProfile> profiles,
    List<Subscription> subscriptions,
  ) {
    final NebulaPalette p = context.palette;
    return <Widget>[
      const SizedBox(height: 12),
      IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Expanded(
              child: _BigAction(
                icon: Icons.content_paste,
                title: text.linksPaste,
                note: text.linksPasteMeta,
                onTap: _refreshing ? null : _paste,
              ),
            ),
            if (qrScanAvailable) ...<Widget>[
              const SizedBox(width: 10),
              Expanded(
                child: _BigAction(
                  icon: Icons.qr_code_scanner,
                  title: text.linksScan,
                  note: text.linksScanMeta,
                  onTap: _refreshing ? null : _scan,
                ),
              ),
            ],
          ],
        ),
      ),
      const SizedBox(height: 10),
      NebulaRowGroup(
        children: <Widget>[
          NebulaRow(
            icon: Icons.folder_open,
            title: text.linksOpenFile,
            subtitle: text.linksOpenFileMeta,
            trailing: NebulaRowTrailing.chevron(context),
            onTap: _refreshing ? null : _openFile,
          ),
          NebulaRow(
            icon: Icons.edit_note,
            title: text.linkAddByHand,
            subtitle: text.linkAddByHandMeta,
            trailing: NebulaRowTrailing.chevron(context),
            onTap: _refreshing ? null : _addByHand,
          ),
        ],
      ),
      if (subscriptions.isNotEmpty) ...<Widget>[
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: <Widget>[
            Expanded(child: NebulaSectionLabel(text.freeSubscriptions)),
            NebulaButton.text(
              label: text.linksRefreshAll,
              busy: _refreshing,
              onPressed: () => _refreshSubscriptions(force: true),
            ),
          ],
        ),
        NebulaRowGroup(
          children: <Widget>[
            for (final Subscription subscription in subscriptions)
              NebulaRow(
                leading: _StatusDot(
                  color: subscription.off
                      ? p.dotOff
                      : subscription.failure != null
                      ? p.red
                      : subscription.checkedAt == null
                      ? p.dotOff
                      : p.ok,
                ),
                title: subscription.name,
                subtitle: _subscriptionStatus(text, subscription),
                trailing: NebulaRowTrailing.chevron(context),
                onTap: () => _subscriptionActions(subscription),
              ),
          ],
        ),
      ],
      if (profiles.isNotEmpty) ...<Widget>[
        NebulaSectionLabel(text.linksSingle),
        NebulaRowGroup(
          children: <Widget>[
            for (final FreeProfile profile in profiles)
              NebulaRow(
                title: profile.name,
                subtitle: <String>[
                  LocalServerRepository.displayNameOf(profile.client),
                  if (profile.client.unencrypted) text.linkNotEncrypted,
                ].join(' · '),
                subtitleColor: profile.client.unencrypted ? p.amberText : null,
                trailing: NebulaRowTrailing.chevron(context),
                onTap: () => _profileActions(profile),
              ),
          ],
        ),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) {
    final NebulaPalette palette = context.palette;
    final AppText text = AppText.of(context);
    // A subscription's connections are summed up in its own row below; the
    // list here is the person's own.
    final List<FreeProfile> profiles =
        (ref.watch(freeProfilesProvider).value ?? const <FreeProfile>[])
            .where((FreeProfile p) => p.sources.isEmpty)
            .toList();
    final List<Subscription> subscriptions =
        ref.watch(subscriptionsProvider).value ?? const <Subscription>[];

    TextStyle intro() =>
        TextStyle(fontSize: 14, height: 20 / 14, color: palette.textMuted);

    return NebulaPage(
      title: widget.ownLinks ? text.ownLinksTitle : text.freeTab,
      showBack: widget.ownLinks,
      footer: widget.ownLinks
          ? null
          : NebulaButton.secondary(label: text.freeLeave, onPressed: _leave),
      children: <Widget>[
        const SizedBox(height: 8),
        // The new layout drops the paragraphs: the fields say what they take.
        if (!widget.ownLinks)
          Text(
            widget.ownLinks ? text.ownLinksIntro : text.freeIntro,
            style: intro(),
          ),
        if (!widget.ownLinks && warpSupported) ...<Widget>[
          NebulaSectionLabel(text.freeBuiltIn),
          NebulaRowGroup(
            children: <Widget>[
              NebulaRow(
                icon: Icons.cloud_outlined,
                title: text.warpTitle,
                subtitle: text.warpRowMeta,
                trailing: NebulaRowTrailing.chevron(context),
                onTap: () => context.push(RoutePaths.homeWarp),
              ),
            ],
          ),
        ],
        ...<Widget>[
          if (!widget.ownLinks) NebulaSectionLabel(text.ownLinksTitle),
          ..._newLinks(text, profiles, subscriptions),
        ],
        if (!widget.ownLinks) ...<Widget>[
          const SizedBox(height: 24),
          NebulaRowGroup(
            children: <Widget>[
              NebulaRow(
                icon: Icons.tune,
                title: text.rowSettings,
                trailing: NebulaRowTrailing.chevron(context),
                onTap: () => context.push(RoutePaths.homeSettings),
              ),
            ],
          ),
        ],
        const SizedBox(height: 8),
      ],
    );
  }
}

/// One of the two big actions on Your links.
class _BigAction extends StatelessWidget {
  const _BigAction({
    required this.icon,
    required this.title,
    required this.note,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String note;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final NebulaPalette p = context.palette;
    return NebulaPanel(
      radius: p.radiusMd,
      child: NebulaPressable(
        onTap: onTap,
        borderRadius: BorderRadius.circular(p.radiusMd),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(15, 14, 15, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(icon, size: 22, color: p.blueText),
              const SizedBox(height: 10),
              Text(
                title,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: p.textMax,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                note,
                style: TextStyle(
                  fontSize: 12,
                  height: 1.35,
                  color: p.textMuted,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Green: the last refresh worked; red: it failed; grey: not yet.
class _StatusDot extends StatelessWidget {
  const _StatusDot({required this.color});

  final Color color;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: Container(
      width: 8,
      height: 8,
      decoration: BoxDecoration(shape: BoxShape.circle, color: color),
    ),
  );
}
