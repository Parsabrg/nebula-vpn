import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/tunnel/windows_temp_sweep.dart';

void main() {
  // Closed at the wrong moment, the app left a WireGuard private key and an
  // Xray credential in the temp folder. The next start removes them, whatever
  // state they were left in, and nothing of its own.
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('sweep-test-');
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  Future<Directory> folder(String name, {Map<String, String>? files}) async {
    final Directory dir = await Directory('${root.path}/$name').create();
    for (final MapEntry<String, String> file
        in (files ?? <String, String>{}).entries) {
      await File('${dir.path}/${file.key}').writeAsString(file.value);
    }
    return dir;
  }

  Future<Set<String>> left() async => (await root.list().toList())
      .map((FileSystemEntity e) => e.uri.pathSegments.lastWhere((s) => s != ''))
      .toSet();

  test('removes what a gone app left, and nothing else', () async {
    await folder('nebula-wg-a', files: {'nebula.conf': 'PrivateKey = x'});
    await folder('nebula-tun-a', files: {'xray.json': '{"id": "x"}'});
    await folder('nebula-probe-a', files: {'xray.json': '{"id": "x"}'});
    await folder('nebula-dnsscan-a', files: {'client.toml': 'key = "x"'});
    await folder('something-else', files: {'keep': ''});

    // A moment later, as a start is: seconds, not the ten minutes it waited.
    await sweepStaleTunnelFolders(
      root: root,
      now: DateTime.now().add(const Duration(seconds: 2)),
    );
    expect(await left(), <String>{'something-else'});
  });

  test('leaves what this start already began', () async {
    final DateTime started = DateTime.now().subtract(
      const Duration(seconds: 2),
    );
    await folder('nebula-tun-new', files: {'xray.json': '{}'});

    await sweepStaleTunnelFolders(root: root, now: started);
    expect(await left(), <String>{'nebula-tun-new'});
  });
}
