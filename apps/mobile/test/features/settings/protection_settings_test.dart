import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nebula_mobile/core/app_info.dart';
import 'package:nebula_mobile/core/settings/protection_controller.dart';
import 'package:nebula_mobile/core/storage/protection_preference_store.dart';
import 'package:nebula_mobile/core/storage/storage_providers.dart';
import 'package:nebula_mobile/core/widgets/nebula/nebula_rows.dart';
import 'package:nebula_mobile/core/window/login_item.dart';
import 'package:nebula_mobile/features/settings/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/localised_app.dart';

class _FakeLoginItem implements LoginItem {
  bool on = false;

  @override
  Future<bool> enabled() async => on;

  @override
  Future<void> set({required bool enabled}) async => on = enabled;
}

Future<ProviderContainer> _container({
  ProtectionPreferenceStore? store,
  LoginItem? loginItem,
  ({bool alwaysOn, bool lockdown})? killSwitch,
}) async {
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final SharedPreferences preferences = await SharedPreferences.getInstance();
  return ProviderContainer(
    overrides: <Override>[
      sharedPreferencesProvider.overrideWithValue(preferences),
      if (store != null)
        protectionPreferenceStoreProvider.overrideWithValue(store),
      // The real one asks the registry, or the home directory.
      loginItemProvider.overrideWithValue(loginItem ?? _FakeLoginItem()),
      // A platform channel otherwise; what the tunnel last read from Android.
      androidKillSwitchProvider.overrideWith((Ref ref) async => killSwitch),
    ],
  );
}

