import 'package:cupertino_ui/cupertino_ui.dart'
    show GlobalCupertinoLocalizations;
import 'package:flutter_localizations/flutter_localizations.dart'
    show GlobalWidgetsLocalizations;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nebula_mobile/core/free/free_mode.dart';
import 'package:nebula_mobile/core/free/subscriptions.dart';
import 'package:nebula_mobile/core/pairing/pairing.dart';
import 'package:nebula_mobile/core/pairing/pairing_providers.dart';
import 'package:nebula_mobile/core/pairing/pairing_store.dart';
import 'package:nebula_mobile/core/routing/route_paths.dart';
import 'package:nebula_mobile/core/storage/secure_token_store.dart';
import 'package:nebula_mobile/core/storage/storage_providers.dart';
import 'package:nebula_mobile/core/theme/nebula_theme.dart';
import 'package:nebula_mobile/features/pairing/pairing_screen.dart';
import 'package:nebula_mobile/features/pairing/qr_scan.dart';
import 'package:nebula_mobile/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _deployment = '7d3c1f2e-0b5a-4c9d-8e61-2f4a9b0c1d2e';

/// Not a real certificate: the pin is the hash of whatever the PEM carries,
/// which is all these tests need.
const String _caPem =
    '-----BEGIN CERTIFICATE-----\nTmVidWxhIHRlc3QgQ0E=\n-----END CERTIFICATE-----';

Map<String, Object?> _record() => <String, Object?>{
  'version': 1,
  'deployment_id': _deployment,
  'deployment_name': 'Home',
  'api_url': 'https://vpn.example.org',
  'ca_certificate': _caPem,
  'ca_sha256': null,
  'profiles': <Object?>['wireguard-native'],
};

class _Harness {
  _Harness(this.preferences);

  final SharedPreferences preferences;
  final InMemoryPairingStore store = InMemoryPairingStore();
  final List<Uri> fetched = <Uri>[];
  final InMemoryFreeLinkStore links = InMemoryFreeLinkStore();
  final InMemorySubscriptionStore subscriptions = InMemorySubscriptionStore();
  final _Fetcher fetcher = _Fetcher();
  String? scanResult;
  int scans = 0;

  List<Override> get overrides => <Override>[
    sharedPreferencesProvider.overrideWithValue(preferences),
    pairingStoreProvider.overrideWithValue(store),
    freeLinkStoreProvider.overrideWithValue(links),
    subscriptionStoreProvider.overrideWithValue(subscriptions),
    subscriptionFetcherProvider.overrideWithValue(fetcher),
    secureTokenStoreProvider.overrideWithValue(InMemorySecureTokenStore()),
    pairingProvider.overrideWith(_Unpaired.new),
    pairingClientProvider.overrideWithValue(
      PairingClient(
        fetch: (Uri origin, {String? trustOnly, bool unverified = false}) {
          fetched.add(origin);
          return Future<Map<String, Object?>>.value(_record());
        },
      ),
    ),
    qrScanProvider.overrideWithValue((BuildContext _) async {
      scans++;
      return scanResult;
    }),
  ];
}

const String _link =
    'vless://7d3c1f2e-0b5a-4c9d-8e61-2f4a9b0c1d2e@203.0.113.7:443'
    '?security=tls&sni=example.com&type=ws&path=%2Fws#Friend';

/// Answers one address with a list of links; any other has none.
class _Fetcher extends SubscriptionFetcher {
  static const String address = 'https://lists.example.net/s/abc';
  final List<String> asked = <String>[];

  @override
  Future<Subscription> refresh(Subscription current, DateTime now) async {
    asked.add(current.url);
    return Subscription(
      url: current.url,
      links: current.url == address ? const <String>[_link] : const <String>[],
    );
  }
}

class _Unpaired extends PairingNotifier {
  @override
  Pairing? build() => null;
}

