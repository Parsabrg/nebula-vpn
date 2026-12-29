import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nebula_mobile/core/account/account_repository.dart';
import 'package:nebula_mobile/core/network/api_exception.dart';
import 'package:nebula_mobile/core/storage/storage_providers.dart';
import 'package:nebula_mobile/core/widgets/nebula/nebula_controls.dart';
import 'package:nebula_mobile/features/connect/data_limit_notice.dart';
import 'package:nebula_mobile/features/devices/devices_controller.dart';
import 'package:nebula_mobile/features/devices/devices_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/account/fake_account_repository.dart';
import '../../support/localised_app.dart';

const int _gib = 1024 * 1024 * 1024;
const String _spent =
    'Data limit reached. Ask your administrator for more data.';

class _Devices extends DevicesController {
  _Devices(this.error);

  final String? error;

  @override
  DevicesState build() =>
      DevicesState.initial.copyWith(actionErrorMessage: () => error);
}

Future<FakeAccountRepository> _pump(
  WidgetTester tester, {
  required int used,
  int? quota,
  Object? failure,
  String? connectError,
  Duration? endsIn,
}) async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final SharedPreferences preferences = await SharedPreferences.getInstance();
  final FakeAccountRepository repository = FakeAccountRepository()
    ..accountError = failure
    ..account = AccountSummary(
      email: 'owner@example.org',
      state: 'active',
      deviceLimit: 5,
      devicesInUse: 1,
      usedBytes: used,
      quotaBytes: quota,
      expiresAt: endsIn == null ? null : DateTime.now().add(endsIn),
      remainingBytes: quota == null ? null : (quota - used).clamp(0, quota),
    );
  await tester.pumpWidget(
    ProviderScope(
      key: UniqueKey(),
      overrides: <Override>[
        sharedPreferencesProvider.overrideWithValue(preferences),
        accountRepositoryProvider.overrideWithValue(repository),
        devicesControllerProvider.overrideWith(() => _Devices(connectError)),
      ],
      child: localisedApp(const DataLimitNotice()),
    ),
  );
  await tester.pumpAndSettle();
  return repository;
}

void main() {
  testWidgets('says nothing with plenty left, no limit, or no answer', (
    WidgetTester tester,
  ) async {
    await _pump(tester, used: 7 * _gib, quota: 10 * _gib);
    expect(find.byType(NebulaNotice), findsNothing);
    await _pump(tester, used: 900 * _gib);
    expect(find.byType(NebulaNotice), findsNothing);
    await _pump(
      tester,
      used: 9 * _gib,
      quota: 10 * _gib,
      failure: const NebulaConnectivityException('offline'),
    );
    expect(find.byType(NebulaNotice), findsNothing);
  });

  testWidgets('says how much is left from 80% on', (WidgetTester tester) async {
    await _pump(tester, used: 8 * _gib, quota: 10 * _gib);
    expect(
      find.textContaining(RegExp(r'Running low on data: 2(\.0)? GB of 10')),
      findsOneWidget,
    );
  });

  testWidgets('says it is used up, once', (WidgetTester tester) async {
    await _pump(tester, used: 11 * _gib, quota: 10 * _gib);
    expect(find.text(_spent), findsOneWidget);
    // Connect already says it after a refused connect.
    await _pump(
      tester,
      used: 11 * _gib,
      quota: 10 * _gib,
      connectError: _spent,
    );
    expect(find.byType(NebulaNotice), findsNothing);
  });

  testWidgets('says that access ends from three days before', (
    WidgetTester tester,
  ) async {
    await _pump(tester, used: 0, endsIn: const Duration(days: 4));
    expect(find.byType(NebulaNotice), findsNothing);
    await _pump(tester, used: 0, endsIn: const Duration(days: 2));
    expect(find.textContaining('Your access ends on'), findsOneWidget);
    await _pump(tester, used: 0, endsIn: const Duration(minutes: -1));
    expect(find.textContaining('access has ended'), findsOneWidget);
    // Data and time can both run out.
    await _pump(
      tester,
      used: 9 * _gib,
      quota: 10 * _gib,
      endsIn: const Duration(days: 1),
    );
    expect(find.byType(NebulaNotice), findsNWidgets(2));
  });

  testWidgets('asks again every ten minutes, not more', (
    WidgetTester tester,
  ) async {
    final FakeAccountRepository repository = await _pump(
      tester,
      used: 1,
      quota: 10 * _gib,
    );
    final int first = repository.fetchAccountCalls;
    await tester.pump(const Duration(minutes: 9));
    expect(repository.fetchAccountCalls, first);
    await tester.pump(const Duration(minutes: 1));
    expect(repository.fetchAccountCalls, first + 1);
  });
}
