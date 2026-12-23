import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nebula_mobile/core/account/account_repository.dart';
import 'package:nebula_mobile/core/auth/auth_notifier.dart';
import 'package:nebula_mobile/core/auth/auth_state.dart';
import 'package:nebula_mobile/core/network/api_exception.dart';
import 'package:nebula_mobile/core/platform/password_saver.dart';
import 'package:nebula_mobile/core/storage/storage_providers.dart';
import 'package:nebula_mobile/core/widgets/password_field.dart';
import 'package:nebula_mobile/features/account/account_security_screens.dart';
import 'package:nebula_mobile/features/devices/devices_controller.dart';
import 'package:nebula_mobile/features/devices/devices_state.dart';
import 'package:nebula_mobile/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/account/fake_account_repository.dart';

/// Counts the tunnel being stopped after the account is gone.
class _Devices extends DevicesController {
  int ended = 0;

  @override
  DevicesState build() => DevicesState.initial;

  @override
  Future<void> endAfterSessionLost() async => ended++;
}

/// Counts sign-outs; nothing else of the session machinery runs.
class _Auth extends AuthNotifier {
  int loggedOut = 0;

  @override
  AuthState build() => const AuthUnauthenticated();

  @override
  Future<void> logout() async => loggedOut++;
}

/// A server that answers the deletion only when told to.
class _SlowServer extends FakeAccountRepository {
  final Completer<void> answer = Completer<void>();

  @override
  Future<void> deleteAccount(String password) => answer.future;
}

const NebulaApiException _wrongPassword = NebulaApiException(
  statusCode: 403,
  detail: 'password_not_accepted',
);

Future<void> _pump(
  WidgetTester tester,
  Widget screen, {
  required FakeAccountRepository repository,
  _Devices? devices,
  _Auth? auth,
  Map<String, Object> stored = const <String, Object>{},
}) async {
  SharedPreferences.setMockInitialValues(stored);
  final SharedPreferences preferences = await SharedPreferences.getInstance();
  await tester.pumpWidget(
    ProviderScope(
      overrides: <Override>[
        accountRepositoryProvider.overrideWithValue(repository),
        sharedPreferencesProvider.overrideWithValue(preferences),
        devicesControllerProvider.overrideWith(() => devices ?? _Devices()),
        authNotifierProvider.overrideWith(() => auth ?? _Auth()),
      ],
      child: MaterialApp(
        localizationsDelegates: AppText.localizationsDelegates,
        supportedLocales: AppText.supportedLocales,
        home: screen,
      ),
    ),
  );
}

Finder _passwordBox(int index) => find
    .descendant(
      of: find.byType(PasswordField),
      matching: find.byType(EditableText),
    )
    .at(index);