Future<void> _pump(WidgetTester tester, _Harness harness) {
  final GoRouter router = GoRouter(
    routes: <RouteBase>[
      GoRoute(path: '/', builder: (_, _) => const PairingScreen()),
      GoRoute(
        path: RoutePaths.signIn,
        builder: (_, _) => const Scaffold(body: Text('sign-in screen')),
      ),
    ],
  );
  addTearDown(router.dispose);
  return tester.pumpWidget(
    ProviderScope(
      overrides: harness.overrides,
      child: MaterialApp.router(
        theme: NebulaTheme.dark(),
        locale: const Locale('en'),
        supportedLocales: AppText.supportedLocales,
        localizationsDelegates: const <LocalizationsDelegate<Object>>[
          AppText.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        routerConfig: router,
      ),
    ),
  );
}

void main() {
  late String pin;
  late SharedPreferences preferences;

  setUpAll(() async {
    pin = await caFingerprint(_caPem);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    preferences = await SharedPreferences.getInstance();
  });

  group('on Android', () {
    testWidgets('a scanned code pairs exactly as a pasted link does', (
      WidgetTester tester,
    ) async {
      final _Harness harness = _Harness(
        preferences,
      )..scanResult = 'https://vpn.example.org/pair#v=1&d=$_deployment&ca=$pin';
      await _pump(tester, harness);

      await tester.tap(find.text('Scan QR code'));
      await tester.pumpAndSettle();

      expect(harness.scans, 1);
      expect(harness.fetched.first, Uri.parse('https://vpn.example.org'));
      expect((await harness.store.read())?.deploymentName, 'Home');
      expect(find.text('sign-in screen'), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets('a scanned link with a tampered pin is refused', (
      WidgetTester tester,
    ) async {
      // One hex digit changed: the same check a pasted link gets.
      final String tampered = (pin[0] == 'a' ? 'b' : 'a') + pin.substring(1);
      final _Harness harness = _Harness(preferences)
        ..scanResult =
            'https://vpn.example.org/pair#v=1&d=$_deployment&ca=$tampered';
      await _pump(tester, harness);

      await tester.tap(find.text('Scan QR code'));
      await tester.pumpAndSettle();

      expect(await harness.store.read(), isNull);
      expect(find.text('sign-in screen'), findsNothing);
      expect(
        find.textContaining("certificate doesn't match the link"),
        findsOneWidget,
      );
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets('closing the scanner without a code changes nothing', (
      WidgetTester tester,
    ) async {
      final _Harness harness = _Harness(preferences);
      await _pump(tester, harness);

      await tester.tap(find.text('Scan QR code'));
      await tester.pumpAndSettle();

      expect(harness.scans, 1);
      expect(harness.fetched, isEmpty);
      expect(await harness.store.read(), isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  });

  Future<bool> paste(WidgetTester tester, _Harness harness, String text) async {
    await _pump(tester, harness);
    await tester.enterText(find.byType(TextFormField), text);
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(
      tester.element(find.byType(Scaffold).first),
    ).read(freeModeProvider);
  }

  testWidgets('a connection link is saved and opens the app without a server', (
    WidgetTester tester,
  ) async {
    final _Harness harness = _Harness(preferences);
    expect(await paste(tester, harness, ' $_link '), isTrue);
    expect(await harness.links.read(), <String>[_link]);
    expect(harness.fetched, isEmpty);
    // Connect uses it, not the first of the list (WARP).
    expect(
      preferences.getString('nebula.selected_server_code'),
      LocalServerRepository.importedCode,
    );
  });

  testWidgets('a subscription is saved and is not taken for a server', (
    WidgetTester tester,
  ) async {
    final _Harness harness = _Harness(preferences);
    expect(await paste(tester, harness, _Fetcher.address), isTrue);
    expect(
      (await harness.subscriptions.read()).map((Subscription s) => s.url),
      contains(_Fetcher.address),
    );
    expect(harness.fetched, isEmpty);
    expect(
      preferences.getString('nebula.selected_server_code'),
      LocalServerRepository.subscriptionCode(_Fetcher.address),
    );
  });

  testWidgets("a page of a server's own still pairs with that server", (
    WidgetTester tester,
  ) async {
    final _Harness harness = _Harness(preferences);
    expect(
      await paste(tester, harness, 'https://vpn.example.org/login'),
      isFalse,
    );
    expect(await harness.subscriptions.read(), isEmpty);
    expect((await harness.store.read())?.deploymentName, 'Home');
  });

  testWidgets("a server's address asks no subscription", (
    WidgetTester tester,
  ) async {
    final _Harness harness = _Harness(preferences);
    expect(await paste(tester, harness, 'vpn.example.org'), isFalse);
    expect(harness.fetcher.asked, isEmpty);
    expect((await harness.store.read())?.deploymentName, 'Home');
  });

  testWidgets('a link that cannot be used says so', (
    WidgetTester tester,
  ) async {
    final _Harness harness = _Harness(preferences);
    expect(await paste(tester, harness, 'vless://nonsense'), isFalse);
    expect(find.textContaining('This link cannot be used'), findsOneWidget);
    expect(harness.fetched, isEmpty);
  });

  testWidgets('Windows has no scanner and still pastes', (
    WidgetTester tester,
  ) async {
    await _pump(tester, _Harness(preferences));

    expect(find.text('Scan QR code'), findsNothing);
    expect(find.byType(TextFormField), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
