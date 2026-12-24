import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/tunnel/android_background_limits.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const MethodChannel channel = MethodChannel('org.nebulavpn/wireguard_tunnel');

  void answer(Future<Object?> Function(MethodCall call)? handler) =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, handler);
  tearDown(() => answer(null));

  test(
    'reads the limits that are on, and skips one it does not know',
    () async {
      answer((MethodCall call) async {
        expect(call.method, 'backgroundLimits');
        return <String>['dataSaver', 'something new', 'batterySaver'];
      });
      expect(await readBackgroundLimits(android: true), <BackgroundLimit>[
        BackgroundLimit.batterySaver,
        BackgroundLimit.dataSaver,
      ]);
    },
  );

  test('says nothing when the phone does not answer', () async {
    answer((MethodCall call) => throw PlatformException(code: 'unreadable'));
    expect(await readBackgroundLimits(android: true), isEmpty);
  });
}
