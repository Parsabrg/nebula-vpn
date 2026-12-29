import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/account/account_repository.dart';
import '../../core/format/bidi.dart';
import '../../core/format/bytes.dart';
import '../../core/format/dates.dart';
import '../../core/widgets/nebula/nebula_controls.dart';
import '../../core/widgets/refresh_while_visible.dart';
import '../../l10n/app_localizations.dart';
import '../account/account_controller.dart';
import '../devices/devices_controller.dart';

/// How much of an allowance is used when the app starts to say so.
const double dataLimitWarningAt = 0.8;

/// How long before an account's access ends the app starts to say so.
const Duration accessEndWarning = Duration(days: 3);

/// Says on Connect that the account's data or time is running out, before the
/// server ends the connection over it. Draws nothing for an account with no
/// limit, or with plenty left.
class DataLimitNotice extends ConsumerStatefulWidget {
  const DataLimitNotice({super.key});

  @override
  ConsumerState<DataLimitNotice> createState() => _DataLimitNoticeState();
}

class _DataLimitNoticeState extends ConsumerState<DataLimitNotice>
    with RefreshWhileVisible<DataLimitNotice> {
  // Connect stays open for hours, so far less often than Account asks.
  @override
  Duration get refreshInterval => const Duration(minutes: 10);

  @override
  void refresh() {
    unawaited(ref.read(accountControllerProvider.notifier).refresh());
  }

  @override
  Widget build(BuildContext context) {
    final AccountSummary? account = ref.watch(
      accountControllerProvider.select((AccountState s) => s.account),
    );
    if (account == null) {
      return const SizedBox.shrink();
    }
    final AppText text = AppText.of(context);
    final DateTime now = DateTime.now();
    final List<String> messages = <String>[
      if ((account.usedFraction ?? 0) >= dataLimitWarningAt)
        _data(context, text, account),
      if (account.hasExpiredAt(now))
        text.errorAccountExpired
      else if (account.hasExpiredAt(now.add(accessEndWarning)))
        text.accessEndsSoon(formatLongDate(context, account.expiresAt!)),
    ];
    // A connect refused for it already says the same sentence.
    final String? said = ref.watch(
      devicesControllerProvider.select((s) => s.actionErrorMessage),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (final String message in messages)
          if (message != said)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: NebulaNotice(
                text: message,
                kind: NebulaNoticeKind.warning,
              ),
            ),
      ],
    );
  }

  String _data(BuildContext context, AppText text, AccountSummary account) {
    final int left =
        account.remainingBytes ??
        (account.quotaBytes! - account.usedBytes).clamp(0, account.quotaBytes!);
    return left > 0
        ? text.dataRunningLow(
            embedLeftToRight(context, formatBytes(left)),
            embedLeftToRight(context, formatBytes(account.quotaBytes!)),
          )
        : text.errorQuotaExhausted;
  }
}
