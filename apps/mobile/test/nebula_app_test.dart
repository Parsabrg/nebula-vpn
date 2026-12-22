import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/auth/auth_notifier.dart';
import 'package:nebula_mobile/core/auth/auth_state.dart';
import 'package:nebula_mobile/core/free/free_mode.dart';
import 'package:nebula_mobile/core/storage/secure_token_store.dart';
import 'package:nebula_mobile/core/storage/storage_providers.dart';
import 'package:nebula_mobile/core/updates/update_check.dart';
import 'package:nebula_mobile/features/devices/devices_controller.dart';
import 'package:nebula_mobile/features/devices/devices_state.dart';
import 'package:nebula_mobile/features/splash/splash_screen.dart';
import 'package:nebula_mobile/src/nebula_app.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Counts the tunnel being stopped. Never the real one: it would act on a VPN
/// running on the machine the tests run on.
class _Devices extends DevicesController {
  int ended = 0;

  @override
  DevicesState build() => DevicesState.initial;

  @override
  Future<void> endAfterSessionLost() async => ended++;
}

class _Auth extends AuthNotifier {
  @override
  AuthState build() => const AuthAuthenticating();

  void emit(AuthState next) => state = next;
}

class _Free extends FreeModeNotifier {
  @override
  bool build() => true;
}

Future<({_Devices devices, _Auth auth})> _pumpApp(
  WidgetTester tester, {
  List<Override> extra = const <Override>[],
}) async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final SharedPreferences preferences = await SharedPreferences.getInstance();
  final _Devices devices = _Devices();
  final _Auth auth = _Auth();
  await tester.pumpWidget(
    ProviderScope(
      overrides: <Override>[
        sharedPreferencesProvider.overrideWithValue(preferences),
        secureTokenStoreProvider.overrideWithValue(InMemorySecureTokenStore()),
        devicesControllerProvider.overrideWith(() => devices),
        authNotifierProvider.overrideWith(() => auth),
        // Home asks for a newer release over the network.
        availableUpdateProvider.overrideWith((_) async => null),
        ...extra,
      ],
      child: const NebulaApp(),
    ),
  );
  await tester.pump();
  return (devices: devices, auth: auth);
}

void main() {
  testWidgets('boots to the splash screen while auth state resolves', (
    WidgetTester tester,
  ) async {
    // The smoke test that theming, routing and auth state wired together do
    // not crash on the first frame; each auth state is covered by
    // `test/core/routing/app_router_test.dart`.
    final app = await _pumpApp(tester);

    expect(find.byType(SplashScreen), findsOneWidget);
    expect(app.devices.ended, 0);
  });

  testWidgets('a session found over at start stops the tunnel, with Home '
      'never shown', (WidgetTester tester) async {
    final app = await _pumpApp(tester);

    app.auth.emit(const AuthSessionExpired());
    await tester.pump();

    expect(app.devices.ended, 1);
  });

  testWidgets('a server that cannot be reached does not', (
    WidgetTester tester,
  ) async {
    final app = await _pumpApp(tester);

    app.auth.emit(const AuthUnreachable());

    expect(app.devices.ended, 0);
  });

  testWidgets('nor does having no session in free mode', (
    WidgetTester tester,
  ) async {
    final app = await _pumpApp(
      tester,
      extra: <Override>[freeModeProvider.overrideWith(_Free.new)],
    );

    app.auth.emit(const AuthUnauthenticated());

    expect(app.devices.ended, 0);
  });
}
