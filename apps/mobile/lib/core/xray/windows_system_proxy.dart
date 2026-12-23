import 'dart:io';

import '../diagnostics/debug_log.dart';

/// Undoes what earlier versions did to Windows' own proxy setting.
///
/// Proxy mode used to point it at the local proxy. That proxy asks for a
/// password, which the setting cannot carry (Windows speaks SOCKS4 there), so
/// every app following it lost its connection. Proxy mode is for apps given
/// the address and password themselves; Windows' setting is the person's.
class WindowsSystemProxy {
  const WindowsSystemProxy();

  static const String settingsKey =
      r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings';

  /// What was set before Nebula's, as those versions saved it.
  static const String savedKey = r'HKCU\Software\Nebula VPN\ProxyBefore';

  static const String _server = 'socks=127.0.0.1:';
  static const String _override =
      '<local>;localhost;127.*;10.*;172.16.*;192.168.*';

  /// Puts back what was there before. Does nothing when the setting is not
  /// Nebula's: never set, or changed by the person since.
  static Future<void> disable({
    String settings = settingsKey,
    String saved = savedKey,
  }) async {
    if (!Platform.isWindows) return;
    try {
      if (!_isOurs(await _read(settings))) return;
      final Map<String, _Value> before = await _read(saved);
      await _write(
        settings,
        'ProxyEnable',
        before['ProxyEnable'] ?? ('REG_DWORD', '0'),
      );
      for (final String name in <String>['ProxyOverride', 'ProxyServer']) {
        final _Value? value = before[name];
        value == null
            ? await _reg(<String>['delete', settings, '/v', name, '/f'])
            : await _write(settings, name, value);
      }
      await _reg(<String>['delete', saved, '/f']);
    } on ProcessException catch (error) {
      appLog('The Windows proxy setting was not put back: ${error.message}');
    }
  }

  /// Both values as those versions wrote them: another program's local SOCKS
  /// proxy has its own exceptions list.
  static bool _isOurs(Map<String, _Value> values) =>
      (values['ProxyServer']?.$2.startsWith(_server) ?? false) &&
      values['ProxyOverride']?.$2 == _override;

  static Future<Map<String, _Value>> _read(String key) async {
    final ProcessResult result = await _reg(<String>['query', key]);
    return <String, _Value>{
      for (final RegExpMatch line in RegExp(
        r'^ {4}(ProxyEnable|ProxyServer|ProxyOverride) {4}(REG_\w+) {4}([^\r\n]*)',
        multiLine: true,
      ).allMatches(result.stdout as String))
        line[1]!: (line[2]!, line[3]!),
    };
  }

  static Future<ProcessResult> _write(String key, String name, _Value value) =>
      _reg(<String>[
        'add', key, '/v', name, '/t', value.$1, '/d', value.$2, '/f', //
      ]);

  static Future<ProcessResult> _reg(List<String> arguments) =>
      Process.run('reg.exe', arguments);
}

/// A registry value's type and data, as reg.exe prints and takes them.
typedef _Value = (String, String);
