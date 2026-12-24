import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/auth/auth_notifier.dart';
import 'package:nebula_mobile/core/auth/auth_state.dart';
import 'package:nebula_mobile/core/pairing/app_links.dart';
import 'package:nebula_mobile/core/pairing/pairing.dart';
import 'package:nebula_mobile/core/pairing/pairing_providers.dart';
import 'package:nebula_mobile/core/pairing/pairing_store.dart';
import 'package:nebula_mobile/core/storage/secure_token_store.dart';
import 'package:nebula_mobile/core/storage/storage_providers.dart';
import 'package:nebula_mobile/core/updates/update_check.dart';
import 'package:nebula_mobile/core/widgets/nebula/nebula_feedback.dart';
import 'package:nebula_mobile/features/devices/devices_controller.dart';
import 'package:nebula_mobile/features/devices/devices_state.dart';
import 'package:nebula_mobile/src/nebula_app.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _old = '11111111-0b5a-4c9d-8e61-2f4a9b0c1d2e';
const String _new = '7d3c1f2e-0b5a-4c9d-8e61-2f4a9b0c1d2e';

String _link(String deployment) =>
    'nebula://pair?u=https%3A%2F%2Fnew.example.org&d=$deployment&v=1';

class _Devices extends DevicesController {
  int stopped = 0;

  @override
  DevicesState build() => DevicesState.initial;

  @override
  Future<void> endAfterSessionLost() async {}

  @override
  Future<void> disconnectBeforeSignOut() async => stopped++;
}

class _Auth extends AuthNotifier {
  _Auth({this.starting = false});

  /// Still reading the stored session, as at every launch.
  final bool starting;
  int loggedOut = 0;

  @override
  AuthState build() =>
      starting ? const AuthAuthenticating() : const AuthUnauthenticated();

  void started() => state = const AuthUnauthenticated();

  @override
  Future<void> logout() async => loggedOut++;
}

class _Paired extends PairingNotifier {
  @override
  Pairing? build() => const Pairing(
    apiUrl: 'https://old.example.org',
    deploymentId: _old,
    deploymentName: 'Old',
    caCertificatePem: null,
    caSha256: null,
    profiles: <String>[],
  );
}

class _App {
  _App({bool starting = false}) : auth = _Auth(starting: starting);

  final StreamController<String> links = StreamController<String>();
  final List<Uri> fetched = <Uri>[];
  final _Devices devices = _Devices();
  final _Auth auth;
  late ProviderContainer container;

  /// Which deployment the server answers as.
  String answersAs = _new;

  String? get server => container.read(pairingProvider)?.apiUrl;
}

Future<_App> _pump(WidgetTester tester, {bool starting = false}) async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final SharedPreferences preferences = await SharedPreferences.getInstance();
  final _App app = _App(starting: starting);
  app.container = ProviderContainer(
    overrides: <Override>[
      sharedPreferencesProvider.overrideWithValue(preferences),
      secureTokenStoreProvider.overrideWithValue(InMemorySecureTokenStore()),
      pairingStoreProvider.overrideWithValue(InMemoryPairingStore()),
      pairingProvider.overrideWith(_Paired.new),
      devicesControllerProvider.overrideWith(() => app.devices),
      authNotifierProvider.overrideWith(() => app.auth),
      availableUpdateProvider.overrideWith((_) async => null),
      appLinksProvider.overrideWithValue(app.links.stream),
      pairingClientProvider.overrideWithValue(
        PairingClient(
          fetch:
              (Uri origin, {String? trustOnly, bool unverified = false}) async {
                app.fetched.add(origin);
                return <String, Object?>{
                  'version': 1,
                  'deployment_id': app.answersAs,
                  'deployment_name': 'New',
                  'api_url': 'https://new.example.org',
                  'ca_certificate': null,
                  'ca_sha256': null,
                  'profiles': <Object?>[],
                };
              },
        ),
      ),
    ],
  );
  addTearDown(app.container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: app.container,
      child: const NebulaApp(),
    ),
  );
  if (starting) {
    // The splash never settles: its spinner turns.
    await tester.pump(const Duration(seconds: 1));
  } else {
    await tester.pumpAndSettle();
  }
  return app;
}

/// The question's button: the sign-in screen behind it has one as well.
final Finder _continue = find.descendant(
  of: find.byType(NebulaDialog),
  matching: find.text('Continue'),
);

void main() {
  testWidgets('a link that launched the app still asks after the splash', (
    WidgetTester tester,
  ) async {
    final _App app = await _pump(tester, starting: true);
    app.links.add(_link(_new));
    await tester.pump(const Duration(seconds: 1));
    expect(_continue, findsNothing);

    app.auth.started();
    await tester.pumpAndSettle();
    expect(find.textContaining('new.example.org'), findsOneWidget);
    expect(_continue, findsOneWidget);
    expect(app.fetched, isEmpty);
  });

  testWidgets('a tapped link asks first and sends nothing before the answer', (
    WidgetTester tester,
  ) async {
    final _App app = await _pump(tester);
    app.links.add(_link(_new));
    // A page opening links over and over asks once.
    app.links.add(_link(_new));
    await tester.pumpAndSettle();

    expect(find.text('Connect to this server?'), findsOneWidget);
    expect(find.textContaining('new.example.org'), findsOneWidget);
    expect(find.textContaining('leaves the server'), findsOneWidget);
    expect(app.fetched, isEmpty);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(app.fetched, isEmpty);
    expect(app.server, 'https://old.example.org');
    expect(app.auth.loggedOut, 0);
  });

  testWidgets('on a yes it leaves the old server and pairs with the new', (
    WidgetTester tester,
  ) async {
    final _App app = await _pump(tester);
    app.links.add(_link(_new));
    await tester.pumpAndSettle();
    await tester.tap(_continue);
    await tester.pumpAndSettle();

    expect(app.server, 'https://new.example.org');
    expect(app.devices.stopped, 1);
    expect(app.auth.loggedOut, 1);
    expect(find.text('Checking the server…'), findsNothing);
  });

  testWidgets('a server that is not the one named changes nothing', (
    WidgetTester tester,
  ) async {
    final _App app = await _pump(tester);
    app.answersAs = _old;
    app.links.add(_link(_new));
    await tester.pumpAndSettle();
    await tester.tap(_continue);
    await tester.pumpAndSettle();

    expect(find.textContaining("isn't the one this link is for"), findsOne);
    expect(app.server, 'https://old.example.org');
    expect(app.devices.stopped, 0);
    expect(app.auth.loggedOut, 0);
  });

  testWidgets('a link to the server in use asks nothing', (
    WidgetTester tester,
  ) async {
    final _App app = await _pump(tester);
    app.links.add(_link(_old));
    await tester.pumpAndSettle();
    expect(find.text('Connect to this server?'), findsNothing);
    expect(app.fetched, isEmpty);
  });
}
