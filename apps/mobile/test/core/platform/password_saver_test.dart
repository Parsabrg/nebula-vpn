import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/platform/password_saver.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final List<MethodCall> native = <MethodCall>[];
  final List<MethodCall> input = <MethodCall>[];

  setUp(() {
    native.clear();
    input.clear();
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('org.nebulavpn/wireguard_tunnel'),
      (MethodCall call) async {
        native.add(call);
        return 'saved';
      },
    );
    messenger.setMockMethodCallHandler(SystemChannels.textInput, (
      MethodCall call,
    ) async {
      input.add(call);
      return null;
    });
  });

  tearDown(() => PasswordSaver.debugDirect = null);

  test('saves through the credential manager and asks once', () async {
    PasswordSaver.debugDirect = true;
    PasswordSaver.accepted(username: 'ana', password: 'new-secret');
    await Future<void>.delayed(Duration.zero);

    expect(native.single.method, 'savePassword');
    expect(native.single.arguments, <String, String>{
      'username': 'ana',
      'password': 'new-secret',
    });
    final MethodCall finish = input.singleWhere(
      (MethodCall c) => c.method == 'TextInput.finishAutofillContext',
    );
    expect(finish.arguments, false);
  });

  test('leaves the save to autofill without a credential manager', () async {
    PasswordSaver.debugDirect = false;
    PasswordSaver.accepted(username: 'ana', password: 'new-secret');
    await Future<void>.delayed(Duration.zero);

    expect(native, isEmpty);
    final MethodCall finish = input.singleWhere(
      (MethodCall c) => c.method == 'TextInput.finishAutofillContext',
    );
    expect(finish.arguments, true);
  });
}
