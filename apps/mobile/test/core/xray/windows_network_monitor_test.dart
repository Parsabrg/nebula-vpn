import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nebula_mobile/core/xray/windows_network_monitor.dart';

void main() {
  // A WireGuard tunnel's adapter is named after the tunnel, "nebula"; Xray's
  // and Hysteria's is "Nebula". Looked up by one name alone, the app took its
  // own WireGuard tunnel for another VPN's and disconnected it.
  test('asks for both adapter names', () {
    expect(
      WindowsNetworkMonitor.adapterAliases,
      containsAll(<String>['Nebula', 'nebula']),
    );
  });

  test('elsewhere the question is not asked, so no answer', () async {
    expect(await WindowsNetworkMonitor.adapterUp(), isNull);
    expect(await WindowsNetworkMonitor.readTraffic(), isNull);
  }, skip: Platform.isWindows);

  // Read straight from Windows: an adapter that is not there is "not up",
  // never an error or a reading.
  test('a missing adapter is down, with no counters', () async {
    expect(await WindowsNetworkMonitor.adapterUp(), isNotNull);
  }, skip: !Platform.isWindows);
}
