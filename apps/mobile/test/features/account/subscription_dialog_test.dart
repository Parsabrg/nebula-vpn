import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/features/account/subscription_dialog.dart';

import '../../core/account/fake_account_repository.dart';
import '../../support/localised_app.dart';

const String _key = 'nebula.subscription_link.a@example.org';

Future<FakeAccountRepository> _pump(WidgetTester tester) async {
  final FakeAccountRepository repository = FakeAccountRepository()
    ..subscriptionLink = 'https://api.example.org/v1/sub/new';
  await tester.pumpWidget(
    localisedApp(
      SubscriptionDialog(
        repository: repository,
        storage: const FlutterSecureStorage(),
        storageKey: _key,
      ),
    ),
  );
  await tester.pumpAndSettle();
  return repository;
}

void main() {
  // Opening the dialog again used to make a new link, which stopped the one
  // already added in other apps: their next refresh then failed.
  testWidgets('shows the link made before instead of making one', (
    WidgetTester tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues(<String, String>{
      _key: 'https://api.example.org/v1/sub/kept',
    });
    await _pump(tester);
    expect(find.text('https://api.example.org/v1/sub/kept'), findsOneWidget);
    expect(find.text('https://api.example.org/v1/sub/new'), findsNothing);
  });

  testWidgets('a new link is asked for, warned about, then kept', (
    WidgetTester tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues(<String, String>{
      _key: 'https://api.example.org/v1/sub/kept',
    });
    await _pump(tester);
    await tester.tap(find.text('New link').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('A new link stops this one'), findsOneWidget);
    await tester.tap(find.text('New link').last);
    await tester.pumpAndSettle();
    expect(find.text('https://api.example.org/v1/sub/new'), findsOneWidget);
    expect(
      await const FlutterSecureStorage().read(key: _key),
      'https://api.example.org/v1/sub/new',
    );
  });
}
