import 'dart:convert';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nebula_mobile/core/backup/settings_backup.dart';
import 'package:nebula_mobile/core/free/free_mode.dart';
import 'package:nebula_mobile/core/free/subscriptions.dart';
import 'package:nebula_mobile/core/settings/advanced_settings_controller.dart';
import 'package:nebula_mobile/core/storage/storage_providers.dart';
import 'package:nebula_mobile/core/theme/nebula_theme.dart';
import 'package:nebula_mobile/core/wireguard/tunnel_controller.dart';
import 'package:nebula_mobile/features/free/free_mode_screen.dart';
import 'package:nebula_mobile/features/settings/backup_screen.dart';
import 'package:nebula_mobile/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../devices/fake_tunnel_controller.dart';

const String _password = 'correct horse';
const String _here = 'trojan://secret@a.example.com:443#Here';
const String _there = 'trojan://secret@b.example.com:443#There';

void main() {
  late ProviderContainer container;
  late InMemoryFreeLinkStore links;
  Uint8List? saved;

  Future<void> open(WidgetTester tester, {String? file}) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'nebula.block_ads': false,
    });
    final SharedPreferences p = await SharedPreferences.getInstance();
    links = InMemoryFreeLinkStore(<String>[_here]);
    saved = null;
    container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(p),
        storedFreeModeProvider.overrideWithValue(true),
        freeLinkStoreProvider.overrideWithValue(links),
        subscriptionStoreProvider.overrideWithValue(
          InMemorySubscriptionStore(),
        ),
        tunnelControllerProvider.overrideWithValue(FakeTunnelController()),
        pickLinkFileProvider.overrideWithValue(
          () async => file == null
              ? null
              : XFile.fromData(Uint8List.fromList(utf8.encode(file))),
        ),
        saveBackupFileProvider.overrideWithValue((
          String name,
          Uint8List bytes,
        ) async {
          saved = bytes;
          return true;
        }),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: NebulaTheme.dark(),
          localizationsDelegates: AppText.localizationsDelegates,
          supportedLocales: AppText.supportedLocales,
          home: const BackupScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  // The key is made in another isolate, which test time does not wait for.
  Future<void> work(WidgetTester tester) async {
    for (int i = 0; i < 100; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump(const Duration(milliseconds: 100));
      if (find.byType(LinearProgressIndicator).evaluate().isEmpty ||
          find.textContaining('Replace your').evaluate().isNotEmpty) {
        break;
      }
    }
    await tester.pump(const Duration(milliseconds: 500));
  }

  testWidgets('a backup is saved, behind the password typed twice', (
    WidgetTester tester,
  ) async {
    await open(tester);
    await tester.tap(find.text('Save a backup'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'short');
    await tester.enterText(find.byType(TextField).last, 'other');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.textContaining('at least 10'), findsOneWidget);
    expect(find.textContaining('not the same'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, _password);
    await tester.enterText(find.byType(TextField).last, _password);
    await tester.tap(find.text('Save'));
    await tester.pump();
    await work(tester);
    expect(find.text('Backup saved.'), findsOneWidget);
    final BackupContents held = (await tester.runAsync(
      () => openBackup(utf8.decode(saved!), _password),
    ))!;
    expect(held.links, <String>[_here]);
    expect(held.settings['nebula.block_ads'], isFalse);
  });

  testWidgets('restoring asks, replaces settings and adds connections', (
    WidgetTester tester,
  ) async {
    final String file = (await tester.runAsync(
      () => sealBackup((
        settings: <String, Object>{'nebula.block_ads': true},
        links: <String>[_here, _there],
        subscriptions: const <({String url, String? label})>[],
      ), _password),
    ))!;
    await open(tester, file: file);
    await tester.tap(find.text('Restore a backup'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), _password);
    await tester.tap(find.text('Restore'));
    await tester.pump();
    await work(tester);
    expect(await links.read(), <String>[_here]);
    await tester.tap(find.text('Restore').last);
    await tester.pump();
    await work(tester);
    expect(await links.read(), <String>[_here, _there]);
    expect(container.read(advancedSettingsControllerProvider).blockAds, isTrue);
    expect(find.textContaining('Backup restored'), findsOneWidget);
  });
}
