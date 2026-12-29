import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/xray/windows_tunnel_config.dart';
import 'package:nebula_mobile/core/xray/windows_vpn_supervisor.dart';
import 'package:nebula_mobile/core/xray/windows_xray_tunnel.dart';

void main() {
  test('the kill switch choice reaches the script that applies it', () {
    // Its rules are tested below, but starting the script needs Windows'
    // permission prompt: only the source shows the choice being passed on.
    final String source = File('lib/core/xray/windows_xray_tunnel.dart')
        .readAsStringSync()
        .replaceAll(RegExp(r'\s+'), ' ');
    int count(String text) => text.allMatches(source).length;
    // The app to the runtime, then Hysteria2's own tunnel.
    expect(count('killSwitch: killSwitch,'), 2);
    expect(count('_killSwitch = killSwitch &&'), 1);
    expect(count('killSwitch: _killSwitch,'), 1);
    expect(count('_startElevatedSupervisor( engine:'), 2);
    expect(count('killSwitch ? "\'true\'" : "\'false\'"'), 1);
  });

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

    group('following a network change', () {
      /// Runs the script's own functions over a made-up route table; prints
      /// what they returned, then the table.
      Future<List<String>> follow(
        List<String> routes, [
        String kept = "'198.51.100.7/32', '203.0.113.9/32'",
      ]) async {
        final String functions = windowsVpnSupervisorScript.substring(
          windowsVpnSupervisorScript.indexOf('function Get-NetworkMark'),
          windowsVpnSupervisorScript.indexOf('# A supervisor ended outright'),
        );
        final File file = File('${folder.path}\\follow.ps1')
          ..writeAsStringSync('''
\$ErrorActionPreference = 'Stop'
\$script:table = [System.Collections.ArrayList]@()
function Add-Fake(\$p, \$i, \$h, \$m, \$a) {
  [void]\$script:table.Add([pscustomobject]@{ DestinationPrefix = \$p; InterfaceIndex = \$i; NextHop = \$h; RouteMetric = \$m; InterfaceMetric = 0; InterfaceAlias = \$a })
}
function Get-NetRoute { param(\$AddressFamily, \$PolicyStore) \$script:table.ToArray() }
function New-NetRoute { param(\$DestinationPrefix, \$PolicyStore, \$InterfaceIndex, \$NextHop, \$RouteMetric)
  Add-Fake \$DestinationPrefix \$InterfaceIndex \$NextHop \$RouteMetric 'new'; 'made' }
function Remove-NetRoute { [CmdletBinding(SupportsShouldProcess)] param([Parameter(ValueFromPipeline)]\$Route)
  process { \$script:table.Remove(\$Route) } }
$functions
if ((Get-NetworkMark) -ne (Get-NetworkMark)) { throw 'the mark changes by itself' }
${routes.map((String r) => 'Add-Fake $r').join('\n')}
Update-HostRoutes @($kept)
\$script:table | Where-Object { \$_.DestinationPrefix -match '/(32|128)\$' } | ForEach-Object { "\$(\$_.DestinationPrefix) \$(\$_.InterfaceIndex) \$(\$_.NextHop)" }
''');
        final ProcessResult result = await Process.run(
          'powershell.exe',
          <String>[
            '-NoProfile',
            '-NonInteractive',
            '-ExecutionPolicy',
            'Bypass',
            '-File',
            file.path,
          ],
        );
        expect(result.stderr, isEmpty);
        return (result.stdout as String).trim().split(RegExp(r'\r?\n'));
      }

      const String tunnel = "'0.0.0.0/0' 9 '172.19.0.2' 0 'Nebula'";

      test('another gateway replaces the routes made at connect', () async {
        expect(
          await follow(<String>[
            tunnel,
            "'0.0.0.0/0' 4 '192.168.43.1' 35 'Wi-Fi'",
            "'198.51.100.7/32' 4 '192.168.1.1' 1 'Wi-Fi'",
            "'203.0.113.9/32' 4 '192.168.1.1' 1 'Wi-Fi'",
          ]),
          <String>[
            'True',
            '198.51.100.7/32 4 192.168.43.1',
            '203.0.113.9/32 4 192.168.43.1',
          ],
        );
      });

      test('a server on IPv6 follows the IPv6 gateway', () async {
        expect(
          await follow(<String>[
            "'0.0.0.0/0' 4 '192.168.1.1' 35 'Wi-Fi'",
            "'::/0' 4 'fe80::2' 35 'Wi-Fi'",
            "'2001:db8::7/128' 4 'fe80::1' 1 'Wi-Fi'",
          ], "'2001:db8::7/128'"),
          <String>['True', '2001:db8::7/128 4 fe80::2'],
        );
      });

      test('routes gone with their adapter are made again', () async {
        expect(
          await follow(<String>[
            tunnel,
            "'0.0.0.0/0' 4 '192.168.1.1' 35 'Wi-Fi'",
          ]),
          <String>[
            'True',
            '198.51.100.7/32 4 192.168.1.1',
            '203.0.113.9/32 4 192.168.1.1',
          ],
        );
      });

      test('right ones are left alone', () async {
        expect(
          await follow(<String>[
            "'0.0.0.0/0' 7 '10.0.0.1' 50 'Ethernet'",
            "'0.0.0.0/0' 4 '192.168.1.1' 35 'Wi-Fi'",
            "'198.51.100.7/32' 4 '192.168.1.1' 1 'Wi-Fi'",
            "'203.0.113.9/32' 4 '192.168.1.1' 1 'Wi-Fi'",
          ]),
          <String>[
            'True',
            '198.51.100.7/32 4 192.168.1.1',
            '203.0.113.9/32 4 192.168.1.1',
          ],
        );
      });

      test(
        'with no network, nothing goes through the tunnel instead',
        () async {
          expect(
            await follow(<String>[
              tunnel,
              "'198.51.100.7/32' 4 '192.168.1.1' 1 'Wi-Fi'",
            ]),
            <String>['False', '198.51.100.7/32 4 192.168.1.1'],
          );
        },
      );
    });
  }, skip: !Platform.isWindows);
}
