import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nebula_mobile/core/settings/advanced_settings_controller.dart';
import 'package:nebula_mobile/core/storage/storage_providers.dart';
import 'package:nebula_mobile/core/warp/warp_settings.dart';
import 'package:nebula_mobile/core/warp/warp_xray.dart';
import 'package:nebula_mobile/features/devices/devices_controller.dart';
import 'package:nebula_mobile/features/devices/devices_state.dart';
import 'package:nebula_mobile/features/settings/warp_test_screen.dart';
import 'package:nebula_mobile/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Devices extends DevicesController {
  final List<WarpRoute> tried = <WarpRoute>[];

  @override
  DevicesState build() => DevicesState.initial;

  @override
  Future<({bool up, bool stalled, String? sni, T? measured})?> tryWarpRoute<T>(
    String deviceId,
    WarpRoute route,
    Future<T> Function() measure,
  ) async {
    tried.add(route);
    return switch (route) {
      WarpRoute.aetherHttp3 => (
        up: true,
        stalled: false,
        sni: 'a.example.com',
        measured: await measure(),
      ),
      WarpRoute.aetherHttp2 => (
        up: false,
        stalled: true,
        sni: null,
        measured: null,
      ),
      _ => (up: false, stalled: false, sni: null, measured: null),
    };
  }
}

void main() {
  testWidgets('shows what carries data and uses the one tapped', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final SharedPreferences preferences = await SharedPreferences.getInstance();
    final _Devices devices = _Devices();
    final ProviderContainer container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(preferences),
        devicesControllerProvider.overrideWith(() => devices),
        warpIdentityReaderProvider.overrideWithValue((_) async => null),
        warpSpeedProvider.overrideWithValue(
          () async => (downloadMbps: 12.0, uploadMbps: 3.4),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(deviceIdStoreProvider).write('free');
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          localizationsDelegates: AppText.localizationsDelegates,
          supportedLocales: AppText.supportedLocales,
          home: WarpTestScreen(),
        ),
      ),
    );
    await tester.tap(find.text('Start test'));
    await tester.pumpAndSettle();

    // Xray's needs keys, and there are none.
    expect(devices.tried, <WarpRoute>[
      WarpRoute.aetherHttp2,
      WarpRoute.aetherHttp3,
      WarpRoute.aetherWireguard,
    ]);
    expect(find.text('\u2193 12  \u2191 3.4 Mbit/s'), findsOneWidget);
    expect(
      find.text('Connected, but data did not get through'),
      findsOneWidget,
    );
    expect(find.text('Did not connect'), findsOneWidget);

    await tester.tap(find.text('WireGuard'));
    await tester.pumpAndSettle();
    WarpSettings warp() =>
        container.read(advancedSettingsControllerProvider).warp;
    expect(warp(), WarpSettings.defaults);

    await tester.tap(find.text('HTTP/3'));
    await tester.pumpAndSettle();
    expect(
      (warp().auto, warp().engine, warp().transport, warp().masqueSni),
      (false, WarpEngine.aether, WarpTransport.http3, 'a.example.com'),
    );
  });
}
