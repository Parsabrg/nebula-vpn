import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nebula_mobile/core/history/connection_history.dart';
import 'package:nebula_mobile/core/servers/server_repository.dart';
import 'package:nebula_mobile/core/storage/storage_providers.dart';
import 'package:nebula_mobile/core/theme/nebula_theme.dart';
import 'package:nebula_mobile/core/tunnel/tunnel_traffic.dart';
import 'package:nebula_mobile/features/connect/tunnel_traffic_provider.dart';
import 'package:nebula_mobile/features/devices/devices_controller.dart';
import 'package:nebula_mobile/features/devices/devices_state.dart';
import 'package:nebula_mobile/features/history/history_controller.dart';
import 'package:nebula_mobile/features/history/history_screen.dart';
import 'package:nebula_mobile/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Controller extends DevicesController {
  _Controller(this.first);
  final DevicesState first;

  @override
  DevicesState build() => first;

  void go(DevicesState next) => state = next;
}

const XrayClientResult _client = XrayClientResult(
  clientId: 'c',
  uuid: 'u',
  serverAddress: 'server.example',
  port: 443,
  sni: 'server.example',
  transport: 'hysteria',
  transportSecurity: 'tls',
  adBlock: false,
);

final DateTime _up = DateTime(2026, 12, 29, 18);

DevicesState _connected({DateTime? at}) => DevicesState.initial.copyWith(
  tunnelEstablished: true,
  isSubmitting: false,
  tunnelEstablishedAt: () => at ?? _up,
  connectedServerCode: () => 'de',
  activeProfileCode: () => 'hy2',
  xrayClient: () => _client,
);

TunnelTraffic _read(int rx, int tx) => TunnelTraffic(rxBytes: rx, txBytes: tx);

ConnectionHistory _opened(ConnectionHistory h, DateTime at) =>
    h.opened(start: at, now: at, server: 'de', protocol: 'Hysteria2');

