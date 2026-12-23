import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/auth/auth_repository.dart';
import '../../core/network/error_copy.dart';
import '../../core/network/network_guard.dart';
import '../../core/settings/locale_controller.dart';
import '../../core/widgets/submission_state.dart';

class PasswordResetRequestController extends Notifier<SubmissionState> {
  @override
  SubmissionState build() => const SubmissionIdle();

  Future<void> submit(String identifier) async {
    state = const SubmissionInProgress();
    try {
      await runGuarded(
        ref,
        () => ref.read(authRepositoryProvider).requestPasswordReset(identifier),
      );
      if (!ref.mounted) {
        return;
      }
      state = const SubmissionSuccess();
    } catch (error) {
      if (!ref.mounted) {
        return;
      }
      state = SubmissionFailure(
        userFacingErrorMessage(error, ref.read(appTextProvider)),
      );
    }
  }
}

/// Gone when its screen closes, so the next visit starts with an empty form
/// rather than the last visit's result.
final passwordResetRequestControllerProvider =
    NotifierProvider.autoDispose<
      PasswordResetRequestController,
      SubmissionState
    >(PasswordResetRequestController.new);

class PasswordResetConfirmController extends Notifier<SubmissionState> {
  @override
  SubmissionState build() => const SubmissionIdle();

  Future<void> confirm({
    required String token,
    required String newPassword,
  }) async {
    state = const SubmissionInProgress();
    try {
      await runGuarded(
        ref,
        () => ref
            .read(authRepositoryProvider)
            .confirmPasswordReset(token: token, newPassword: newPassword),
      );
      if (!ref.mounted) {
        return;
      }
      state = const SubmissionSuccess();
    } catch (error) {
      if (!ref.mounted) {
        return;
      }
      state = SubmissionFailure(
        userFacingErrorMessage(error, ref.read(appTextProvider)),
      );
    }
  }
}

final passwordResetConfirmControllerProvider =
    NotifierProvider.autoDispose<
      PasswordResetConfirmController,
      SubmissionState
    >(PasswordResetConfirmController.new);
