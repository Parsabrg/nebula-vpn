import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nebula_mobile/core/auth/auth_notifier.dart';
import 'package:nebula_mobile/core/auth/auth_repository.dart';
import 'package:nebula_mobile/core/auth/auth_state.dart';
import 'package:nebula_mobile/core/auth/token_pair.dart';
import 'package:nebula_mobile/core/network/api_exception.dart';
import 'package:nebula_mobile/core/routing/route_paths.dart';
import 'package:nebula_mobile/core/storage/device_id_store.dart';
import 'package:nebula_mobile/core/storage/secure_token_store.dart';
import 'package:nebula_mobile/core/storage/storage_providers.dart';
import 'package:nebula_mobile/core/widgets/password_field.dart';
import 'package:nebula_mobile/features/account_request/account_request_screen.dart';
import 'package:nebula_mobile/features/auth/sign_in_screen.dart';
import 'package:nebula_mobile/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/auth/fake_auth_repository.dart';

Widget _harness(
  FakeAuthRepository repository, {
  List<Override> extra = const <Override>[],
}) {
  final GoRouter router = GoRouter(
    initialLocation: RoutePaths.signIn,
    routes: <RouteBase>[
      GoRoute(
        path: RoutePaths.signIn,
        builder: (BuildContext context, GoRouterState state) =>
            const SignInScreen(),
      ),
      GoRoute(
        path: RoutePaths.accountRequest,
        builder: (BuildContext context, GoRouterState state) =>
            const AccountRequestScreen(),
      ),
      GoRoute(
        path: RoutePaths.passwordReset,
        builder: (BuildContext context, GoRouterState state) =>
            const Scaffold(body: Text('reset placeholder')),
      ),
      GoRoute(
        path: RoutePaths.activate,
        builder: (BuildContext context, GoRouterState state) =>
            const Scaffold(body: Text('activate placeholder')),
      ),
    ],
  );

  return ProviderScope(
    overrides: <Override>[
      authRepositoryProvider.overrideWithValue(repository),
      secureTokenStoreProvider.overrideWithValue(InMemorySecureTokenStore()),
      deviceIdStoreProvider.overrideWithValue(InMemoryDeviceIdStore()),
      ...extra,
    ],
    child: MaterialApp.router(
      routerConfig: router,
      localizationsDelegates: AppText.localizationsDelegates,
      supportedLocales: AppText.supportedLocales,
    ),
  );
}

