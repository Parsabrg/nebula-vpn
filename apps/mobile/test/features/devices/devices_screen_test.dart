import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nebula_mobile/core/account/account_repository.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/storage/locale_store.dart';
import 'package:nebula_mobile/core/storage/storage_providers.dart';
import 'package:nebula_mobile/core/widgets/nebula/nebula_controls.dart';
import 'package:nebula_mobile/features/devices/devices_screen.dart';
import 'package:nebula_mobile/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/account/fake_account_repository.dart';
import '../../support/localised_app.dart';

// This screen used to be the connect flow. That moved to features/connect,
// and its states are covered by connect_view_test and connect_screen_test;
// the flow through the controller stays covered by devices_controller_test.
// What is tested here is what this screen became: view and revoke.

const String _thisDeviceId = 'device-this';
const String _otherDeviceId = 'device-other';

AccountDevice _device({
  required String id,
  required String name,
  bool isCurrent = false,
  List<String> serverCodes = const <String>[],
  String platform = 'android',
}) {
  return AccountDevice(
    id: id,
    name: name,
    platform: platform,
    state: 'active',
    clientVersion: '0.1.6',
    registeredAt: DateTime.utc(2026, 9, 2, 10),
    isCurrent: isCurrent,
    serverCodes: serverCodes,
  );
}

FakeAccountRepository _repository({List<AccountDevice>? devices}) {
  final List<AccountDevice> list =
      devices ??
      <AccountDevice>[
        _device(
          id: _thisDeviceId,
          name: 'Pixel 8',
          isCurrent: true,
          serverCodes: <String>['de-fra-1'],
        ),
        _device(
          id: _otherDeviceId,
          name: 'Windows desktop',
          platform: 'windows',
          serverCodes: <String>['nl-ams-1'],
        ),
      ];
  return FakeAccountRepository()
    ..devices = list
    ..account = AccountSummary(
      email: 'owner@example.org',
      username: 'owner',
      state: 'active',
      deviceLimit: 5,
      devicesInUse: list.length,
      usedBytes: 0,
    );
}

Future<void> _pump(
  WidgetTester tester,
  FakeAccountRepository repository,
) async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final SharedPreferences preferences = await SharedPreferences.getInstance();
  await tester.pumpWidget(
    ProviderScope(
      overrides: <Override>[
        accountRepositoryProvider.overrideWithValue(repository),
        sharedPreferencesProvider.overrideWithValue(preferences),
        // A failed load writes its message in the app's language, read from
        // a store that would otherwise reach SharedPreferences.
        localeStoreProvider.overrideWithValue(InMemoryLocaleStore()),
        deviceServersProvider.overrideWith(
          (Ref ref) async => const <AvailableServer>[],
        ),
      ],
      child: localisedApp(const DevicesScreen()),
    ),
  );
  await tester.pumpAndSettle();
}

/// The other device's "..." menu, then Revoke: opens the confirmation.
Future<void> _openRevoke(WidgetTester tester) async {
  await tester.tap(find.byIcon(Icons.more_horiz));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Revoke'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('lists the devices with the count from the same load', (
    WidgetTester tester,
  ) async {
    await _pump(tester, _repository());

    expect(find.text('Pixel 8'), findsOneWidget);
    expect(find.text('Windows desktop'), findsOneWidget);
    expect(find.text('2 / 5'), findsOneWidget);
  });

  testWidgets('marks this device and says where it is set up', (
    WidgetTester tester,
  ) async {
    await _pump(tester, _repository());
    expect(find.textContaining('This device'), findsOneWidget);
  });

  testWidgets('a device with no credential says so, not a server name', (
    WidgetTester tester,
  ) async {
    await _pump(
      tester,
      _repository(
        devices: <AccountDevice>[
          _device(id: _thisDeviceId, name: 'Pixel 8', isCurrent: true),
        ],
      ),
    );
    expect(find.textContaining('no server set up yet'), findsOneWidget);
  });

  testWidgets('only the other device offers Revoke', (
    WidgetTester tester,
  ) async {
    // Revoking the device you are holding would drop your own tunnel, and the
    // API refuses it. The row must not offer an action that cannot succeed.
    await _pump(tester, _repository());
    expect(find.byIcon(Icons.more_horiz), findsOneWidget);
    await _openRevoke(tester);
    expect(find.text('Revoke'), findsWidgets);
  });

  testWidgets('revoking asks first, and cancelling changes nothing', (
    WidgetTester tester,
  ) async {
    final FakeAccountRepository repository = _repository();
    await _pump(tester, repository);

    await _openRevoke(tester);
    expect(find.text('Revoke Windows desktop?'), findsOneWidget);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(repository.revoked, isEmpty);
    expect(find.text('Windows desktop'), findsOneWidget);
  });

  testWidgets('confirming revokes and the count follows the list', (
    WidgetTester tester,
  ) async {
    // The header and the rows come from one load, so they cannot disagree
    // after a revoke -- which is the whole reason one controller owns both.
    final FakeAccountRepository repository = _repository();
    await _pump(tester, repository);

    await _openRevoke(tester);
    await tester.tap(find.text('Revoke').last);
    await tester.pumpAndSettle();

    expect(repository.revoked, <String>[_otherDeviceId]);
    expect(find.text('Windows desktop'), findsNothing);
    expect(find.text('1 / 5'), findsOneWidget);
  });

  testWidgets('a failed load offers a retry rather than an empty list', (
    WidgetTester tester,
  ) async {
    final FakeAccountRepository repository = _repository()
      ..accountError = Exception('offline');
    await _pump(tester, repository);

    expect(find.byType(NebulaNotice), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
  });

  testWidgets('says what revoking actually does', (WidgetTester tester) async {
    await _pump(tester, _repository());
    await _openRevoke(tester);
    expect(
      find.textContaining('signs out on its next refresh'),
      findsOneWidget,
    );
  });

  test('places: server names, relays left out, unknown codes kept', () {
    AvailableServer server(String code, String name) => AvailableServer(
      code: code,
      displayName: name,
      publicHost: 'example.invalid',
      profiles: const <AvailableProfile>[],
    );
    final List<AvailableServer> servers = <AvailableServer>[
      server('study-lab-1', 'germany'),
      server('netherlands', 'netherlands'),
      server('netherlands-via-tehran', 'netherlands via tehran'),
    ];
    expect(
      devicePlaces(
        <String>[
          'study-lab-1',
          'netherlands-via-tehran',
          'netherlands',
          'gone',
        ],
        servers,
        lookupAppText(const Locale('en')),
        'en',
      ),
      <String>['Germany', 'Netherlands', 'gone'],
    );
  });
}
