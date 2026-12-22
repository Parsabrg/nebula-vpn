import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/xray/windows_tunnel_config.dart';
import 'package:nebula_mobile/core/xray/windows_vpn_supervisor.dart';
import 'package:nebula_mobile/core/xray/windows_xray_tunnel.dart';

void main() {
  test('never wraps ConvertFrom-Json directly in @()', () {
    // Windows PowerShell 5.1 emits a JSON array as one object, so this
    // idiom yields a one-item list holding the whole array. It made every
    // Windows connect fail at "validating the VPN configuration".
    expect(windowsVpnSupervisorScript, isNot(contains('@(ConvertFrom-Json')));
  });

  test(
    'the parsing idiom it uses yields the elements under PowerShell 5.1',
    () async {
      final ProcessResult result = await Process.run('powershell.exe', <String>[
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        r'''$parsed = ConvertFrom-Json -InputObject '["1.1.1.1","8.8.8.8"]'; $r = @($parsed); "$($r.Count) $($r[0] -is [string])"''',
      ]);
      expect((result.stdout as String).trim(), '2 True');
    },
    skip: !Platform.isWindows,
  );

  group('the elevated launch', () {
    late Directory folder;
    setUp(() => folder = Directory.systemTemp.createTempSync("nebula o'test"));
    tearDown(() => folder.deleteSync(recursive: true));

    Future<ProcessResult> run(
      String written,
      String found,
      String after,
    ) async {
      final File script = File('${folder.path}\\script.ps1')
        ..writeAsStringSync(found);
      final List<int> hash = (await Sha256().hash(utf8.encode(written))).bytes;
      return Process.run('powershell.exe', <String>[
        '-NoProfile',
        '-NonInteractive',
        '-EncodedCommand',
        windowsEncodedCommand(
          '${windowsCheckedScript(script.path, hash)} $after',
        ),
      ]);
    }

    const String script =
        r'param([string]$First, [string]$Last = "no") '
        r'"$First $Last"; exit 7';

    test('runs the script it wrote, with its arguments', () async {
      final ProcessResult byPlace = await run(script, script, "'a b' yes");
      expect((byPlace.stdout as String).trim(), 'a b yes');
      expect(byPlace.exitCode, 7);
      final ProcessResult byName = await run(script, script, '-Last yes');
      expect((byName.stdout as String).trim(), 'yes');
    });

    test('refuses a script swapped before the prompt was answered', () async {
      final ProcessResult result = await run(script, '"swapped"', "'a'");
      expect(result.stdout, isEmpty);
      expect(result.exitCode, 3);
    });

    test('runs a script that runs another, as a session does', () async {
      final File inner = File('${folder.path}\\inner.ps1')
        ..writeAsStringSync(script);
      final List<int> hash = (await Sha256().hash(utf8.encode(script))).bytes;
      final String session =
          "${windowsCheckedScript(inner.path, hash)} 'a b' -Last yes";
      final ProcessResult result = await run(session, session, '');
      expect((result.stdout as String).trim(), 'a b yes');
      expect(result.exitCode, 7);
    });

    test('stays within a Windows command line with 64 resolvers', () async {
      final List<String> resolvers = <String>[
        for (int i = 0; i < 64; i++) '203.${100 + i}.113.${100 + i}',
      ];
      final String arguments = <String>[
        jsonEncode(resolvers),
        jsonEncode(windowsKillSwitchBlockedIpv4(resolvers)),
        jsonEncode(windowsKillSwitchBlockedIpv4(resolvers, local: false)),
      ].map(windowsPowerShellLiteral).join(' ');

      final String launch = await WindowsXrayRuntime.supervisorLaunch(
        folder.path,
        arguments,
      );

      // CreateProcess takes 32,767 characters.
      expect(windowsEncodedCommand(launch).length, lessThan(8000));
      expect(
        File('${folder.path}\\session.ps1').readAsStringSync(),
        endsWith(" $arguments"),
      );
    });

    test('the supervisor script parses', () async {
      final File file = File('${folder.path}\\supervisor.ps1')
        ..writeAsStringSync(windowsVpnSupervisorScript);
      final ProcessResult result = await Process.run('powershell.exe', <String>[
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        '[scriptblock]::Create([IO.File]::ReadAllText('
            "${windowsPowerShellLiteral(file.path)})) | Out-Null; 'parsed'",
      ]);
      expect((result.stdout as String).trim(), 'parsed');
    });
  }, skip: !Platform.isWindows);
}
