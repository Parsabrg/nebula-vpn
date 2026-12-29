import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nebula_mobile/core/settings/advanced_settings_controller.dart';
import 'package:nebula_mobile/core/storage/advanced_settings_store.dart';
import 'package:nebula_mobile/core/storage/storage_providers.dart';
import 'package:nebula_mobile/core/theme/nebula_theme.dart';
import 'package:nebula_mobile/features/settings/bypass_domains_screen.dart';
import 'package:nebula_mobile/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  List<String> entries(List<TrafficRule> rules) => <String>[
    for (final TrafficRule r in rules) r.entry,
  ];

  test('rules survive the trip through text', () {
    const List<TrafficRule> rules = <TrafficRule>[
      TrafficRule(RuleAction.direct, 'example.com'),
      TrafficRule(RuleAction.vpn, '203.0.113.0/24'),
      TrafficRule(RuleAction.vpn, '2001:db8::/32'),
      TrafficRule(RuleAction.block, 'port:6881-6889'),
      TrafficRule(RuleAction.block, TrafficRule.torrents),
    ];
    final ({List<TrafficRule> rules, int unread}) read = TrafficRule.fromText(
      TrafficRule.toText(rules),
      bare: RuleAction.block,
    );
    expect(entries(read.rules), entries(rules));
    expect(read.unread, 0);
  });

  test('a plain list takes the chosen action, and nonsense is counted', () {
    final ({List<TrafficRule> rules, int unread}) read = TrafficRule.fromText(
      '# mine\r\nads.example\r\n\r\nads.example\r\nnot a rule\r\n'
      'direct:bittorrent\r\ndirect:0.0.0.0/0',
      bare: RuleAction.block,
    );
    expect(entries(read.rules), <String>['block:ads.example']);
    // Neither a torrent nor the whole internet can be told to skip the VPN.
    expect(read.unread, 3);
  });

  testWidgets('pasting asks first, and leaves the own rules on top', (
    WidgetTester tester,
  ) async {
    String clip = 'direct:example.com\nvpn:mine.example\nblock:ads.example';
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          clip = (call.arguments as Map<Object?, Object?>)['text']! as String;
        }
        return call.method == 'Clipboard.getData'
            ? <String, Object?>{'text': clip}
            : null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final ProviderContainer container = ProviderContainer(
      overrides: [
        sharedPreferencesProvider.overrideWithValue(
          await SharedPreferences.getInstance(),
        ),
      ],
    );
    addTearDown(container.dispose);
    final AdvancedSettingsController controller = container.read(
      advancedSettingsControllerProvider.notifier,
    );
    await controller.addBypassDomain('mine.example', action: RuleAction.block);
    await controller.addBypassDomain(
      TrafficRule.torrents,
      action: RuleAction.block,
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: NebulaTheme.dark(),
          localizationsDelegates: AppText.localizationsDelegates,
          supportedLocales: AppText.supportedLocales,
          home: const BypassDomainsScreen(),
        ),
      ),
    );
    List<String> kept() =>
        container.read(advancedSettingsControllerProvider).bypassDomains;

    await tester.tap(find.byTooltip('Paste rules'));
    await tester.pumpAndSettle();
    expect(find.text('Add 2 rules?'), findsOneWidget);
    expect(find.text('Skip the VPN: 1\nBlock: 1'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(kept(), hasLength(2));

    await tester.tap(find.byTooltip('Paste rules'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add').last);
    await tester.pumpAndSettle();
    expect(kept(), <String>[
      'block:mine.example',
      'example.com',
      'block:ads.example',
      'block:bittorrent',
    ]);

    await tester.tap(find.byTooltip('Copy your rules'));
    await tester.pumpAndSettle();
    expect(clip.split('\n'), hasLength(4));
    await tester.tap(find.byTooltip('Paste rules'));
    await tester.pumpAndSettle();
    expect(find.textContaining('No new rules'), findsOneWidget);

    // A service, picked from the list, blocked: on a small phone too.
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(320, 568);
    addTearDown(tester.view.reset);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Block').first);
    await tester.tap(find.text('Block').first);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Add a service'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add a service'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Claude'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Claude'));
    await tester.pumpAndSettle();
    expect(kept(), contains('block:service:claude'));
  });
}