void main() {
  group('changing the password', () {
    testWidgets('sends the current and the new password', (
      WidgetTester tester,
    ) async {
      final FakeAccountRepository repository = FakeAccountRepository();
      await _pump(tester, const ChangePasswordScreen(), repository: repository);

      await tester.enterText(_passwordBox(0), 'old-password');
      await tester.enterText(_passwordBox(1), 'a-new-password-12');
      await tester.tap(find.widgetWithText(FilledButton, 'Change password'));
      await tester.pumpAndSettle();

      expect(repository.securityCalls, <String>[
        'change:old-password>a-new-password-12',
      ]);
    });

    testWidgets('tells the password manager whose password it is', (
      WidgetTester tester,
    ) async {
      // Without a username it offered to save nothing after a change.
      await _pump(
        tester,
        const ChangePasswordScreen(),
        repository: FakeAccountRepository(),
      );
      await tester.showKeyboard(_passwordBox(0));

      final List<Object?> hints = <Object?>[
        for (final Object? field
            in tester.testTextInput.setClientArgs!['fields'] as List<Object?>)
          ...((field! as Map<String, Object?>)['autofill']!
                  as Map<String, Object?>)['hints']!
              as List<Object?>,
      ];
      expect(
        hints,
        containsAll(<String>['username', 'password', 'newPassword']),
      );
    });

    testWidgets('saves under the name the password was signed in with', (
      WidgetTester tester,
    ) async {
      // Under the account's email instead, Google kept the old password and
      // filed the new one as a second entry.
      await _pump(
        tester,
        const ChangePasswordScreen(),
        repository: FakeAccountRepository(),
        stored: <String, Object>{PasswordSaver.usernameKey: 'ana'},
      );

      expect(
        find.byWidgetPredicate(
          (Widget w) => w is TextField && w.controller?.text == 'ana',
          skipOffstage: false,
        ),
        findsOneWidget,
      );
    });

    testWidgets('a short new password is not sent', (
      WidgetTester tester,
    ) async {
      final FakeAccountRepository repository = FakeAccountRepository();
      await _pump(tester, const ChangePasswordScreen(), repository: repository);

      await tester.enterText(_passwordBox(0), 'old-password');
      await tester.enterText(_passwordBox(1), 'short');
      await tester.tap(find.widgetWithText(FilledButton, 'Change password'));
      await tester.pumpAndSettle();

      expect(repository.securityCalls, isEmpty);
      expect(find.text('Use at least 12 characters'), findsOneWidget);
    });

    testWidgets('a wrong current password says so', (
      WidgetTester tester,
    ) async {
      final FakeAccountRepository repository = FakeAccountRepository()
        ..securityError = _wrongPassword;
      await _pump(tester, const ChangePasswordScreen(), repository: repository);

      await tester.enterText(_passwordBox(0), 'not-it');
      await tester.enterText(_passwordBox(1), 'a-new-password-12');
      await tester.tap(find.widgetWithText(FilledButton, 'Change password'));
      await tester.pumpAndSettle();

      expect(find.text('That is not your password.'), findsOneWidget);
    });
  });

  group('deleting the account', () {
    testWidgets('stops the tunnel and signs out once the server deleted it', (
      WidgetTester tester,
    ) async {
      final FakeAccountRepository repository = FakeAccountRepository();
      final _Devices devices = _Devices();
      final _Auth auth = _Auth();
      await _pump(
        tester,
        const DeleteAccountScreen(),
        repository: repository,
        devices: devices,
        auth: auth,
      );

      expect(find.textContaining('30 days'), findsOneWidget);
      await tester.enterText(_passwordBox(0), 'the-password');
      await tester.tap(find.text('Delete my account'));
      await tester.pumpAndSettle();

      expect(repository.securityCalls, <String>['delete:the-password']);
      expect(devices.ended, 1);
      expect(auth.loggedOut, 1);
      expect(find.text('Your account was deleted.'), findsOneWidget);
    });

    testWidgets('leaving the screen meanwhile still stops and signs out', (
      WidgetTester tester,
    ) async {
      final _SlowServer server = _SlowServer();
      final _Devices devices = _Devices();
      final _Auth auth = _Auth();
      await _pump(
        tester,
        const DeleteAccountScreen(),
        repository: server,
        devices: devices,
        auth: auth,
      );
      await tester.enterText(_passwordBox(0), 'the-password');
      await tester.tap(find.text('Delete my account'));
      await tester.pump();

      unawaited(
        tester
            .state<NavigatorState>(find.byType(Navigator))
            .pushReplacement(
              MaterialPageRoute<void>(builder: (_) => const Scaffold()),
            ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(DeleteAccountScreen), findsNothing);
      server.answer.complete();
      await tester.pumpAndSettle();

      expect(devices.ended, 1);
      expect(auth.loggedOut, 1);
    });

    testWidgets('a wrong password keeps the session and the tunnel', (
      WidgetTester tester,
    ) async {
      final FakeAccountRepository repository = FakeAccountRepository()
        ..securityError = _wrongPassword;
      final _Devices devices = _Devices();
      final _Auth auth = _Auth();
      await _pump(
        tester,
        const DeleteAccountScreen(),
        repository: repository,
        devices: devices,
        auth: auth,
      );

      await tester.enterText(_passwordBox(0), 'not-it');
      await tester.tap(find.text('Delete my account'));
      await tester.pumpAndSettle();

      expect(find.text('That is not your password.'), findsOneWidget);
      expect(devices.ended, 0);
      expect(auth.loggedOut, 0);
    });
  });
}
