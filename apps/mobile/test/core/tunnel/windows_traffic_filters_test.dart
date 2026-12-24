import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/tunnel/windows_traffic_filters.dart';

void main() {
  test('names each program once, by its product when nobody signed it', () {
    expect(
      parseTrafficFilters(
        'Example Corp\tFast Net\r\nExample Corp\tFast Net\r\n\tlonely\r\n\r\n',
      ),
      <String>['Example Corp (Fast Net)', 'lonely'],
    );
    expect(parseTrafficFilters(''), isEmpty);
  });

  test('the script runs, and never names Windows itself', () async {
    final ProcessResult result = await Process.run('powershell.exe', <String>[
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      trafficFilterScript,
    ]);
    expect(result.exitCode, 0);
    expect(result.stderr, isEmpty);
    expect(result.stdout, isNot(contains('Microsoft')));
  }, skip: !Platform.isWindows);
}
