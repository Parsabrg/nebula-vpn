import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nebula_mobile/core/settings/advanced_settings_controller.dart';
import 'package:nebula_mobile/core/storage/storage_providers.dart';
import 'package:nebula_mobile/features/settings/settings_sections.dart';
import 'package:nebula_mobile/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('a mistyped DNS server is said, and a list is kept', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final SharedPreferences preferences = await SharedPreferences.getInstance();
    final ProviderContainer container = ProviderContainer(
      overrides: [sharedPreferencesProvider.overrideWithValue(preferences)],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: AppText.localizationsDelegates,
          supportedLocales: AppText.supportedLocales,
          home: Scaffold(
            body: Consumer(
              builder: (_, WidgetRef ref, _) => DnsServersRow(
                servers: ref
                    .watch(advancedSettingsControllerProvider)
                    .dnsServers,
                controller: ref.read(
                  advancedSettingsControllerProvider.notifier,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byType(DnsServersRow));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), '1.1.1');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(
      find.text('Only IPv4 addresses work here, such as 9.9.9.9.'),
      findsOneWidget,
    );

    await tester.enterText(find.byType(EditableText), '1.1.1.1\u060C 9.9.9.9');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.byType(EditableText), findsNothing);
    expect(
      container.read(advancedSettingsControllerProvider).dnsServers,
      <String>['1.1.1.1', '9.9.9.9'],
    );
  });
}
