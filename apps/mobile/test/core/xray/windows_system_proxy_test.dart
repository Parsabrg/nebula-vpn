import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/xray/windows_system_proxy.dart';

/// Against the real registry, in a key of its own: never the PC's proxy.
void main() {
  final String root = 'HKCU\\Software\\Nebula VPN test $pid';
  final String settings = '$root\\Settings';
  final String saved = '$root\\Before';

  Future<ProcessResult> reg(List<String> arguments) =>
      Process.run('reg.exe', arguments);
  Future<void> put(String name, String type, String data) => reg(<String>[
    'add', settings, '/v', name, '/t', type, '/d', data, '/f', //
  ]);
  Future<String?> read(String name) async {
    final ProcessResult result = await reg(<String>[
      'query', settings, '/v', name, //
    ]);
    return RegExp('REG_\\w+ {4}([^\\r\\n]*)')
        .firstMatch(result.stdout as String)?[1];
  }

  Future<List<String?>> all() async => <String?>[
    await read('ProxyEnable'),
    await read('ProxyServer'),
    await read('ProxyOverride'),
  ];
  // What versions that pointed Windows at the local proxy wrote.
  Future<void> setByNebula() async {
    await put('ProxyEnable', 'REG_DWORD', '1');
    await put('ProxyServer', 'REG_SZ', 'socks=127.0.0.1:1080');
    await put(
      'ProxyOverride',
      'REG_SZ',
      '<local>;localhost;127.*;10.*;172.16.*;192.168.*',
    );
  }

  Future<void> disable() =>
      WindowsSystemProxy.disable(settings: settings, saved: saved);

  setUp(() => put('Unrelated', 'REG_SZ', 'kept'));
  tearDown(() => reg(<String>['delete', root, '/f']));

  group('the Windows proxy setting', () {
    test("a proxy of the person's own is left alone", () async {
      await put('ProxyEnable', 'REG_DWORD', '1');
      await put('ProxyServer', 'REG_SZ', 'proxy.example:8080');
      await disable();
      expect(await all(), <String?>['0x1', 'proxy.example:8080', null]);
    });

    test('set by an earlier version, is put back as it was', () async {
      await setByNebula();
      for (final (String name, String type, String data)
          in <(String, String, String)>[
            ('ProxyEnable', 'REG_DWORD', '1'),
            ('ProxyServer', 'REG_SZ', 'proxy.example:8080'),
            ('ProxyOverride', 'REG_SZ', '*.example;<local>'),
          ]) {
        await reg(<String>[
          'add', saved, '/v', name, '/t', type, '/d', data, '/f', //
        ]);
      }
      await disable();
      expect(await all(), <String?>[
        '0x1',
        'proxy.example:8080',
        '*.example;<local>',
      ]);
      expect(await read('Unrelated'), 'kept');
    });

    test('is off again when there was none', () async {
      await setByNebula();
      await disable();
      expect(await all(), <String?>['0x0', null, null]);
    });

    test('changed by the person since, it stays theirs', () async {
      await setByNebula();
      await put('ProxyServer', 'REG_SZ', 'proxy.example:8080');
      await disable();
      expect((await all()).take(2), <String>['0x1', 'proxy.example:8080']);
    });
  }, skip: Platform.isWindows ? false : 'needs the Windows registry');
}