Future<void> _pump(
  WidgetTester tester,
  ProviderContainer container, {
  Widget screen = const SettingsScreen(),
}) async {
  // The whole page at once: its rows are built lazily.
  tester.view.physicalSize = const Size(800, 4000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: localisedApp(screen),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('sharing the app says so when Android cannot', (
    WidgetTester tester,
  ) async {
    const MethodChannel channel = MethodChannel(
      'org.nebulavpn/wireguard_tunnel',
    );
    final List<String> calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      MethodCall call,
    ) async {
      calls.add(call.method);
      if (call.method == 'shareApp') {
        throw PlatformException(code: 'share_failed');
      }
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    final ProviderContainer container = await _container();
    addTearDown(container.dispose);
    await _pump(tester, container);

    await tester.tap(find.text('Share the app'));
    await tester.pumpAndSettle();

    expect(calls, contains('shareApp'));
    expect(find.textContaining('could not be shared'), findsOneWidget);
  });

  group('protection preferences', () {
    test('an unset preference reads as the default, not as off', () {
      // getBool returns null for a key never written. Treating that as false
      // would silently ship both protections disabled to every existing
      // install on first upgrade.
      final InMemoryProtectionStore store = InMemoryProtectionStore();
      expect(store.read(), ProtectionPreferences.defaults);
      expect(ProtectionPreferences.defaults.connectOnLaunch, isTrue);
      expect(ProtectionPreferences.defaults.notificationSpeed, isTrue);
      // A tunnel restored before the app runs is checked by nothing: only
      // as somebody's choice.
      expect(ProtectionPreferences.defaults.reconnectAfterRestart, isFalse);
    });

    testWidgets('toggling writes through to the store', (
      WidgetTester tester,
    ) async {
      final InMemoryProtectionStore store = InMemoryProtectionStore();
      final ProviderContainer container = await _container(store: store);
      addTearDown(container.dispose);
      await _pump(tester, container);

      await tester.tap(find.text('Auto-connect'));
      await tester.pumpAndSettle();

      expect(
        container.read(protectionControllerProvider).connectOnLaunch,
        isFalse,
      );
      expect(store.read().connectOnLaunch, isFalse);
      // The other one must not have moved with it.
      expect(store.read().notificationSpeed, isTrue);
    });

    testWidgets('the whole row is the target, not just the switch', (
      WidgetTester tester,
    ) async {
      // A 28px switch in the corner of a row is a poor target; tapping the
      // label is what most people will actually do.
      final InMemoryProtectionStore store = InMemoryProtectionStore();
      final ProviderContainer container = await _container(store: store);
      addTearDown(container.dispose);
      await _pump(tester, container);

      await tester.tap(find.text('In the notification'));
      await tester.pumpAndSettle();

      expect(store.read().notificationSpeed, isFalse);
    });
  });

  group('kill switch', () {
    testWidgets('is a row, not a toggle', (WidgetTester tester) async {
      // Android owns the setting. A switch here would promise a protection
      // this app cannot deliver.
      final ProviderContainer container = await _container();
      addTearDown(container.dispose);
      await _pump(tester, container);

      expect(find.text('Kill switch'), findsOneWidget);
      // With no tunnel up there is nothing that can ask Android.
      expect(find.text('Connect once to see if it is on'), findsOneWidget);
      // No switch in the row itself. Counting every switch on the screen used
      // to stand in for this, and broke each time a toggle was added: the list
      // is built lazily, so rows scrolled past are not there to count.
      final Finder row = find.ancestor(
        of: find.text('Kill switch'),
        matching: find.byType(NebulaRow),
      );
      expect(row, findsOneWidget);
      expect(
        find.descendant(of: row, matching: find.byType(NebulaSwitch)),
        findsNothing,
      );
    });

    testWidgets('says what Android has switched on', (
      WidgetTester tester,
    ) async {
      // It used to say "off" without asking, on a phone with both on.
      for (final (({bool alwaysOn, bool lockdown}) state, String shown)
          in <(({bool alwaysOn, bool lockdown}), String)>[
            (
              (alwaysOn: true, lockdown: true),
              'On: no internet without the VPN',
            ),
            (
              (alwaysOn: true, lockdown: false),
              'Not blocking yet: only Always-on is on',
            ),
            (
              (alwaysOn: false, lockdown: false),
              'Off: if the VPN drops, apps use your normal connection',
            ),
          ]) {
        final ProviderContainer container = await _container(killSwitch: state);
        await _pump(tester, container);
        expect(find.text(shown), findsOneWidget, reason: '$state');
        await tester.pumpWidget(const SizedBox());
        container.dispose();
      }
    });

    testWidgets('is a toggle of the app on the desktop', (
      WidgetTester tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final ProviderContainer container = await _container();
      addTearDown(container.dispose);
      await _pump(tester, container);
      await tester.ensureVisible(find.text('Kill switch'));
      await tester.pumpAndSettle();

      expect(
        find.textContaining('No internet if the VPN drops'),
        findsOneWidget,
      );
      expect(
        find.text('Off: if the VPN drops, apps use your normal connection'),
        findsNothing,
      );
      await tester.tap(find.text('Kill switch'));
      await tester.pumpAndSettle();
      expect(
        container.read(protectionControllerProvider).blockWhenVpnDrops,
        isTrue,
      );
      debugDefaultTargetPlatformOverride = null;
    });

    testWidgets('the desktop starts at sign-in where Android reconnects', (
      WidgetTester tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final _FakeLoginItem item = _FakeLoginItem();
      final ProviderContainer container = await _container(loginItem: item);
      addTearDown(container.dispose);
      await _pump(tester, container);

      // Android's restart receiver has no desktop counterpart.
      expect(find.text('Auto-reconnect'), findsNothing);
      await tester.tap(find.text('Open when the computer starts'));
      await tester.pumpAndSettle();
      expect(item.on, isTrue);
      // Read back from the system, not assumed.
      expect(container.read(loginItemEnabledProvider).value, isTrue);
      debugDefaultTargetPlatformOverride = null;
    });

    test('a Linux sign-in entry quotes its path', () {
      expect(
        linuxAutostartEntry(r'/home/a b/Nebula$VPN.AppImage'),
        contains(r'Exec="/home/a b/Nebula\$VPN.AppImage"'),
      );
      expect(
        linuxAutostartFile(<String, String>{'HOME': '/home/u'}).path,
        '/home/u/.config/autostart/nebula-vpn.desktop',
      );
      expect(
        linuxAutostartFile(<String, String>{
          'HOME': '/home/u',
          'XDG_CONFIG_HOME': '/cfg',
        }).path,
        '/cfg/autostart/nebula-vpn.desktop',
      );
    });

    testWidgets('explains before sending you to Android', (
      WidgetTester tester,
    ) async {
      final ProviderContainer container = await _container();
      addTearDown(container.dispose);
      await _pump(tester, container);
      // Scrolled wholly into view, not just onto the screen's edge: another
      // row above it left the tap landing off the bottom of the viewport.
      await tester.ensureVisible(find.text('Kill switch'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Kill switch'));
      await tester.pumpAndSettle();

      expect(find.textContaining('Always-on VPN'), findsOneWidget);
      expect(find.text('Open Android VPN settings'), findsOneWidget);

      await tester.tap(find.text('Not now'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Always-on VPN'), findsNothing);
    });
  });

  testWidgets('shows the release version, not a build placeholder', (
    WidgetTester tester,
  ) async {
    final ProviderContainer container = await _container();
    addTearDown(container.dispose);
    await _pump(tester, container);

    expect(find.text('Version'), findsOneWidget);
    // kClientVersion, which app_info_test pins to pubspec.yaml, so it cannot
    // go stale. This used to read a NEBULA_VERSION build define that no
    // build script ever passed, so every shipped APK said "dev".
    expect(find.text(kClientVersion), findsOneWidget);
  });
}
