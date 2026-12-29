import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:nebula_mobile/core/platform/app_lock.dart';
import 'package:nebula_mobile/core/theme/nebula_theme.dart';
import 'package:nebula_mobile/core/wireguard/native_tunnel_channel.dart';
import 'package:nebula_mobile/l10n/app_localizations.dart';

void main() {
  late OwnerCheck answer;
  late int asked;

  Future<void> pump(WidgetTester tester, {required bool on}) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          ownerCheckProvider.overrideWithValue((_) async {
            asked++;
            return answer;
          }),
        ],
        child: MaterialApp(
          theme: NebulaTheme.light(),
          localizationsDelegates: AppText.localizationsDelegates,
          supportedLocales: AppText.supportedLocales,
          builder: (_, Widget? child) => AppLock(on: on, child: child!),
          home: Scaffold(
            body: TextButton(onPressed: () {}, child: const Text('Inside')),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  bool covered() => find.text('Unlock Nebula').evaluate().isNotEmpty;

  setUp(() {
    answer = OwnerCheck.no;
    asked = 0;
  });

  testWidgets('opens locked, out of reach, until the phone says yes', (
    WidgetTester tester,
  ) async {
    final SemanticsHandle semantics = tester.ensureSemantics();
    await pump(tester, on: true);
    expect(asked, 1);
    expect(covered(), isTrue);
    expect(find.text('Inside').hitTestable(), findsNothing);
    expect(find.bySemanticsLabel('Inside'), findsNothing);
    // Back does not leave the cover for a page below it.
    expect(await tester.binding.handlePopRoute(), isTrue);
    expect(covered(), isTrue);

    answer = OwnerCheck.yes;
    await tester.tap(find.text('Unlock Nebula'));
    await tester.pumpAndSettle();
    expect(covered(), isFalse);
    expect(find.text('Inside').hitTestable(), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('a phone without a lock of its own is not shut out', (
    WidgetTester tester,
  ) async {
    answer = OwnerCheck.none;
    await pump(tester, on: true);
    expect(covered(), isFalse);
  });

  testWidgets('off asks nothing, and turning it on covers nothing yet', (
    WidgetTester tester,
  ) async {
    await pump(tester, on: false);
    expect(asked, 0);
    await pump(tester, on: true);
    expect(covered(), isFalse);
    expect(asked, 0);
  });

  testWidgets('a short look elsewhere does not lock it', (
    WidgetTester tester,
  ) async {
    answer = OwnerCheck.yes;
    await pump(tester, on: true);
    for (final AppLifecycleState s in <AppLifecycleState>[
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(s);
    }
    await tester.pumpAndSettle();
    expect(covered(), isFalse);
    expect(asked, 1);
  });
}
