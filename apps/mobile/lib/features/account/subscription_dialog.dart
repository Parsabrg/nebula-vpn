import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/account/account_repository.dart';
import '../../core/network/error_copy.dart';
import '../../core/platform/secure_screen.dart';
import '../../core/platform/sensitive_clipboard.dart';
import '../../core/theme/color_tokens.dart';
import '../../core/widgets/qr_code_view.dart';
import '../../l10n/app_localizations.dart';

/// A subscription link for apps such as Streisand, V2Box or Hiddify: how an
/// iPhone or iPad uses this account, as Nebula has no iOS app.
///
/// The link made last is kept on this device, for [account], and shown
/// again: the server keeps only a hash of it, and making another stops the
/// one already added in other apps, so their refresh then fails.
Future<void> showSubscriptionLink(
  BuildContext context,
  WidgetRef ref, {
  required String account,
  FlutterSecureStorage storage = const FlutterSecureStorage(),
}) => showDialog<void>(
  context: context,
  builder: (BuildContext context) => SecureScreen(
    child: SubscriptionDialog(
      repository: ref.read(accountRepositoryProvider),
      storage: storage,
      storageKey: 'nebula.subscription_link.${account.trim().toLowerCase()}',
    ),
  ),
);

@visibleForTesting
class SubscriptionDialog extends StatefulWidget {
  const SubscriptionDialog({
    required this.repository,
    required this.storage,
    required this.storageKey,
    super.key,
  });

  final AccountRepository repository;
  final FlutterSecureStorage storage;
  final String storageKey;

  @override
  State<SubscriptionDialog> createState() => _SubscriptionDialogState();
}

class _SubscriptionDialogState extends State<SubscriptionDialog> {
  String? _link;
  String? _error;
  bool _busy = false;

  /// Making one over a link already shown: asked first, said what it stops.
  bool _replacing = false;

  @override
  void initState() {
    super.initState();
    unawaited(_readKept());
  }

  Future<void> _readKept() async {
    String? kept;
    try {
      kept = await widget.storage.read(key: widget.storageKey);
    } on Object {
      kept = null; // An unreadable keystore: a new link can still be made.
    }
    if (mounted && kept != null && kept.isNotEmpty && _link == null) {
      setState(() => _link = kept);
    }
  }

  Future<void> _make() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final String link = await widget.repository.newSubscriptionLink();
      try {
        await widget.storage.write(key: widget.storageKey, value: link);
      } on Object {
        // Shown now all the same; only showing it again later is lost.
      }
      if (mounted) {
        setState(() {
          _link = link;
          _replacing = false;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(
          () => _error = userFacingErrorMessage(error, AppText.of(context)),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final AppText text = AppText.of(context);
    final NebulaPalette palette = context.palette;
    final String? link = _link;
    return AlertDialog(
      title: Text(text.subscriptionTitle),
      // The link and its code are taller than a small screen or large text
      // leaves for a dialog.
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              _replacing
                  ? text.subscriptionNewWarning
                  : link == null
                  ? text.subscriptionIntro
                  : text.subscriptionReady,
              style: TextStyle(color: palette.textMuted, height: 1.5),
            ),
            if (link != null && !_replacing) ...<Widget>[
              const SizedBox(height: 12),
              SelectableText(
                link,
                style: TextStyle(color: palette.textPrimary),
              ),
              const SizedBox(height: 12),
              // Scanned with the other app's camera straight off this screen,
              // where copying would mean sending the link to the iPhone.
              Center(child: QrCodeView(data: link)),
            ],
            if (_error case final String error) ...<Widget>[
              const SizedBox(height: 12),
              Text(error, style: TextStyle(color: palette.amberText)),
            ],
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: _replacing
              ? () => setState(() => _replacing = false)
              : () => Navigator.of(context).pop(),
          child: Text(_replacing ? text.cancel : text.close),
        ),
        if (link != null && !_replacing)
          TextButton(
            onPressed: _busy ? null : () => setState(() => _replacing = true),
            child: Text(text.subscriptionNew),
          ),
        if (link == null || _replacing)
          FilledButton(
            onPressed: _busy ? null : _make,
            child: Text(
              _replacing ? text.subscriptionNew : text.subscriptionMake,
            ),
          )
        else
          FilledButton(
            onPressed: () {
              copySensitive(link);
              ScaffoldMessenger.of(
                context,
              ).showSnackBar(SnackBar(content: Text(text.subscriptionCopied)));
            },
            child: Text(text.subscriptionCopy),
          ),
      ],
    );
  }
}
