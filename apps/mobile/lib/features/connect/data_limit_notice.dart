import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/account/account_repository.dart';
import '../../core/format/bidi.dart';
import '../../core/format/bytes.dart';
import '../../core/widgets/nebula/nebula_controls.dart';
import '../../core/widgets/refresh_while_visible.dart';
import '../../l10n/app_localizations.dart';
import '../account/account_controller.dart';
import '../devices/devices_controller.dart';

/// How much of an allowance is used when the app starts to say so.
const double dataLimitWarningAt = 0.8;

/// Says on Connect that the account's data is running out, before the server
/// ends the connection over it. Draws nothing for an account with no limit,
/// or with plenty left.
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
    final double? used = account?.usedFraction;
    if (account == null || used == null || used < dataLimitWarningAt) {
      return const SizedBox.shrink();
    }
    final AppText text = AppText.of(context);
    final int left =
        account.remainingBytes ??
        (account.quotaBytes! - account.usedBytes).clamp(0, account.quotaBytes!);
    final String message = left > 0
        ? text.dataRunningLow(
            embedLeftToRight(context, formatBytes(left)),
            embedLeftToRight(context, formatBytes(account.quotaBytes!)),
          )
        : text.errorQuotaExhausted;
    // A connect refused for it already says the same sentence.
    if (ref.watch(
      devicesControllerProvider.select((s) => s.actionErrorMessage == message),
    )) {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: NebulaNotice(text: message, kind: NebulaNoticeKind.warning),
    );
  }
}