void main() {
  testWidgets('the password visibility toggle has an accessible label', (
    WidgetTester tester,
  ) async {
    await tester.pumpWidget(_harness(FakeAuthRepository()));

    // The icon shows the state: crossed out while the password is hidden.
    expect(find.bySemanticsLabel('Show password'), findsOneWidget);
    expect(find.byIcon(Icons.visibility_off_outlined), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('Show password'));
    await tester.pump();

    expect(find.bySemanticsLabel('Hide password'), findsOneWidget);
    expect(find.byIcon(Icons.visibility_outlined), findsOneWidget);
  });

  testWidgets('rejects an empty submission without calling the API', (
    WidgetTester tester,
  ) async {
    final FakeAuthRepository repository = FakeAuthRepository();
    await tester.pumpWidget(_harness(repository));

    await tester.tap(find.widgetWithText(FilledButton, 'Continue'));
    await tester.pump();

    expect(find.text('Enter your email or username'), findsOneWidget);
    expect(repository.loginCalls, 0);
  });

  testWidgets('sign-in offers a way to reach activation', (
    WidgetTester tester,
  ) async {
    // The activation route existed and was registered, but nothing navigated
    // to it, so an approved user holding an activation code was stranded on a
    // form asking for a password they had never been able to set.
    await tester.pumpWidget(_harness(FakeAuthRepository()));

    await tester.ensureVisible(find.text('I have a code'));
    await tester.tap(find.text('I have a code'));
    await tester.pumpAndSettle();

    expect(find.text('activate placeholder'), findsOneWidget);
  });

  testWidgets('the request screen has a way back to sign-in', (
    WidgetTester tester,
  ) async {
    // Seen on a phone: sign-in replaced itself with the request screen, which
    // then had no back arrow and nothing behind it to go back to.
    await tester.pumpWidget(_harness(FakeAuthRepository()));

    await tester.tap(find.text('Ask for an account'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();

    expect(find.byType(SignInScreen), findsOneWidget);
  });

  testWidgets('a sent request leads on to the activation code', (
    WidgetTester tester,
  ) async {
    // The sent state was an icon and a sentence with no way off it. What
    // comes next is the activation code the email carries.
    await tester.pumpWidget(_harness(FakeAuthRepository()));
    await tester.tap(find.text('Ask for an account'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(TextFormField).first,
      'user@example.com',
    );
    await tester.tap(find.widgetWithText(FilledButton, 'Send request'));
    await tester.pumpAndSettle();

    expect(find.text('Back to sign in'), findsOneWidget);
    await tester.tap(find.text('I have a code'));
    await tester.pumpAndSettle();

    expect(find.text('activate placeholder'), findsOneWidget);
  });

  group('the password manager', () {
    // 2026-10-31: it was never told a sign-in had finished, so it offered to
    // save once by chance and never to update a changed password.
    Future<_SignInOnly> signIn(WidgetTester tester, {Object? refusal}) async {
      final _SignInOnly notifier = _SignInOnly(refusal);
      // The error message reads the chosen language from preferences.
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final SharedPreferences preferences =
          await SharedPreferences.getInstance();
      await tester.pumpWidget(
        _harness(
          FakeAuthRepository(),
          extra: <Override>[
            authNotifierProvider.overrideWith(() => notifier),
            sharedPreferencesProvider.overrideWithValue(preferences),
          ],
        ),
      );
      await tester.enterText(find.byType(TextFormField).first, 'someone');
      await tester.enterText(
        find.descendant(
          of: find.byType(PasswordField),
          matching: find.byType(EditableText),
        ),
        'a password',
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Continue'));
      await tester.pump();
      // As in the app: signed in, the screen is gone while the account is
      // still loading, and only then does login() return.
      await tester.pumpWidget(const SizedBox());
      notifier.account.complete();
      await tester.pumpAndSettle();
      return notifier;
    }

    // Flutter's test text input records what the screen sends the platform.
    // The first word decides: a cancel (the screen closing) before the save
    // leaves the password manager with nothing to save.
    bool savedPassword(WidgetTester tester) =>
        tester.testTextInput.log
            .where(
              (MethodCall call) =>
                  call.method == 'TextInput.finishAutofillContext',
            )
            .firstOrNull
            ?.arguments ==
        true;

    testWidgets('is asked to save after a successful sign-in', (
      WidgetTester tester,
    ) async {
      final _SignInOnly notifier = await signIn(tester);

      expect(notifier.calls, 1);
      expect(savedPassword(tester), isTrue);
    });

    testWidgets('is never asked to save a password that was refused', (
      WidgetTester tester,
    ) async {
      final _SignInOnly notifier = await signIn(
        tester,
        refusal: const NebulaApiException(
          statusCode: 401,
          detail: 'Authentication was not accepted',
        ),
      );

      expect(notifier.calls, 1);
      expect(savedPassword(tester), isFalse);
    });
  });
}

/// Only the sign-in step, succeeding or refused: what the screen does after
/// it, without the rest of the app starting up behind it.
class _SignInOnly extends AuthNotifier {
  _SignInOnly(this.refusal);

  final Object? refusal;
  int calls = 0;

  /// What login() still waits for once the sign-in is accepted.
  final Completer<void> account = Completer<void>();

  @override
  AuthState build() => const AuthUnauthenticated();

  @override
  Future<void> login({
    required String identifier,
    required String password,
    required String deviceName,
    required DevicePlatform platform,
    required String clientVersion,
  }) async {
    calls++;
    final Object? error = refusal;
    if (error != null) {
      throw error;
    }
    state = const AuthAuthenticated(
      tokens: TokenPair(
        accessToken: 'a',
        refreshToken: 'r',
        expiresIn: Duration(minutes: 15),
      ),
    );
    await account.future;
  }
}
