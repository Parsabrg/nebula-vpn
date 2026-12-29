import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/tunnel/kill_switch_block.dart';
import 'package:nebula_mobile/core/warp/warp_settings.dart';
import 'package:nebula_mobile/core/xray/linux_xray_tunnel.dart';
import 'package:nebula_mobile/core/xray/windows_tunnel_config.dart';
import 'package:nebula_mobile/core/xray/windows_xray_tunnel.dart';

class _Held implements HeldSession {
  _Held({this.ends = true});

  bool ends;
  int ended = 0;
  final List<List<String>> allowed = <List<String>>[];

  @override
  Future<void> allow(List<String> addresses, {bool dns = false}) async =>
      allowed.add(addresses);

  @override
  Future<bool> end() async {
    ended++;
    return ends;
  }
}

void main() {
  test('handed over, the block is closed and the one before it ends', () async {
    final KillSwitchBlock block = KillSwitchBlock();
    final _Held first = _Held();
    final _Held second = _Held(ends: false);
    await block.hand(first);
    expect(first.allowed, <List<String>>[<String>[]]);
    await block.hand(second);
    expect(first.ended, 1);
    // One that could not be ended still stands.
    await block.release();
    expect(block.standing, isTrue);
    second.ends = true;
    await block.release();
    expect(block.standing, isFalse);
  });

  test(
    'what a crashed run left is taken over; Quit asks for its end',
    () async {
      final Directory outputs = await Directory.systemTemp.createTemp('out-');
      addTearDown(() => outputs.delete(recursive: true));
      final String left = 'nebula-tun-test-${outputs.path.hashCode}';
      for (final String name in <String>[left, 'ended', 'unreadable']) {
        await Directory('${outputs.path}/$name').create();
      }
      final Directory state = Directory('${Directory.systemTemp.path}/$left');
      addTearDown(() => state.delete(recursive: true));
      final _Held held = _Held();
      final KillSwitchBlock block = KillSwitchBlock();
      expect(
        await block.adopt(
          outputs,
          (String name) async => name == 'unreadable'
              ? throw const FileSystemException()
              : name == left
              ? held
              : null,
        ),
        <String>{left},
      );
      expect(block.standing, isTrue);
      // What its own connection had to reach is closed.
      expect(held.allowed, <List<String>>[<String>[]]);
      block.leave();
      expect(File('${state.path}/stop').existsSync(), isTrue);

      final KillSwitchBlock none = KillSwitchBlock();
      expect(
        await none.adopt(Directory('${outputs.path}/none'), (_) async => held),
        isEmpty,
      );
      expect(none.standing, isFalse);
    },
  );

  group('behind the block', () {
    setUp(() => killSwitchBlock.hand(_Held()));
    tearDown(killSwitchBlock.release);

    test('a local proxy, which has none, does not open it', () async {
      for (final Future<void> Function() start in <Future<void> Function()>[
        () =>
            WindowsXrayRuntime(runtimeDirectory: 'none')
                .start('{}', proxyOnly: true, killSwitch: true),
        () =>
            LinuxXrayRuntime(runtimeDirectory: 'none')
                .start('{}', proxyOnly: true, killSwitch: true),
      ]) {
        await expectLater(start, throwsA(isA<BlockedByKillSwitch>()));
      }
      expect(killSwitchBlock.standing, isTrue);
    });

    test('no name is looked up; an address needs none', () async {
      await expectLater(
        resolveServerAddress('never-asked.example.test'),
        throwsA(isA<BlockedByKillSwitch>()),
      );
      expect(await resolveServerAddress('192.0.2.7'), '192.0.2.7');
    });
  });

  test('every range the Windows helper is sent is one it takes', () {
    // Test-Ranges in the supervisor.
    final RegExp range = RegExp(r'^[0-9a-fA-F:.]+-[0-9a-fA-F:.]+$');
    for (final List<String> open in <List<String>>[
      const <String>[],
      const <String>['1.1.1.1', '8.8.8.8'],
      kWarpGatewayIpv4,
    ]) {
      expect(<String>[
        ...windowsKillSwitchBlockedIpv4(open),
        ...windowsKillSwitchBlockedIpv4(open, local: false),
        ...windowsKillSwitchBlockedIpv6('2001:db8::1'),
        ...windowsAllIpv6,
      ], everyElement(matches(range)));
    }
  });

  test('Automatic WARP on Windows keeps to what the kill switch covers', () {
    final List<String> asked = aetherArguments(
      warpRouteSettings(WarpSettings.defaults, WarpRoute.aetherHttp3),
      1,
    );
    String ip(bool on) {
      final List<String> args = WindowsXrayRuntime.aetherArgsFor(
        asked,
        killSwitch: on,
      );
      expect(args, hasLength(asked.length));
      return args[args.indexOf('--ip') + 1];
    }

    expect(ip(false), 'both');
    expect(ip(true), 'v4');
    expect(
      WindowsXrayRuntime.aetherArgsFor(<String>[
        '--ip',
        'v6',
      ], killSwitch: true),
      <String>['--ip', 'v6'],
    );
  });
}
