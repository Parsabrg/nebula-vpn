import 'dart:io';

import '../xray/windows_tunnel_config.dart';

/// [config] with the resolver of the network this computer is on where the
/// connection names [ownResolver]. Android's plugin does the same each time
/// it starts the engine, so the address follows the phone's network.
Future<String> withOwnResolver(
  String config, {
  Future<String?> Function() find = _networkResolver,
}) async => config.contains(ownResolver)
    ? config.replaceAll(
        ownResolver,
        // Without one, a resolver asked anyway: nothing waits for an address
        // that cannot answer.
        await find() ?? iranFallbackResolvers.first,
      )
    : config;

Future<String?> _networkResolver() async {
  try {
    if (Platform.isWindows) {
      final ProcessResult result = await Process.run('powershell.exe', <String>[
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        _windowsResolvers,
      ]).timeout(const Duration(seconds: 4));
      return firstResolver('${result.stdout}');
    }
    // systemd-resolved's own file names the network's resolvers;
    // /etc/resolv.conf names the stub on this computer.
    for (final String path in <String>[
      '/run/systemd/resolve/resolv.conf',
      '/etc/resolv.conf',
    ]) {
      final File file = File(path);
      if (!file.existsSync()) continue;
      if (firstResolver(await file.readAsString()) case final String found) {
        return found;
      }
    }
  } on Object {
    // Asked the public one instead.
  }
  return null;
}

/// The adapters that lead out, without Nebula's own.
const String _windowsResolvers = r'''
[System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
  Where-Object { $_.OperationalStatus -eq 'Up' -and $_.Name -ne 'Nebula' } |
  ForEach-Object { $_.GetIPProperties() } |
  Where-Object { $_.GatewayAddresses.Count -gt 0 } |
  ForEach-Object { $_.DnsAddresses } |
  ForEach-Object { "nameserver $($_.IPAddressToString)" }
''';

/// The first IPv4 `nameserver` in [text] that is not this computer.
String? firstResolver(String text) {
  for (final RegExpMatch line in RegExp(
    r'^\s*nameserver\s+(\S+)',
    multiLine: true,
  ).allMatches(text)) {
    final InternetAddress? address = InternetAddress.tryParse(line.group(1)!);
    if (address != null &&
        address.type == InternetAddressType.IPv4 &&
        !address.isLoopback &&
        address.address != '0.0.0.0') {
      return address.address;
    }
  }
  return null;
}