void main() {
  group('the record', () {
    test('adds what is new, also after the engine counted from zero', () {
      ConnectionHistory h = _opened(const ConnectionHistory(), _up);
      h = h.read(_read(1000, 100), _up).read(_read(1500, 150), _up);
      h = h.read(_read(200, 20), _up);
      expect(h.sessions.single.rxBytes, 1700);
      expect(h.sessions.single.txBytes, 170);
      expect(h.days['2026-12-29'], (rx: 1700, tx: 170));
    });

    test('data after midnight is the next day\'s', () {
      ConnectionHistory h = _opened(const ConnectionHistory(), _up);
      h = h
          .read(_read(100, 0), DateTime(2026, 12, 29, 23, 59))
          .read(_read(150, 0), DateTime(2026, 12, 30, 0, 1));
      expect(h.days['2026-12-29']!.rx, 100);
      expect(h.days['2026-12-30']!.rx, 50);
      expect(h.sessions.single.rxBytes, 150);
    });

    test('goes on after the app was opened again, by its start', () {
      ConnectionHistory h = _opened(
        const ConnectionHistory(),
        _up,
      ).read(_read(100, 0), _up);
      h = ConnectionHistory.decode(h.encode());
      h = _opened(h, _up.add(const Duration(milliseconds: 900)));
      expect(h.sessions, hasLength(1));
      expect(h.read(_read(130, 0), _up).sessions.single.rxBytes, 130);
      // Another one is another entry; the first keeps an unknown end.
      h = _opened(h, _up.add(const Duration(hours: 1)));
      expect(h.sessions, hasLength(2));
      expect(h.sessions.last.end, isNull);
    });

    test('keeps the newest, and survives a damaged file', () {
      ConnectionHistory h = const ConnectionHistory();
      for (int i = 0; i < 120; i++) {
        final DateTime at = DateTime(2026, 1, 1 + i);
        h = _opened(h, at).read(_read(1, 1), at);
      }
      expect(h.sessions, hasLength(ConnectionHistory.sessionsKept));
      expect(h.days, hasLength(ConnectionHistory.daysKept));
      expect(h.days.containsKey('2026-01-01'), isFalse);
      expect(h.sessions.first.start, DateTime(2026, 1, 120));
      expect(ConnectionHistory.decode('{"s":[[1]]').sessions, isEmpty);
    });
  });

  group('following the connection', () {
    late SharedPreferences prefs;
    late ProviderContainer container;
    late _Controller devices;

    Future<void> start(DevicesState first, {bool on = true}) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        if (on) HistoryController.onKey: true,
      });
      prefs = await SharedPreferences.getInstance();
      devices = _Controller(first);
      container = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          devicesControllerProvider.overrideWith(() => devices),
          tunnelTrafficProvider.overrideWith(
            (Ref ref) => Stream<TunnelTraffic?>.value(_read(500, 50)),
          ),
        ],
      )..listen(historyProvider, (_, _) {});
      addTearDown(container.dispose);
      container.read(devicesControllerProvider);
      await pumpEventQueue();
    }

    HistorySession top() => container.read(historyProvider)!.sessions.first;

    testWidgets('off writes nothing', (WidgetTester tester) async {
      await tester.runAsync(() async {
        await start(DevicesState.initial, on: false);
        devices.go(_connected());
        await pumpEventQueue();
        devices.go(DevicesState.initial);
        await pumpEventQueue();
        expect(container.read(historyProvider), isNull);
        expect(prefs.getKeys(), isEmpty);
      });
    });

    testWidgets('each ending is told apart', (WidgetTester tester) async {
      await tester.runAsync(() async {
        await start(DevicesState.initial);
        Future<HistoryEnd?> end(List<DevicesState> steps) async {
          for (final DevicesState s in <DevicesState>[_connected(), ...steps]) {
            devices.go(s);
            await pumpEventQueue();
          }
          return top().end;
        }

        final DevicesState busy = _connected().copyWith(isSubmitting: true);
        const DevicesState off = DevicesState.initial;
        expect(await end(<DevicesState>[busy, off]), HistoryEnd.you);
        expect(top().rxBytes, 500);
        expect(
          await end(<DevicesState>[
            busy,
            off.copyWith(isSubmitting: true),
            off,
          ]),
          HistoryEnd.changed,
        );
        // A setting: ended, then connecting again at once.
        expect(
          await end(<DevicesState>[
            busy,
            off,
            off.copyWith(isSubmitting: true),
          ]),
          HistoryEnd.changed,
        );
        // Another server chosen.
        final DevicesState other = off.copyWith(selectedServerCode: () => 'nl');
        expect(await end(<DevicesState>[busy, other]), HistoryEnd.changed);
        expect(await end(<DevicesState>[off]), HistoryEnd.outside);
        final DevicesState failed = off.copyWith(
          actionErrorMessage: () => 'It stopped.',
        );
        expect(await end(<DevicesState>[failed]), HistoryEnd.lost);
        // Ended as if asked to, the reason a moment later.
        expect(await end(<DevicesState>[busy, off, failed]), HistoryEnd.lost);
        expect(
          await end(<DevicesState>[off.copyWith(internetBlocked: true)]),
          HistoryEnd.lost,
        );
        expect(
          await end(<DevicesState>[
            _connected().copyWith(stall: () => TunnelStall.silent),
            _connected(),
            busy,
            off,
          ]),
          HistoryEnd.you,
        );
        expect(top().stalls, 1);
      });
    });

    testWidgets('one still being chosen is not an entry', (
      WidgetTester tester,
    ) async {
      await tester.runAsync(() async {
        await start(DevicesState.initial);
        devices.go(_connected().copyWith(isSubmitting: true));
        await pumpEventQueue();
        expect(container.read(historyProvider)!.sessions, isEmpty);
      });
    });

    testWidgets('one already up is found; turning it off deletes all', (
      WidgetTester tester,
    ) async {
      await tester.runAsync(() async {
        await start(_connected());
        expect(top().rxBytes, 500);
        expect(prefs.getString(HistoryController.key), contains('de'));
        await container.read(historyProvider.notifier).setOn(on: false);
        await pumpEventQueue();
        expect(container.read(historyProvider), isNull);
        expect(prefs.getKeys(), isEmpty);
      });
    });

    testWidgets('the screen: off by default, asks before it deletes', (
      WidgetTester tester,
    ) async {
      await tester.runAsync(() => start(DevicesState.initial, on: false));
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: NebulaTheme.light(),
            localizationsDelegates: AppText.localizationsDelegates,
            supportedLocales: AppText.supportedLocales,
            home: const HistoryScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Today'), findsNothing);
      await tester.tap(find.text('Keep history'));
      await tester.pumpAndSettle();
      expect(find.text('No connections yet.'), findsOneWidget);
      devices.go(_connected());
      await tester.pumpAndSettle();
      expect(find.textContaining('Connected now'), findsOneWidget);
      devices.go(DevicesState.initial);
      await tester.pumpAndSettle();
      expect(find.textContaining('Stopped outside the app'), findsOneWidget);
      await tester.tap(find.text('Keep history'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Today'), findsOneWidget);
      await tester.tap(find.text('Keep history'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Clear').last);
      await tester.pumpAndSettle();
      expect(find.text('Today'), findsNothing);
      expect(prefs.getKeys(), isEmpty);
    });
  });
}
