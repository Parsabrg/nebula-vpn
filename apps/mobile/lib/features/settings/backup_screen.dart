import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/backup/settings_backup.dart';
import '../../core/free/free_mode.dart';
import '../../core/free/kept_on_top.dart';
import '../../core/free/subscriptions.dart';
import '../../core/network/error_copy.dart';
import '../../core/platform/secure_screen.dart';
import '../../core/settings/advanced_settings_controller.dart';
import '../../core/settings/locale_controller.dart';
import '../../core/settings/protection_controller.dart';
import '../../core/split_tunnel/split_tunnel_controller.dart';
import '../../core/storage/storage_providers.dart';
import '../../core/theme/appearance_controller.dart';
import '../../core/theme/theme_mode_controller.dart';
import '../../core/updates/update_check.dart';
import '../../core/widgets/nebula/nebula_controls.dart';
import '../../core/widgets/nebula/nebula_data.dart';
import '../../core/widgets/nebula/nebula_feedback.dart';
import '../../core/widgets/nebula/nebula_page.dart';
import '../../core/widgets/nebula/nebula_rows.dart';
import '../../core/wireguard/native_tunnel_channel.dart';
import '../../l10n/app_localizations.dart';
import '../devices/devices_controller.dart';
import '../free/free_mode_screen.dart' show pickLinkFileProvider;

/// Asks where to keep [bytes] and writes them there; false when the person
/// changed their mind. A provider so that tests can take the file.
final saveBackupFileProvider =
    Provider<Future<bool> Function(String name, Uint8List bytes)>(
      (Ref ref) => (String name, Uint8List bytes) async {
        // Flutter's own picker cannot save on Android.
        if (defaultTargetPlatform == TargetPlatform.android) {
          return const NativeTunnelChannel().saveDocument(name, bytes);
        }
        final FileSaveLocation? to = await getSaveLocation(suggestedName: name);
        if (to == null) {
          return false;
        }
        await File(to.path).writeAsBytes(bytes, flush: true);
        return true;
      },
    );

/// Settings > More > Backup: settings, added connections and subscriptions
/// in one file behind a password, for a new phone or a reinstall.
class BackupScreen extends ConsumerStatefulWidget {
  const BackupScreen({super.key});

  @override
  ConsumerState<BackupScreen> createState() => _BackupScreenState();
}

class _BackupScreenState extends ConsumerState<BackupScreen> {
  bool _busy = false;

  Future<void> _run(Future<String?> Function() job) async {
    setState(() => _busy = true);
    String? said;
    final AppText text = AppText.of(context);
    try {
      said = await job();
    } on BackupPasswordWrong {
      said = text.backupWrongPassword;
    } on BackupUnreadable {
      said = text.backupUnreadable;
    } on Object catch (error) {
      said = userFacingErrorMessage(error, text);
    }
    if (mounted) {
      setState(() => _busy = false);
      if (said != null) {
        showNebulaSnackbar(context, said);
      }
    }
  }

  Future<String?> _askPassword({required bool fresh}) => showDialog<String>(
    context: context,
    builder: (_) => SecureScreen(child: _PasswordDialog(fresh: fresh)),
  );

  Future<void> _save() async {
    final AppText text = AppText.of(context);
    final String? password = await _askPassword(fresh: true);
    if (password == null || !mounted) {
      return;
    }
    await _run(() async {
      final String file = await sealBackup((
        settings: backupSettings(ref.read(sharedPreferencesProvider)),
        links: await ref.read(freeLinkStoreProvider).read(),
        subscriptions: <BackedUpSubscription>[
          for (final Subscription s
              in await ref.read(subscriptionStoreProvider).read())
            (url: s.url, label: s.label, filter: s.filter, off: s.off),
        ],
      ), password);
      final String day = DateTime.now().toIso8601String().substring(0, 10);
      return await ref.read(saveBackupFileProvider)(
            'nebula-backup-$day.json',
            utf8.encode(file),
          )
          ? text.backupSaved
          : null;
    });
  }

  Future<void> _restore() async {
    final AppText text = AppText.of(context);
    final XFile? file = await ref.read(pickLinkFileProvider)();
    if (file == null || !mounted) {
      return;
    }
    final String? password = await _askPassword(fresh: false);
    if (password == null || !mounted) {
      return;
    }
    await _run(() async {
      final String held;
      try {
        if (await file.length() > 4 * 1024 * 1024) {
          throw BackupUnreadable();
        }
        held = utf8.decode(await file.readAsBytes());
      } on Object {
        throw BackupUnreadable();
      }
      final BackupContents contents = await openBackup(held, password);
      if (!mounted ||
          !await showNebulaConfirm(
            context,
            title: text.backupRestoreAsk,
            action: text.backupRestoreAction,
            cancel: text.cancel,
          )) {
        return null;
      }
      await _apply(contents);
      return text.backupRestored;
    });
  }

