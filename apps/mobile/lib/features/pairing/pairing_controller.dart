import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/free/free_mode.dart';
import '../../core/free/subscriptions.dart';
import '../../core/network/error_copy.dart';
import '../../core/pairing/pairing.dart';
import '../../core/pairing/pairing_providers.dart';
import '../../core/settings/locale_controller.dart';
import '../../core/widgets/submission_state.dart';
import '../../l10n/app_localizations.dart';

class PairingController extends Notifier<SubmissionState> {
  @override
  SubmissionState build() => const SubmissionIdle();

  /// Takes whatever somebody was given: a pairing link, a server's address, a
  /// connection link or config, or a subscription.
  Future<void> pair(String input) async {
    state = const SubmissionInProgress();
    final AppText text = ref.read(appTextProvider);
    try {
      if (await _takeOwnLink(input.trim())) {
        // Free mode opens its own screen (app_router.dart).
        state = const SubmissionIdle();
        await ref.read(freeModeProvider.notifier).enter();
        return;
      }
      if (_otherScheme.hasMatch(input.trim())) {
        state = SubmissionFailure(text.freeAddInvalid);
        return;
      }
      // Plain http only in a debug build, for a development API on this
      // machine; never in a release, where credentials travel over it.
      final PairingLink link = PairingLink.parse(
        input,
        allowPlainHttp: !kReleaseMode,
      );
      final Pairing pairing = await ref.read(pairingClientProvider).pair(link);
      await ref.read(pairingProvider.notifier).adopt(pairing);
      state = const SubmissionSuccess();
    } on PairingException catch (error) {
      state = SubmissionFailure(pairingFailureMessage(error.failure, text));
    } on Object catch (error) {
      // Not saved: a keyring left locked, say.
      state = SubmissionFailure(userFacingErrorMessage(error, text));
    }
  }

  static final RegExp _otherScheme = RegExp(r'^(?!https?:|nebula:)[\w+.-]+://');

  /// Saves [text] when it is a connection link, a config or a subscription,
  /// which connect without a Nebula server. False for anything else.
  Future<bool> _takeOwnLink(String text) async {
    if (await ref.read(freeProfilesProvider.notifier).add(text)) {
      return true;
    }
    // Only an address with a path of its own can be a subscription, and only
    // what it answers tells it from a server's address.
    final Uri? uri = Uri.tryParse(text);
    if (uri == null ||
        !isSubscriptionAddress(text) ||
        uri.fragment.isNotEmpty ||
        const <String>{'', '/', '/pair', '/pair/'}.contains(uri.path)) {
      return false;
    }
    final Subscription answer = await ref
        .read(subscriptionFetcherProvider)
        .refresh(Subscription(url: text), DateTime.now().toUtc());
    return answer.links.isNotEmpty &&
        await ref.read(subscriptionsProvider.notifier).add(text);
  }
}

final pairingControllerProvider =
    NotifierProvider<PairingController, SubmissionState>(PairingController.new);

String pairingFailureMessage(PairingFailure failure, AppText text) =>
    switch (failure) {
      PairingFailure.malformed => text.pairErrorMalformed,
      PairingFailure.notHttps => text.pairErrorNotHttps,
      PairingFailure.unsupportedVersion => text.pairErrorVersion,
      PairingFailure.unreachable => text.pairErrorUnreachable,
      PairingFailure.certificateMismatch => text.pairErrorCertificate,
      PairingFailure.deploymentMismatch => text.pairErrorDeployment,
      PairingFailure.needsLink => text.pairErrorNeedsLink,
    };
