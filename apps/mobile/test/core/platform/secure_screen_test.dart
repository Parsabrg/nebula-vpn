import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/platform/secure_screen.dart';

void main() {
  testWidgets('a secure page closing leaves the app hidden when asked to be', (
    WidgetTester tester,
  ) async {
    final List<bool> flags = <bool>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('org.nebulavpn/wireguard_tunnel'),
      (MethodCall call) async {
        flags.add((call.arguments as Map<Object?, Object?>)['secure']! as bool);
        return null;
      },
    );
    Future<void> show({required bool app, required bool page}) =>
        tester.pumpWidget(
          SecureScreen(
            on: app,
            child: page
                ? const SecureScreen(child: SizedBox())
                : const SizedBox(),
          ),
        );

    await show(app: false, page: false);
    expect(flags, isEmpty);
    await show(app: false, page: true);
    expect(flags.last, isTrue);
    await show(app: false, page: false);
    expect(flags.last, isFalse);

    await show(app: true, page: true);
    await show(app: true, page: false);
    expect(flags.last, isTrue);
    await show(app: false, page: false);
    expect(flags.last, isFalse);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
