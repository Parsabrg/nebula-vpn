import 'dart:convert';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nebula_mobile/core/free/free_mode.dart';
import 'package:nebula_mobile/core/free/subscriptions.dart';
import 'package:nebula_mobile/core/servers/editable_link.dart';
import 'package:nebula_mobile/core/storage/storage_providers.dart';
import 'package:nebula_mobile/core/theme/nebula_theme.dart';
import 'package:nebula_mobile/core/widgets/qr_code_view.dart';
import 'package:nebula_mobile/core/wireguard/tunnel_controller.dart';
import 'package:nebula_mobile/features/devices/devices_controller.dart';
import 'package:nebula_mobile/features/free/free_mode_screen.dart';
import 'package:nebula_mobile/l10n/app_localizations.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../devices/fake_tunnel_controller.dart';

const String _link =
    'trojan://secret@a.example.com:443?type=ws&path=%2Ft&sni=a.example.com#Mine';

final String _vmess =
    'vmess://${base64.encode(utf8.encode(jsonEncode(<String, String>{'ps': 'Theirs', 'add': 'v.example.com', 'port': '443', 'id': '0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0', 'net': 'ws', 'tls': 'tls'})))}';

Future<InMemoryFreeLinkStore> _open(
  WidgetTester tester, [
  List<String> stored = const <String>[_link],
  List<int>? file,
  List<Subscription> subscribed = const <Subscription>[],
]) async {
  tester.view.physicalSize = const Size(400, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  SharedPreferences.setMockInitialValues(<String, Object>{});
  final SharedPreferences preferences = await SharedPreferences.getInstance();
  final InMemoryFreeLinkStore links = InMemoryFreeLinkStore(<String>[
    ...stored,
  ]);
  final ProviderContainer container = ProviderContainer(
    overrides: <Override>[
      sharedPreferencesProvider.overrideWithValue(preferences),
      storedFreeModeProvider.overrideWithValue(true),
      freeLinkStoreProvider.overrideWithValue(links),
      subscriptionStoreProvider.overrideWithValue(
        InMemorySubscriptionStore(subscribed),
      ),
      tunnelControllerProvider.overrideWithValue(FakeTunnelController()),
      pickLinkFileProvider.overrideWithValue(
        () async =>
            file == null ? null : XFile.fromData(Uint8List.fromList(file)),
      ),
    ],
  );
  addTearDown(container.dispose);
  await container.read(devicesControllerProvider.notifier).load();
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: NebulaTheme.dark(),
        localizationsDelegates: AppText.localizationsDelegates,
        supportedLocales: AppText.supportedLocales,
        home: const FreeModeScreen(ownLinks: true),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return links;
}

Finder _field(String label) => find.descendant(
  of: find.byWidgetPredicate(
    (Widget w) =>
        w.runtimeType.toString() == 'NebulaField' &&
        (w as dynamic).label == label,
  ),
  matching: find.byType(EditableText),
);

void main() {
  testWidgets('a subscription is filtered by name, turned off and on', (
    WidgetTester tester,
  ) async {
    await _open(tester, const <String>[], null, <Subscription>[
      Subscription(
        url: 'https://s.example.com/list',
        label: 'Theirs',
        links: <String>[
          _link.replaceFirst('Mine', 'Fast 1'),
          _link
              .replaceFirst('a.example', 'b.example')
              .replaceFirst('Mine', '2'),
        ],
        checkedAt: DateTime.utc(2026),
        nextAt: DateTime.utc(2100),
      ),
    ]);
    final ProviderContainer container = ProviderScope.containerOf(
      tester.element(find.byType(FreeModeScreen)),
    );
    List<String> listed() => <String>[
      for (final FreeProfile p in container.read(freeProfilesProvider).value!)
        p.name,
    ];
    Future<void> choose(String action) async {
      await tester.tap(find.text('Theirs'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(action));
      await tester.pumpAndSettle();
    }

    expect(listed(), <String>['Fast 1', '2']);
    await choose('Filter by name');
    await tester.enterText(_field('Filter by name'), 'slow');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('No connection has that in its name.'), findsOneWidget);
    await tester.enterText(_field('Filter by name'), 'FAST');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(listed(), <String>['Fast 1']);
    expect(find.textContaining('filter: FAST'), findsOneWidget);

    await choose('Turn off');
    expect(listed(), isEmpty);
    expect(find.text('Off'), findsOneWidget);
    await choose('Turn on');
    expect(listed(), <String>['Fast 1']);
  });

  testWidgets('a link is changed in place, and the wrong port is said', (
    WidgetTester tester,
  ) async {
    final InMemoryFreeLinkStore links = await _open(tester);
    await tester.tap(find.text('Mine'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();

    await tester.enterText(_field('Name'), 'Yours');
    await tester.enterText(_field('Port'), '70000');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('A number from 1 to 65535'), findsOneWidget);
    expect(await links.read(), <String>[_link]);

    await tester.enterText(_field('Port'), '8443');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    final EditableLink saved = EditableLink.of((await links.read()).single)!;
    expect(
      (saved.name, saved.port, saved.secret, saved.options['path']),
      ('Yours', '8443', 'secret', '/t'),
    );
    expect(find.text('Yours'), findsOneWidget);
  });

  testWidgets('leaving with changes asks first, and without them does not', (
    WidgetTester tester,
  ) async {
    final InMemoryFreeLinkStore links = await _open(tester, <String>[
      _link,
      _vmess,
    ]);
    Future<void> edit([String name = 'Mine']) async {
      await tester.tap(find.text(name));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit'));
      await tester.pumpAndSettle();
    }

    for (final String name in <String>['Mine', 'Theirs']) {
      await edit(name);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text(name), findsOneWidget);
    }

    await edit();
    await tester.enterText(_field('Name'), 'Yours');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Leave without saving?'), findsOneWidget);
    await tester.tap(find.text('Leave'));
    await tester.pumpAndSettle();
    expect(await links.read(), <String>[_link, _vmess]);
  });

  testWidgets('one is added by hand; what cannot connect is not saved', (
    WidgetTester tester,
  ) async {
    final InMemoryFreeLinkStore links = await _open(tester);
    await tester.tap(find.text('Add by hand'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Shadowsocks'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Fill this in'), findsNWidgets(2));

    await tester.enterText(_field('Address'), 'b.example.com');
    await tester.pump();
    expect(find.text('Fill this in'), findsOneWidget);
    await tester.enterText(_field('Port'), '8388');
    await tester.enterText(
      _field('ID, password or key'),
      'QUFBQUFBQUFBQUFBQUFBQQ==',
    );
    await tester.enterText(_field('finalmask (JSON)'), 'not json');
    await tester.tap(find.text('Save'));
    await tester.pump();
    expect(find.textContaining('do not work together'), findsOneWidget);
    expect(await links.read(), hasLength(1));

    await tester.enterText(_field('finalmask (JSON)'), '');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(await links.read(), hasLength(2));
  });

  testWidgets('the same connection stored under two names is one to edit', (
    WidgetTester tester,
  ) async {
    final InMemoryFreeLinkStore links = await _open(tester, <String>[
      _link,
      _link.replaceFirst('#Mine', '#Twin'),
    ]);
    await tester.tap(find.text('Mine'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    await tester.enterText(_field('Name'), 'Yours');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(EditableLink.of((await links.read()).single)!.name, 'Yours');
  });

  testWidgets('Next on the keyboard goes to the next field, not to Save', (
    WidgetTester tester,
  ) async {
    await _open(tester);
    await tester.tap(find.text('Mine'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    // A small phone with its keyboard open: Save is above the next field.
    tester.view.physicalSize = const Size(360, 640);
    tester.view.viewInsets = const FakeViewPadding(bottom: 290);
    await tester.showKeyboard(_field('Name'));
    await tester.pumpAndSettle();
    await tester.testTextInput.receiveAction(TextInputAction.next);
    await tester.pumpAndSettle();
    expect(
      tester.widget<EditableText>(_field('Address')).focusNode.hasFocus,
      isTrue,
    );
  });

  testWidgets('changed as text', (WidgetTester tester) async {
    final InMemoryFreeLinkStore links = await _open(tester);
    await tester.tap(find.text('Mine'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit as text'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText).last, 'trojan://typo');
    await tester.tap(find.text('Use this'));
    await tester.pumpAndSettle();
    expect(find.textContaining('do not work together'), findsOneWidget);
    expect(find.text('trojan://typo'), findsOneWidget);
    await tester.enterText(
      find.byType(EditableText).last,
      _link.replaceFirst('a.example.com:443', 'd.example.com:443'),
    );
    await tester.tap(find.text('Use this'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect((await links.read()).single, contains('@d.example.com:443'));
  });

  testWidgets('a duplicate is saved beside the first', (
    WidgetTester tester,
  ) async {
    final InMemoryFreeLinkStore links = await _open(tester);
    await tester.tap(find.text('Mine'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Duplicate and edit'));
    await tester.pumpAndSettle();
    await tester.enterText(_field('Name'), 'Other name');
    await tester.tap(find.text('Save'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('already in your list'), findsOneWidget);
    expect(await links.read(), <String>[_link]);

    await tester.enterText(_field('Address'), 'c.example.com');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(await links.read(), hasLength(2));
    expect((await links.read()).first, _link);
  });

  testWidgets('a link is shown as a code, unless it is too long for one', (
    WidgetTester tester,
  ) async {
    await _open(tester, <String>[
      _link,
      'trojan://secret@l.example.com:443?type=ws&path=%2F${'a' * 1300}#Long',
    ]);
    await tester.tap(find.text('Mine'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Show as QR code'));
    await tester.pumpAndSettle();
    expect(tester.widget<QrCodeView>(find.byType(QrCodeView)).data, _link);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Long'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Show as QR code'));
    await tester.pumpAndSettle();
    expect(find.byType(QrCodeView), findsNothing);
    expect(find.textContaining('too long'), findsOneWidget);
  });

  testWidgets('a file with links, one a line, adds them', (
    WidgetTester tester,
  ) async {
    final InMemoryFreeLinkStore links = await _open(
      tester,
      const <String>[],
      utf8.encode('\u{FEFF}$_link\r\n$_vmess\r\n'),
    );
    await tester.tap(find.text('Open a file'));
    await tester.pumpAndSettle();
    expect(await links.read(), <String>[_link, _vmess]);
  });

  testWidgets('a file that is no text, or too big, is refused', (
    WidgetTester tester,
  ) async {
    for (final List<int> bytes in <List<int>>[
      <int>[0xFF, 0xD8, 0xFF, 0xE0],
      List<int>.filled(maxLinkFileBytes + 1, 0x20),
    ]) {
      final InMemoryFreeLinkStore links = await _open(
        tester,
        const <String>[],
        bytes,
      );
      await tester.tap(find.text('Open a file'));
      await tester.pumpAndSettle();
      expect(find.byType(SnackBar), findsOneWidget);
      expect(await links.read(), isEmpty);
    }
  });
}