  /// Settings are replaced; connections and subscriptions are added to the
  /// ones here, so that nothing is lost.
  Future<void> _apply(BackupContents contents) async {
    final DevicesController devices = ref.read(
      devicesControllerProvider.notifier,
    );
    if (contents.links.isNotEmpty) {
      await ref
          .read(freeProfilesProvider.notifier)
          .add(contents.links.join('\n'));
    }
    final SubscriptionStore store = ref.read(subscriptionStoreProvider);
    final List<Subscription> here = await store.read();
    final Set<String> known = <String>{
      for (final Subscription s in here) s.url,
    };
    final List<Subscription> added = <Subscription>[
      for (final BackedUpSubscription s in contents.subscriptions)
        if (isSubscriptionAddress(s.url) && known.add(s.url))
          Subscription(
            url: s.url,
            label: s.label,
            filter: s.filter,
            off: s.off,
          ),
    ];
    if (added.isNotEmpty) {
      await store.write(<Subscription>[...here, ...added]);
    }
    await restoreSettings(
      ref.read(sharedPreferencesProvider),
      contents.settings,
    );
    ref
      ..invalidate(subscriptionsProvider)
      ..invalidate(keptOnTopProvider)
      ..invalidate(advancedSettingsControllerProvider)
      ..invalidate(protectionControllerProvider)
      ..invalidate(splitTunnelControllerProvider)
      ..invalidate(updateChecksProvider)
      ..invalidate(appearanceProvider)
      ..invalidate(themeModeProvider)
      ..invalidate(localeControllerProvider);
    await devices.load();
  }

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    return NebulaPage(
      title: text.backupTitle,
      children: <Widget>[
        const SizedBox(height: 12),
        Text(text.backupIntro),
        const SizedBox(height: 16),
        NebulaRowGroup(
          children: <Widget>[
            NebulaRow(
              icon: Icons.save_alt,
              title: text.backupSave,
              subtitle: text.backupSaveMeta,
              trailing: NebulaRowTrailing.chevron(context),
              onTap: _busy ? null : _save,
            ),
            NebulaRow(
              icon: Icons.settings_backup_restore,
              title: text.backupRestore,
              subtitle: text.backupRestoreMeta,
              trailing: NebulaRowTrailing.chevron(context),
              onTap: _busy ? null : _restore,
            ),
          ],
        ),
        if (_busy)
          const Padding(
            padding: EdgeInsets.only(top: 16),
            child: LinearProgressIndicator(),
          ),
      ],
    );
  }
}

/// The backup's password: twice for a new one, since a slip would only show
/// when the file is needed.
class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog({required this.fresh});

  final bool fresh;

  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  final TextEditingController _password = TextEditingController();
  final TextEditingController _again = TextEditingController();
  String? _shortError;
  String? _differError;

  @override
  void dispose() {
    _password.dispose();
    _again.dispose();
    super.dispose();
  }

  void _done() {
    final AppText text = AppText.of(context);
    setState(() {
      _shortError =
          widget.fresh && _password.text.length < minBackupPasswordLength
          ? text.backupPasswordShort(minBackupPasswordLength)
          : null;
      _differError = widget.fresh && _password.text != _again.text
          ? text.backupPasswordDiffers
          : null;
    });
    if (_shortError == null && _differError == null) {
      Navigator.of(context).pop(_password.text);
    }
  }

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    return NebulaDialog(
      title: text.backupPassword,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (widget.fresh) ...<Widget>[
            Text(text.backupPasswordNote),
            const SizedBox(height: 12),
          ],
          NebulaField(
            label: text.backupPassword,
            controller: _password,
            password: true,
            autofocus: true,
            errorText: _shortError,
            onSubmitted: widget.fresh ? null : (_) => _done(),
          ),
          if (widget.fresh) ...<Widget>[
            const SizedBox(height: 12),
            NebulaField(
              label: text.backupPasswordAgain,
              controller: _again,
              password: true,
              errorText: _differError,
              onSubmitted: (_) => _done(),
            ),
          ],
        ],
      ),
      actions: <Widget>[
        NebulaButton.secondary(
          label: text.cancel,
          onPressed: () => Navigator.of(context).pop(),
        ),
        NebulaButton(
          label: widget.fresh ? text.save : text.backupRestoreAction,
          onPressed: _done,
        ),
      ],
    );
  }
}
